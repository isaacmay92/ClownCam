import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import UIKit

/// Finds faces and draws Clown.png over them. Every saved pixel goes through here.
final class FaceOverlay {
    /// Size of the clown relative to the detected face box. Bigger is safer.
    static let coverage: CGFloat = 1.8

    static let clown: CIImage? = {
        guard let url = Bundle.main.url(forResource: "Clown", withExtension: "png") else { return nil }
        return CIImage(contentsOf: url)
    }()

    private var held: [(rect: CGRect, ttl: Int)] = []
    private var counter = 0

    private let lock = NSLock()
    private let detectQueue = DispatchQueue(label: "clowncam.faces", qos: .userInteractive)
    private var inFlight = false
    private var failed = false
    private var generation = 0
    private var lastResult = 0

    func reset() {
        lock.lock(); defer { lock.unlock() }
        held = []; counter = 0; lastResult = 0; failed = false; generation += 1
    }

    /// Call with `lock` held.
    private func merge(_ found: [CGRect], hold: Int, elapsed: Int) {
        var next = found.map { (rect: $0, ttl: hold) }
        for old in held where old.ttl > 0 {
            if !found.contains(where: { $0.intersects(old.rect) }) {
                next.append((rect: old.rect, ttl: old.ttl - elapsed))
            }
        }
        held = next
    }

    private func detect(_ image: CIImage) -> [CGRect]? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        let e = image.extent
        return (request.results ?? []).map { face in
            let b = face.boundingBox   // normalised, origin bottom-left, like Core Image
            return CGRect(x: e.minX + b.minX * e.width, y: e.minY + b.minY * e.height,
                          width: b.width * e.width, height: b.height * e.height)
        }
    }

    /// Video frames. With `every` above 1 (high frame rates) detection runs beside recording so it
    /// does not stall frames, and boxes are padded to allow for movement. Lost faces stay covered.
    /// Returns nil if detection failed, so the caller drops the frame instead of saving it uncovered.
    func process(_ image: CIImage, every: Int, hold: Int) -> CIImage? {
        lock.lock()
        counter += 1
        let now = counter, current = generation
        let first = now == 1
        let due = !first && every > 1 && !inFlight && now - lastResult >= every
        if due { inFlight = true }
        lock.unlock()

        if first || every <= 1 {
            guard let found = detect(image) else { if first { reset() }; return nil }
            lock.lock()
            merge(found, hold: hold, elapsed: 1)
            lastResult = now
            lock.unlock()
        } else if due {
            detectQueue.async {
                let found = self.detect(image)
                self.lock.lock(); defer { self.lock.unlock() }
                self.inFlight = false
                guard current == self.generation else { return }
                self.failed = found == nil
                if let found {
                    self.merge(found, hold: hold, elapsed: now - self.lastResult)
                    self.lastResult = now
                }
            }
        }

        lock.lock()
        let pad: CGFloat = every > 1 ? -0.1 : 0
        let boxes = held.map { $0.rect.insetBy(dx: $0.rect.width * pad, dy: $0.rect.height * pad) }
        let broken = failed
        lock.unlock()
        return broken ? nil : draw(boxes, on: image)
    }

    /// Stills: detect on the full-resolution picture itself.
    func processStill(_ image: CIImage) -> CIImage? {
        guard let found = detect(image) else { return nil }
        return draw(found, on: image)
    }

    private func draw(_ faces: [CGRect], on image: CIImage) -> CIImage? {
        guard let clown = Self.clown else { return nil }
        var out = image
        for face in faces {
            let w = face.width * Self.coverage, h = face.height * Self.coverage
            let scale = max(w / clown.extent.width, h / clown.extent.height)
            let art = clown.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            // Shift up a little so forehead and hairline are covered too.
            let dx = face.midX - art.extent.midX
            let dy = face.midY + face.height * 0.2 - art.extent.midY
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
