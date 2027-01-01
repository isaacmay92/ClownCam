import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import UIKit

/// Finds faces and draws the cover image over them. Every saved pixel goes through here.
final class FaceOverlay {
    /// Size of the cover relative to the detected face box. Bigger is safer.
    static let coverage: CGFloat = 1.98
    /// How far the cover is shifted up, as a fraction of the face box height.
    static let lift: CGFloat = 0.2

    /// One covered face, in pixels of the current frame.
    private struct Track {
        var rect: CGRect
        var grow: CGFloat          // 1 for a clear, full face; larger the less certain the reading
        var velocity = CGVector.zero   // pixels per second
        var misses = 0.0           // seconds since a detector last saw it
        var blind = 0.0            // seconds since anything, including the tracker, placed it
        var speed: CGFloat { hypot(velocity.dx, velocity.dy) }
    }

    /// One reading from a detector.
    private struct Hit { var rect: CGRect; var grow: CGFloat; var clear: Bool }

    private static let maxGrow: CGFloat = 2

    /// How long a cover stays once its face can't be found, in seconds.
    private enum Linger {
        static let leaving = 0.1       // it was heading out, and no person can be seen
        static let nobody = 0.25       // no person can be seen at all
        static let someone = 0.6       // a person is there, so the face probably is too
        static let followed = 0.4      // extra time while the tracker still follows it
    }

    private var held: [Track] = []
    private var previous: CGImage?
    private var counter = 0

    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let detectQueue = DispatchQueue(label: "clowncam.faces", qos: .userInteractive)
    private var inFlight = false
    private var failed = false
    private var generation = 0
    private var lastResult = 0
    private var lastTime = 0.0         // when `held` was measured
    private var scouted: (hits: [Hit], time: Double) = ([], 0)   // found by `scout`, for the next frame
    private var alertUntil = 0.0       // search every frame until then, in case a dropped face is still there

    func reset() {
        lock.lock(); defer { lock.unlock() }
        held = []; previous = nil; counter = 0; lastResult = 0; lastTime = 0; alertUntil = 0; scouted = ([], 0); failed = false; generation += 1
    }

    // MARK: - Detectors

    /// A smaller copy is quicker to search, and shrinking it evens out low-light noise.
    private func shrink(_ image: CIImage, to side: CGFloat) -> CGImage? {
        let k = min(1, side / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        return context.createCGImage(small, from: small.extent.integral)
    }

    /// Extra room added around a brightened copy, as a fraction of its size.
    private static let margin: CGFloat = 0.25

    /// Lifts shadows so faces stand out in low light, and stretches the edges outward, because a face
    /// cut off by the frame is easier to find with some space around it. Only used for finding faces.
    private func brighten(_ image: CGImage) -> CGImage? {
        let small = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: 0.6, y: 0.6))
        let gamma = CIFilter.gammaAdjust()
        gamma.inputImage = small.clampedToExtent()
        gamma.power = 0.5
        let area = small.extent.insetBy(dx: -small.extent.width * Self.margin, dy: -small.extent.height * Self.margin)
        guard let out = gamma.outputImage else { return nil }
        return context.createCGImage(out, from: area)
    }

    /// Vision uses 0...1 with the origin bottom-left, like Core Image.
    private static func pixels(_ b: CGRect, in e: CGRect) -> CGRect {
        CGRect(x: e.minX + b.minX * e.width, y: e.minY + b.minY * e.height,
               width: b.width * e.width, height: b.height * e.height)
    }

    private static func square(_ center: CGPoint, _ side: CGFloat) -> CGRect {
        CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
    }

    /// Full faces get the normal size. Cut-off, turned or doubtful ones get a larger cover.
    /// `area` is the part of the picture, in pixels, that `image` shows; `e` is the picture itself.
    private func faces(_ image: CGImage, of area: CGRect, in e: CGRect, dark: Bool) -> [Hit]? {
        let request = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return nil }
        return (request.results ?? []).compactMap { face in
            let rect = Self.pixels(face.boundingBox, in: area)
            guard rect.intersects(e) else { return nil }
            let cut = !e.insetBy(dx: e.width * 0.01, dy: e.height * 0.01).contains(rect)
            let turned = abs(face.yaw?.doubleValue ?? 0) > 0.6
            var grow: CGFloat = 1
            if dark { grow += 0.15 }
            if turned { grow += 0.15 }
            if face.confidence < 0.7 { grow += 0.2 }
            if cut { grow += 0.35 }
            let clear = grow == 1
            // A head tipped sideways, up or down pokes out past its box, chin first. The box itself
            // is still right, so this only adds size and does not mark the reading as doubtful.
            let tilt = max(abs(face.roll?.doubleValue ?? 0), abs(face.pitch?.doubleValue ?? 0))
            grow += min(0.25, max(0, tilt - 0.15) * 0.7)
            return Hit(rect: rect, grow: grow, clear: clear)
        }
    }

    /// Where heads should be, judged from eyes, ears, nose, neck and shoulders, or the upper body.
    /// `someone` is true if any person is visible, even without a head to cover.
    private func heads(_ image: CGImage, in e: CGRect) -> (hits: [Hit], someone: Bool) {
        let pose = VNDetectHumanBodyPoseRequest()
        let body = VNDetectHumanRectanglesRequest()
        body.upperBodyOnly = true
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([pose, body])

        var found: [Hit] = []
        var someone = false
        for person in pose.results ?? [] {
            func point(_ joint: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                guard let p = try? person.recognizedPoint(joint), p.confidence > 0.2 else { return nil }
                return CGPoint(x: e.minX + p.location.x * e.width, y: e.minY + p.location.y * e.height)
            }
            func gap(_ a: CGPoint?, _ b: CGPoint?) -> CGFloat {
                guard let a, let b else { return 0 }
                return hypot(a.x - b.x, a.y - b.y)
            }
            if point(.leftShoulder) != nil || point(.rightShoulder) != nil || point(.neck) != nil { someone = true }
            let nose = point(.nose)
            let leftEye = point(.leftEye), rightEye = point(.rightEye)
            let leftEar = point(.leftEar), rightEar = point(.rightEar)
            let marks = [nose, leftEye, rightEye, leftEar, rightEar].compactMap { $0 }
            guard !marks.isEmpty else { continue }
            let sizes: [CGFloat] = [gap(leftEar, rightEar) * 1.1, gap(leftEye, rightEye) * 2.5,
                                    gap(nose, point(.neck)), gap(point(.leftShoulder), point(.rightShoulder)) * 0.45]
            guard let side = sizes.max(), side > 0 else { continue }
            let count = CGFloat(marks.count)
            let center = CGPoint(x: marks.reduce(0) { $0 + $1.x } / count, y: marks.reduce(0) { $0 + $1.y } / count)
            found.append(Hit(rect: Self.square(center, side), grow: 1.35, clear: false))
        }
        for person in body.results ?? [] where person.confidence > 0.4 {
            someone = true
            let r = Self.pixels(person.boundingBox, in: e)
            // Skip people whose head is already placed.
            if found.contains(where: { r.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }) { continue }
            let side = min(r.width, r.height) * 0.5
            found.append(Hit(rect: Self.square(CGPoint(x: r.midX, y: r.maxY - side * 0.6), side), grow: 1.5, clear: false))
        }
        return (found, someone || !found.isEmpty)
    }

    /// Follows whatever was under the cover from the last frame to this one.
    private func follow(_ rect: CGRect, from old: CGImage, to new: CGImage, in e: CGRect) -> CGRect? {
        let unit = CGRect(x: (rect.minX - e.minX) / e.width, y: (rect.minY - e.minY) / e.height,
                          width: rect.width / e.width, height: rect.height / e.height)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !unit.isNull, unit.width > 0.02, unit.height > 0.02 else { return nil }
        let handler = VNSequenceRequestHandler()
        let start = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: unit))
        guard (try? handler.perform([start], on: old)) != nil,
              let seed = start.results?.first as? VNDetectedObjectObservation else { return nil }
        let next = VNTrackObjectRequest(detectedObjectObservation: seed)
        guard (try? handler.perform([next], on: new)) != nil,
              let result = next.results?.first as? VNDetectedObjectObservation, result.confidence > 0.5 else { return nil }
        let r = Self.pixels(result.boundingBox, in: e)
        // Keep the size: the tracker shrinks boxes that slide out of the picture.
        return CGRect(x: r.midX - rect.width / 2, y: r.midY - rect.height / 2, width: rect.width, height: rect.height)
    }

    // MARK: - Tracking

    /// Pairs each known face with the nearest reading of similar size. Returns hit index by track index.
    private func pair(_ tracks: [Track], with hits: [Hit]) -> [Int: Int] {
        var options: [(track: Int, hit: Int, distance: CGFloat)] = []
        for (t, track) in tracks.enumerated() {
            for (h, hit) in hits.enumerated() {
                let size = max(track.rect.width, hit.rect.width)
                let distance = hypot(track.rect.midX - hit.rect.midX, track.rect.midY - hit.rect.midY) / size
                let ratio = size / max(min(track.rect.width, hit.rect.width), 1)
                if distance < 2.5, ratio < 2.5 { options.append((t, h, distance)) }
            }
        }
        var result: [Int: Int] = [:]
        var used = Set<Int>()
        for o in options.sorted(by: { $0.distance < $1.distance }) where result[o.track] == nil && !used.contains(o.hit) {
            result[o.track] = o.hit
            used.insert(o.hit)
        }
        return result
    }

    /// Adds readings that do not repeat a face already in the list.
    private func add(_ extra: [Hit], to hits: inout [Hit]) {
        for hit in extra where !hits.contains(where: { $0.rect.intersects(hit.rect) }) { hits.append(hit) }
    }

    private static func velocity(from a: CGRect, to b: CGRect, in seconds: Double) -> CGVector {
        CGVector(dx: (b.midX - a.midX) / seconds, dy: (b.midY - a.midY) / seconds)
    }

    /// True if, at its last known speed, most of the face would be out of the picture by now.
    private static func isLeaving(_ track: Track, _ e: CGRect) -> Bool {
        let t = max(track.blind, 0.03)
        let now = track.rect.offsetBy(dx: track.velocity.dx * t, dy: track.velocity.dy * t)
        let seen = now.intersection(e)
        return seen.isNull || seen.width * seen.height < 0.4 * now.width * now.height
    }

    /// Finds every face in a frame. The slower checks run only when a known face has gone missing,
    /// or now and then (`sweep`) to pick up faces the plain detector cannot see.
    private func update(_ tracks: [Track], frame: CGImage, before: CGImage?, in e: CGRect,
                        elapsed: Double, sweep: Bool, hints: [CGRect] = [],
                        scouted: [Hit] = []) -> [Track]? {
        guard var hits = faces(frame, of: e, in: e, dark: false) else { return nil }
        // The camera's own detector is a second opinion. It can be a frame behind, so allow for movement.
        add(hints.map { Hit(rect: Self.pixels($0, in: e), grow: 1.2, clear: false) }, to: &hits)
        add(scouted.map { Hit(rect: $0.rect, grow: $0.grow + 0.2, clear: false) }, to: &hits)
        var pairs = pair(tracks, with: hits)
        var someone = !hits.isEmpty
        if pairs.count < tracks.count || (hits.isEmpty && sweep) {
            let wide = e.insetBy(dx: -e.width * Self.margin, dy: -e.height * Self.margin)
            if let bright = brighten(frame), let more = faces(bright, of: wide, in: e, dark: true) { add(more, to: &hits) }
            pairs = pair(tracks, with: hits)
            if pairs.count < tracks.count || hits.isEmpty {
                let people = heads(frame, in: e)
                someone = someone || people.someone
                add(people.hits, to: &hits)
                pairs = pair(tracks, with: hits)
            }
        }

        var next: [Track] = []
        for (i, old) in tracks.enumerated() {
            if let h = pairs[i] {
                let hit = hits[h]
                var rect = hit.rect
                // A partial reading looks smaller than the face really is.
                if !hit.clear {
                    rect = Self.square(CGPoint(x: rect.midX, y: rect.midY), max(rect.width, rect.height, old.rect.width))
                }
                // Grow at once, shrink back gradually.
                next.append(Track(rect: rect, grow: max(hit.grow, old.grow - 1.5 * elapsed),
                                  velocity: Self.velocity(from: old.rect, to: rect, in: elapsed)))
                continue
            }
            var lost = old
            lost.misses += elapsed
            if let before, let rect = follow(old.rect, from: before, to: frame, in: e) {
                lost.velocity = Self.velocity(from: old.rect, to: rect, in: elapsed)
                lost.rect = rect
                lost.blind = 0
            } else {
                lost.blind += elapsed
            }
            // Reaches full size in about a fifth of a second.
            lost.grow = min(Self.maxGrow, max(old.grow, 1.2) + 4 * elapsed)
            let limit = someone ? Linger.someone : Self.isLeaving(lost, e) ? Linger.leaving : Linger.nobody
            if lost.blind <= limit, lost.misses <= limit + Linger.followed { next.append(lost) }
        }
        let taken = Set(pairs.values)
        for (h, hit) in hits.enumerated() where !taken.contains(h) {
            next.append(Track(rect: hit.rect, grow: hit.grow))
        }
        return next
    }

    /// The slower checks, run beside the camera while no face is known, so that looking for new faces
    /// does not cost video frames. Every frame still gets the plain check before it is used.
    private func scout(_ frame: CGImage, in e: CGRect, at time: Double, generation current: Int) {
        detectQueue.async {
            var hits: [Hit] = []
            let wide = e.insetBy(dx: -e.width * Self.margin, dy: -e.height * Self.margin)
            if let bright = self.brighten(frame), let found = self.faces(bright, of: wide, in: e, dark: true) { hits = found }
            self.add(self.heads(frame, in: e).hits, to: &hits)
            self.lock.lock(); defer { self.lock.unlock() }
            self.inFlight = false
            if current == self.generation { self.scouted = (hits, time) }
        }
    }

    /// Video frames. With `every` above 1 (high frame rates) detection runs beside recording so it
    /// does not stall frames, and covers are enlarged to allow for movement. Lost faces stay covered
    /// for a moment (see `Linger`). `hints` are faces the camera itself reported, as 0...1 of the frame.
    /// Returns nil if detection failed, so the caller drops the frame instead of
    /// saving it uncovered.
    func process(_ image: CIImage, at time: Double, every: Int, hints: [CGRect] = []) -> CIImage? {
        lock.lock()
        counter += 1
        let now = counter, current = generation
        let first = now == 1
        let due = !first && every > 1 && !inFlight && now - lastResult >= every
        if due { inFlight = true }
        let tracks = held, before = previous
        // Real time, because the camera slows down in low light.
        let elapsed = min(max(time - lastTime, 0.004), 0.5)
        let alert = time < alertUntil
        let found = time - scouted.time < 0.25 ? scouted.hits : []
        scouted.hits = []
        // Just after losing a face the full search stays in step with the video, to be safe.
        let scouting = every <= 1 && !first && !alert && tracks.isEmpty
        let send = scouting && !inFlight && now % 3 == 0
        if send { inFlight = true }
        lock.unlock()

        let e = image.extent
        let sweep = first || alert || !scouting && now % (3 * max(every, 1)) < max(every, 1)
        if first || every <= 1 {
            guard let frame = shrink(image, to: 1280),
                  let next = update(tracks, frame: frame, before: before, in: e, elapsed: elapsed, sweep: sweep,
                                    hints: hints, scouted: found)
            else {
                if send { lock.lock(); inFlight = false; lock.unlock() }
                if first { reset() }
                return nil
            }
            if send { scout(frame, in: e, at: time, generation: current) }
            lock.lock()
            store(next, frame: frame, number: now, time: time)
            lock.unlock()
        } else if due {
            detectQueue.async {
                let frame = self.shrink(image, to: 1280)
                let next = frame.flatMap {
                    self.update(tracks, frame: $0, before: before, in: e, elapsed: elapsed, sweep: sweep, hints: hints)
                }
                self.lock.lock(); defer { self.lock.unlock() }
                self.inFlight = false
                guard current == self.generation else { return }
                self.failed = next == nil
                if let next, let frame { self.store(next, frame: frame, number: now, time: time) }
            }
        }

        lock.lock()
        let age = max(0, time - lastTime)
        let covers = held.map { t -> (CGRect, CGFloat) in
            guard every > 1 else { return (t.rect, t.grow) }
            // The box is a few frames old: allow for how far the face may have moved since.
            let travel = t.speed * age / max(t.rect.width, 1)
            return (t.rect, min(Self.maxGrow * 1.25, t.grow * 1.2 + travel))
        }
        let broken = failed
        lock.unlock()
        return broken ? nil : draw(covers, on: image)
    }

    /// Call with `lock` held.
    private func store(_ next: [Track], frame: CGImage, number: Int, time: Double) {
        if next.count < held.count { alertUntil = time + 1 }
        held = next; previous = frame; lastResult = number; lastTime = time
    }

    /// Faces being covered on screen right now, as 0...1 of the frame.
    func liveBoxes(in size: CGSize) -> [CGRect] {
        lock.lock(); defer { lock.unlock() }
        return held.map { CGRect(x: $0.rect.minX / size.width, y: $0.rect.minY / size.height,
                                 width: $0.rect.width / size.width, height: $0.rect.height / size.height) }
    }

    /// Stills: searches the picture itself, then adds any face the live view was covering but the
    /// still search missed.
    func processStill(_ image: CIImage, live: [CGRect]) -> CIImage? {
        let e = image.extent
        guard let frame = shrink(image, to: 2048),
              let found = update([], frame: frame, before: nil, in: e, elapsed: 0.5, sweep: true) else { return nil }
        var covers = found.map { ($0.rect, $0.grow) }
        for box in live {
            let rect = Self.pixels(box, in: e)
            if !found.contains(where: { $0.rect.intersects(rect) }) { covers.append((rect, 1.5)) }
        }
        return draw(covers, on: image)
    }

    private func draw(_ faces: [(CGRect, CGFloat)], on image: CIImage) -> CIImage? {
        guard let cover = Cover.image else { return nil }
        var out = image
        for (face, grow) in faces {
            let w = face.width * Self.coverage * grow, h = face.height * Self.coverage * grow
            let scale = max(w / cover.extent.width, h / cover.extent.height)
            let art = cover.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            // Shift up a little so forehead and hairline are covered too.
            let dx = face.midX - art.extent.midX
            let dy = face.midY + face.height * Self.lift - art.extent.midY
            out = art.transformed(by: CGAffineTransform(translationX: dx, y: dy)).composited(over: out)
        }
        return out.cropped(to: image.extent)
    }

    static func apply(_ style: Style, to image: CIImage) -> CIImage {
        switch style {
        case .standard: return image
        case .vibrant:
            let f = CIFilter.vibrance(); f.inputImage = image; f.amount = 0.6
            return f.outputImage ?? image
        case .warm, .cool:
            let f = CIFilter.temperatureAndTint(); f.inputImage = image
            f.neutral = CIVector(x: 6500, y: 0)
            f.targetNeutral = CIVector(x: style == .warm ? 5400 : 7800, y: 0)
            return f.outputImage ?? image
        case .mono:
            let f = CIFilter.photoEffectMono(); f.inputImage = image
            return f.outputImage ?? image
        }
    }
}
