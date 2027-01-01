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

/// Picked automatically: the best the phone can record while still covering faces on every frame.
struct VideoSpec {
    let width: Int32, height: Int32, fps: Int
    static let standard = VideoSpec(width: 1920, height: 1080, fps: 30)
    /// Best first.
    static let video = [VideoSpec(width: 3840, height: 2160, fps: 30), standard]
    static let slomo = [VideoSpec(width: 1920, height: 1080, fps: 120)]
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
    var aspect = Aspect.fourThree
    var flash = Flash.auto
    /// Lights the subject with the screen while the front camera captures. Remembered between launches.
    var screenLight = UserDefaults.standard.bool(forKey: "screenLight")
    var usesScreenLight: Bool { screenLight && (front || mode == .dual) }
    var style = Style.standard
    var actionMode = false         // Beta
    var livePhoto = false          // Beta
    var night = false              // Beta
    var mirrorFront = false
    var timer = 0
    var exposure: Float = 0
    var saveLocation = false
}
