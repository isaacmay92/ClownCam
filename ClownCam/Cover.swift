import CoreImage
import ImageIO
import UIKit

/// The picture drawn over faces: the user's own if they chose one, otherwise a built-in one.
enum Cover {
    private static let lock = NSLock()
    /// Built-in covers. The raw value is the PNG's name; the first is the default.
    enum BuiltIn: String, CaseIterable { case smiley = "Smiley", clown = "Clown" }

    private static let art: [BuiltIn: CIImage] = {
        var found: [BuiltIn: CIImage] = [:]
        for item in BuiltIn.allCases {
            if let url = Bundle.main.url(forResource: item.rawValue, withExtension: "png") {
                found[item] = CIImage(contentsOf: url)
            }
        }
        return found
    }()
    private static let key = "builtInCover"
    private static var chosen = BuiltIn(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .smiley
    private static var custom: CIImage? = (try? Data(contentsOf: file)).flatMap { CIImage(data: $0) }

    private static var file: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Cover.png")
    }

    /// Read from the camera and detection queues, changed from Settings.
    static var image: CIImage? {
        lock.lock(); defer { lock.unlock() }
        return custom ?? art[chosen]
    }

    /// The built-in cover in use, or nil when the user's own picture is.
    static var current: BuiltIn? {
        lock.lock(); defer { lock.unlock() }
        return custom == nil ? chosen : nil
    }

    static var thumbnail: UIImage? {
        if let current { return UIImage(named: current.rawValue + ".png") }
        return UIImage(contentsOfFile: file.path)
    }

    /// Saves and starts using a new cover. Returns false, keeping the current one, if it can't be used.
    static func choose(_ data: Data) -> Bool {
        guard let art = prepare(data), let png = art.pngData(), let next = CIImage(data: png) else { return false }
        do {
            try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try png.write(to: file, options: .atomic)
        } catch { return false }
        lock.lock(); custom = next; lock.unlock()
        return true
    }

    static func use(_ item: BuiltIn) {
        try? FileManager.default.removeItem(at: file)
        UserDefaults.standard.set(item.rawValue, forKey: key)
        lock.lock(); custom = nil; chosen = item; lock.unlock()
    }

    /// Shrinks the picture, trims empty edges, and blacks out see-through areas over the face.
    private static func prepare(_ data: Data) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1400
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let full = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let art = trimmed(full) else { return nil }

        let size = CGSize(width: art.width, height: art.height)
        let side = min(size.width, size.height)
        // Where FaceOverlay.draw puts the face within the art, with some margin.
        let face = side / FaceOverlay.coverage
        let radius = face * 0.7
        let center = CGPoint(x: size.width / 2, y: size.height / 2 + face * FaceOverlay.lift)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { c in
            UIColor.black.setFill()
            c.cgContext.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                               width: radius * 2, height: radius * 2))
            UIImage(cgImage: art).draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Cuts off transparent edges, which would otherwise make the cover smaller than the face.
    private static func trimmed(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                    bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where pixels[(y * w + x) * 4 + 3] > 127 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }   // nothing visible
        return image.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
    }
}
