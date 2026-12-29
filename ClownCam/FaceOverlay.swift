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

    func reset() { held = []; counter = 0 }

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

    /// Video frames. `every` skips detection at high frame rates; lost faces stay covered for a while.
    /// Returns nil if detection failed, so the caller drops the frame instead of saving it uncovered.
    func process(_ image: CIImage, every: Int, hold: Int) -> CIImage? {
        counter += 1
        if counter % max(every, 1) == 0 || counter == 1 {
            guard let found = detect(image) else { return nil }
            var next = found.map { (rect: $0, ttl: hold) }
            for old in held where old.ttl > 0 {
                if !found.contains(where: { $0.intersects(old.rect) }) {
                    next.append((rect: old.rect, ttl: old.ttl - max(every, 1)))
                }
            }
            held = next
        }
        return draw(held.map { $0.rect }, on: image)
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
