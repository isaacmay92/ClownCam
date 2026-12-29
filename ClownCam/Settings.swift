import AVFoundation

enum Mode: String, CaseIterable, Identifiable {
    case timeLapse = "TIME-LAPSE (Beta)"
    case slomo = "SLO-MO (Beta)"
    case video = "VIDEO"
    case photo = "PHOTO"
    case pano = "PANO (Beta)"
    case dual = "DUAL (Beta)"
    var id: String { rawValue }
    var isMovie: Bool { self == .video || self == .slomo || self == .timeLapse || self == .dual }
}

/// Resolution / frame-rate pairs, matching the choices in Apple's Camera app.
/// Only the pairs the current camera supports are offered.
struct VideoSpec: Hashable, Identifiable {
    let width: Int32, height: Int32, fps: Int
    var id: String { label }
    var label: String {
        let res = width == 3840 ? "4K" : width == 1920 ? "1080p HD" : "720p HD"
        let beta = (width == 3840 && fps >= 60) || fps >= 120
        return "\(res) · \(fps)" + (beta ? " (Beta)" : "")
    }
    static let video: [VideoSpec] = [
        .init(width: 1280, height: 720, fps: 30),
        .init(width: 1920, height: 1080, fps: 25), .init(width: 1920, height: 1080, fps: 30),
        .init(width: 1920, height: 1080, fps: 60),
        .init(width: 3840, height: 2160, fps: 24), .init(width: 3840, height: 2160, fps: 25),
        .init(width: 3840, height: 2160, fps: 30), .init(width: 3840, height: 2160, fps: 60),
        .init(width: 3840, height: 2160, fps: 100), .init(width: 3840, height: 2160, fps: 120)
    ]
    static let slomo: [VideoSpec] = [
        .init(width: 1920, height: 1080, fps: 120), .init(width: 1920, height: 1080, fps: 240),
        .init(width: 3840, height: 2160, fps: 120)
    ]
    static let standard = VideoSpec(width: 1920, height: 1080, fps: 30)
}

enum Aspect: String, CaseIterable { case fourThree = "4:3", square = "1:1", wide = "16:9" }
enum Flash: String, CaseIterable { case auto = "Auto", on = "On", off = "Off" }

/// Filters that imitate Photographic Styles. These are NOT Apple's styles.
enum Style: String, CaseIterable {
    case standard = "Standard"
    case vibrant = "Vibrant (Beta)"
    case warm = "Warm (Beta)"
    case cool = "Cool (Beta)"
    case mono = "Mono (Beta)"
}

struct Settings {
    var mode: Mode = .photo
    var front = false
    var videoSpec = VideoSpec.standard
    var slomoSpec = VideoSpec.slomo[0]
    var megapixels = 24
    var aspect = Aspect.fourThree
    var flash = Flash.auto
    var style = Style.standard
    var highEfficiency = true      // HEIF / HEVC, otherwise JPEG / H.264
    var hdrVideo = false           // Beta
    var proRes = false             // Beta
    var actionMode = false         // Beta
    var livePhoto = false          // Beta
    var night = false              // Beta
    var mirrorFront = false
    var timer = 0
    var exposure: Float = 0
    var saveLocation = false
}
