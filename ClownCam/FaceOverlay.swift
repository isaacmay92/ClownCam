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
        var step: CGFloat = 0      // movement per frame
        var misses = 0             // frames since a detector last saw it
        var blind = 0              // frames since anything, including the tracker, placed it
    }

    /// One reading from a detector.
    private struct Hit { var rect: CGRect; var grow: CGFloat; var clear: Bool }

    private static let maxGrow: CGFloat = 2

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

    func reset() {
        lock.lock(); defer { lock.unlock() }
        held = []; previous = nil; counter = 0; lastResult = 0; failed = false; generation += 1
    }

    // MARK: - Detectors

    /// A smaller copy is quicker to search, and shrinking it evens out low-light noise.
    private func shrink(_ image: CIImage, to side: CGFloat) -> CGImage? {
        let k = min(1, side / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        return context.createCGImage(small, from: small.extent.integral)
    }

    /// Lifts shadows so faces stand out in low light. Only used for finding faces.
    private func brighten(_ image: CGImage) -> CGImage? {
        let source = CIImage(cgImage: image)
        let gamma = CIFilter.gammaAdjust()
        gamma.inputImage = source
        gamma.power = 0.5
        guard let out = gamma.outputImage else { return nil }
        return context.createCGImage(out, from: source.extent)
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
    private func faces(_ image: CGImage, in e: CGRect, dark: Bool) -> [Hit]? {
        let request = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return nil }
        return (request.results ?? []).map { face in
            let b = face.boundingBox
            let cut = b.minX < 0.01 || b.minY < 0.01 || b.maxX > 0.99 || b.maxY > 0.99
            let turned = abs(face.yaw?.doubleValue ?? 0) > 0.6
            var grow: CGFloat = 1
            if dark { grow += 0.15 }
            if turned { grow += 0.15 }
            if face.confidence < 0.7 { grow += 0.2 }
            if cut { grow += 0.35 }
            return Hit(rect: Self.pixels(b, in: e), grow: grow, clear: grow == 1)
        }
    }

    /// Where heads should be, judged from eyes, ears, nose, neck and shoulders, or the upper body.
    private func heads(_ image: CGImage, in e: CGRect) -> [Hit] {
        let pose = VNDetectHumanBodyPoseRequest()
        let body = VNDetectHumanRectanglesRequest()
        body.upperBodyOnly = true
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([pose, body])

        var found: [Hit] = []
        for person in pose.results ?? [] {
            func point(_ joint: VNHumanBodyPoseObservation.JointName) -> CGPoint? {
                guard let p = try? person.recognizedPoint(joint), p.confidence > 0.2 else { return nil }
                return CGPoint(x: e.minX + p.location.x * e.width, y: e.minY + p.location.y * e.height)
            }
            func gap(_ a: CGPoint?, _ b: CGPoint?) -> CGFloat {
                guard let a, let b else { return 0 }
                return hypot(a.x - b.x, a.y - b.y)
            }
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
            let r = Self.pixels(person.boundingBox, in: e)
            // Skip people whose head is already placed.
            if found.contains(where: { r.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }) { continue }
            let side = min(r.width, r.height) * 0.5
            found.append(Hit(rect: Self.square(CGPoint(x: r.midX, y: r.maxY - side * 0.6), side), grow: 1.5, clear: false))
        }
        return found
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
              let result = next.results?.first as? VNDetectedObjectObservation, result.confidence > 0.3 else { return nil }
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

    /// Finds every face in a frame. The slower checks run only when a known face has gone missing,
    /// or now and then (`sweep`) to pick up faces the plain detector cannot see.
    private func update(_ tracks: [Track], frame: CGImage, before: CGImage?, in e: CGRect,
                        hold: Int, elapsed: Int, sweep: Bool) -> [Track]? {
        guard var hits = faces(frame, in: e, dark: false) else { return nil }
        var pairs = pair(tracks, with: hits)
        if pairs.count < tracks.count || (hits.isEmpty && sweep) {
            if let bright = brighten(frame), let more = faces(bright, in: e, dark: true) { add(more, to: &hits) }
            pairs = pair(tracks, with: hits)
            if pairs.count < tracks.count || hits.isEmpty {
                add(heads(frame, in: e), to: &hits)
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
                let moved = hypot(rect.midX - old.rect.midX, rect.midY - old.rect.midY) / CGFloat(max(elapsed, 1))
                // Grow at once, shrink back gradually.
                next.append(Track(rect: rect, grow: max(hit.grow, old.grow - 0.05 * CGFloat(elapsed)), step: moved))
                continue
            }
            var lost = old
            lost.misses += elapsed
            if let before, let rect = follow(old.rect, from: before, to: frame, in: e) {
                lost.step = hypot(rect.midX - old.rect.midX, rect.midY - old.rect.midY) / CGFloat(max(elapsed, 1))
                lost.rect = rect
                lost.blind = 0
            } else {
                lost.blind += elapsed
            }
            // Reaches full size a third of the way through the hold time.
            lost.grow = min(Self.maxGrow, max(old.grow, 1.2) + 2.4 * CGFloat(elapsed) / CGFloat(max(hold, 1)))
            if lost.blind <= hold, lost.misses <= hold * 3 { next.append(lost) }
        }
        let taken = Set(pairs.values)
        for (h, hit) in hits.enumerated() where !taken.contains(h) {
            next.append(Track(rect: hit.rect, grow: hit.grow))
        }
        return next
    }

    /// Video frames. With `every` above 1 (high frame rates) detection runs beside recording so it
    /// does not stall frames, and covers are enlarged to allow for movement. Lost faces stay covered
    /// for `hold` frames. Returns nil if detection failed, so the caller drops the frame instead of
    /// saving it uncovered.
    func process(_ image: CIImage, every: Int, hold: Int) -> CIImage? {
        lock.lock()
        counter += 1
        let now = counter, current = generation
        let first = now == 1
        let due = !first && every > 1 && !inFlight && now - lastResult >= every
        if due { inFlight = true }
        let tracks = held, before = previous, elapsed = max(1, now - lastResult)
        lock.unlock()

        let e = image.extent
        let sweep = first || now % (6 * max(every, 1)) < max(every, 1)
        if first || every <= 1 {
            guard let frame = shrink(image, to: 1280),
                  let next = update(tracks, frame: frame, before: before, in: e, hold: hold, elapsed: elapsed, sweep: sweep)
            else { if first { reset() }; return nil }
            lock.lock()
            held = next; previous = frame; lastResult = now
            lock.unlock()
        } else if due {
            detectQueue.async {
                let frame = self.shrink(image, to: 1280)
                let next = frame.flatMap {
                    self.update(tracks, frame: $0, before: before, in: e, hold: hold, elapsed: elapsed, sweep: sweep)
                }
                self.lock.lock(); defer { self.lock.unlock() }
                self.inFlight = false
                guard current == self.generation else { return }
                self.failed = next == nil
                if let next { self.held = next; self.previous = frame; self.lastResult = now }
            }
        }

        lock.lock()
        let age = CGFloat(now - lastResult)
        let covers = held.map { t -> (CGRect, CGFloat) in
            guard every > 1 else { return (t.rect, t.grow) }
            // The box is a few frames old: allow for how far the face may have moved since.
            let travel = t.step * age / max(t.rect.width, 1)
            return (t.rect, min(Self.maxGrow * 1.25, t.grow * 1.2 + travel))
        }
        let broken = failed
        lock.unlock()
        return broken ? nil : draw(covers, on: image)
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
              let found = update([], frame: frame, before: nil, in: e, hold: 1, elapsed: 1, sweep: true) else { return nil }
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
