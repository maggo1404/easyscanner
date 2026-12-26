import SwiftUI
import UIKit

/// The brand's colours and the layout constants. Brand hues are Android's
/// (values/colors.xml); each has a light and a dark value, and a stronger one
/// for Increase Contrast. Backgrounds and labels are the system's own.
enum Theme {
    /// Brand amber for tint, symbols and text. Darkened in light mode, where
    /// the brand's #F59300 is only 2.3:1 on white.
    static let accent = dynamic(light: 0xA04B00, dark: 0xFFA746, highLight: 0x7A3800, highDark: 0xFFBB6D)
    /// Fill of the prominent button; `onAccent` on it is above 8:1.
    static let accentFill = dynamic(light: 0xF59300, dark: 0xFFA746, highLight: 0xF59300, highDark: 0xFFBB6D)
    static let onAccent = dynamic(light: 0x0F0703, dark: 0x0F0703, highLight: 0x000000, highDark: 0x000000)
    static let success = dynamic(light: 0x1C7029, dark: 0x4CC95A, highLight: 0x155C20, highDark: 0x6FE07C)
    static let warning = dynamic(light: 0x785800, dark: 0xDDB13A, highLight: 0x5C4300, highDark: 0xF0CB62)
    static let danger = dynamic(light: 0xC0101C, dark: 0xFF6B6E, highLight: 0x99000F, highDark: 0xFF9395)
    /// Text on a `danger` fill.
    static let onDanger = dynamic(light: 0xFFFFFF, dark: 0x0F0703, highLight: 0xFFFFFF, highDark: 0x000000)
    static let neutral = dynamic(light: 0x5F5F63, dark: 0xA5A5AA, highLight: 0x4A4A4E, highDark: 0xC7C7CC)
    /// Behind the 3D cloud.
    static let canvas = dynamic(light: 0xF2F2F7, dark: 0x080808, highLight: 0xFFFFFF, highDark: 0x000000)

    /// The cloud's confirmation levels, pending first, on a surface that
    /// follows the appearance. Over the camera the overlay keeps the brand values.
    static func level(_ i: Int) -> Color {
        switch min(max(i, 0), 3) {
        case 0: return dynamic(light: 0x6E6E73, dark: 0x8C8C8C, highLight: 0x4A4A4E, highDark: 0xAEAEB2)
        case 1: return dynamic(light: 0xA85000, dark: 0xF59300, highLight: 0x7A3800, highDark: 0xFFA746)
        case 2: return dynamic(light: 0x4F7A00, dark: 0xABD64D, highLight: 0x3A5A00, highDark: 0xC4EC6A)
        default: return dynamic(light: 0x137A2A, dark: 0x31AA40, highLight: 0x0D5C1F, highDark: 0x4CC95A)
        }
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    enum Radius {
        static let s: CGFloat = 10
        static let m: CGFloat = 14
        static let l: CGFloat = 22
    }

    /// The default control size of iOS, in points.
    static let minTarget: CGFloat = 44

    private static func dynamic(light: UInt32, dark: UInt32, highLight: UInt32, highDark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let high = traits.accessibilityContrast == .high
            if traits.userInterfaceStyle == .dark { return UIColor(themeRGB: high ? highDark : dark) }
            return UIColor(themeRGB: high ? highLight : light)
        })
    }
}

/// "iPhone" or "iPad", for texts that mean the device itself. Read from the
/// hardware's name, so that any thread may ask.
enum DeviceName {
    static let current: String = {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        return model.hasPrefix("iPad") ? "iPad" : "iPhone"
    }()
}

extension UIColor {
    /// An opaque sRGB colour from 0xRRGGBB.
    convenience init(themeRGB v: UInt32) {
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

/// What a status means. Each has a colour and a symbol of its own shape, so
/// that colour is never the only signal.
enum Tone: CaseIterable, Hashable {
    case neutral, accent, success, warning, danger

    var color: Color {
        switch self {
        case .neutral: return Theme.neutral
        case .accent: return Theme.accent
        case .success: return Theme.success
        case .warning: return Theme.warning
        case .danger: return Theme.danger
        }
    }

    var symbol: String {
        switch self {
        case .neutral: return "info.circle"
        case .accent: return "arrow.right.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .danger: return "xmark.octagon.fill"
        }
    }

    /// Spoken before a status text; nil where the text says enough.
    var spokenName: String? {
        switch self {
        case .neutral, .accent: return nil
        case .success: return String(localized: "Done")
        case .warning: return String(localized: "Warning")
        case .danger: return String(localized: "Error")
        }
    }

    /// The system's notification haptic for this outcome.
    var feedback: SensoryFeedback? {
        switch self {
        case .neutral, .accent: return nil
        case .success: return .success
        case .warning: return .warning
        case .danger: return .error
        }
    }
}
