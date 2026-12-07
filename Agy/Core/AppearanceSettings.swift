import SwiftUI
import Combine

/// 对标 OpenMinis FontSettings：6 档全局聊天字号缩放
enum FontScaleLevel: Int, CaseIterable, Identifiable, Comparable {
    case xSmall = -2
    case small = -1
    case standard = 0
    case medium = 1
    case large = 2
    case extraLarge = 3

    var id: Int { rawValue }

    static func < (lhs: FontScaleLevel, rhs: FontScaleLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var multiplier: CGFloat {
        switch self {
        case .xSmall:     return 0.88
        case .small:      return 0.94
        case .standard:   return 1.00
        case .medium:     return 1.06
        case .large:      return 1.12
        case .extraLarge: return 1.21
        }
    }

    var label: String {
        switch self {
        case .xSmall:     return "极小"
        case .small:      return "偏小"
        case .standard:   return "标准"
        case .medium:     return "偏大"
        case .large:      return "大"
        case .extraLarge: return "特大"
        }
    }
}

/// 全局主题强调色（支持即时切换）
enum AccentTheme: String, CaseIterable, Identifiable {
    case system
    case indigo
    case emerald
    case amber
    case rose
    case graphite

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system:   return "经典蓝"
        case .indigo:   return "极客靛"
        case .emerald:  return "翡翠绿"
        case .amber:    return "暖阳橙"
        case .rose:     return "蔷薇粉"
        case .graphite: return "极简灰"
        }
    }

    var color: Color {
        switch self {
        case .system:   return .blue
        case .indigo:   return .indigo
        case .emerald:  return Color(red: 0.08, green: 0.65, blue: 0.45)
        case .amber:    return .orange
        case .rose:     return Color(red: 0.90, green: 0.25, blue: 0.44)
        case .graphite: return Color(.label)
        }
    }

    /// 强调色背景上的前景色（确保极简灰主题在浅色/深色模式下均具备高对比度）
    var onColor: Color {
        self == .graphite ? Color(.systemBackground) : .white
    }

    var uiColor: UIColor {
        switch self {
        case .system:   return .systemBlue
        case .indigo:   return .systemIndigo
        case .emerald:  return UIColor(red: 0.08, green: 0.65, blue: 0.45, alpha: 1)
        case .amber:    return .systemOrange
        case .rose:     return UIColor(red: 0.90, green: 0.25, blue: 0.44, alpha: 1)
        case .graphite: return .label
        }
    }
}

@MainActor
final class AppearanceSettings: ObservableObject {
    static let shared = AppearanceSettings()

    @Published var fontScale: FontScaleLevel {
        didSet { UserDefaults.standard.set(fontScale.rawValue, forKey: "agy_font_scale_v1") }
    }

    @Published var accentTheme: AccentTheme {
        didSet { UserDefaults.standard.set(accentTheme.rawValue, forKey: "agy_accent_theme_v1") }
    }

    private init() {
        let savedScale = UserDefaults.standard.object(forKey: "agy_font_scale_v1") as? Int
        self.fontScale = savedScale.flatMap(FontScaleLevel.init(rawValue:)) ?? .standard
        let savedTheme = UserDefaults.standard.string(forKey: "agy_accent_theme_v1") ?? AccentTheme.system.rawValue
        self.accentTheme = AccentTheme(rawValue: savedTheme) ?? .system
    }

    var accent: Color { accentTheme.color }
    var onAccent: Color { accentTheme.onColor }
    var accentUIColor: UIColor { accentTheme.uiColor }
    var scale: CGFloat { fontScale.multiplier }
    var bodySize: CGFloat { (16.5 * scale).rounded(.toNearestOrAwayFromZero) }
    var inlineCodeSize: CGFloat { (14.5 * scale).rounded(.toNearestOrAwayFromZero) }
    var codeBlockSize: CGFloat { (12.5 * scale).rounded(.toNearestOrAwayFromZero) }
    var mathSize: CGFloat { (17.5 * scale).rounded(.toNearestOrAwayFromZero) }

    func headingSize(_ level: Int) -> CGFloat {
        let base: CGFloat
        switch level {
        case 1: base = 22
        case 2: base = 19
        case 3: base = 17
        default: base = 15.5
        }
        return (base * scale).rounded(.toNearestOrAwayFromZero)
    }
}
