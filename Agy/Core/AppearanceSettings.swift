import SwiftUI
import Combine
import UIKit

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

/// 全局主题强调色（支持即时切换，默认采用 Stitch Obsidian Studio 熔岩橙）
enum AccentTheme: String, CaseIterable, Identifiable {
    case ember
    case system
    case indigo
    case emerald
    case amber
    case rose
    case graphite

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ember:    return "熔岩橙"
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
        case .ember:    return AgyTheme.emberCoral
        case .system:   return Color(uiColor: uiColor)
        case .indigo:   return Color(uiColor: uiColor)
        case .emerald:  return Color(uiColor: uiColor)
        case .amber:    return Color(uiColor: uiColor)
        case .rose:     return Color(uiColor: uiColor)
        case .graphite: return AgyTheme.textPrimary
        }
    }

    /// 强调色背景上的前景色（确保极简灰主题在浅色/深色模式下均具备高对比度）
    var onColor: Color {
        self == .graphite ? AgyTheme.canvas : .white
    }

    var uiColor: UIColor {
        switch self {
        case .ember:    return AgyTheme.emberCoralUI
        case .system:   return .systemBlue
        case .indigo:   return .systemIndigo
        case .emerald:  return UIColor(red: 0.12, green: 0.72, blue: 0.50, alpha: 1)
        case .amber:    return UIColor(red: 0.91, green: 0.62, blue: 0.21, alpha: 1)
        case .rose:     return UIColor(red: 0.90, green: 0.28, blue: 0.46, alpha: 1)
        case .graphite: return AgyTheme.textPrimaryUI
        }
    }

    /// 用户消息气泡底色（熔岩橙采用 Stitch 定制暖炭底色，其余强调色采用精准低饱和通透底色）
    var userBubbleFill: Color {
        if self == .ember {
            return AgyTheme.emberWash
        }
        return Color(uiColor: UIColor { traits in
            let alpha: CGFloat = traits.userInterfaceStyle == .dark ? 0.18 : 0.10
            return self.uiColor.resolvedColor(with: traits).withAlphaComponent(alpha)
        })
    }

    /// 用户消息气泡 1px 结构描边色
    var userBubbleBorder: Color {
        if self == .ember {
            return AgyTheme.emberEdge
        }
        return Color(uiColor: UIColor { traits in
            let alpha: CGFloat = traits.userInterfaceStyle == .dark ? 0.34 : 0.22
            return self.uiColor.resolvedColor(with: traits).withAlphaComponent(alpha)
        })
    }
}

/// 不可变轻量化外观快照：向消息行/Markdown 段落按值传递，彻底避免数百个叶节点各自订阅 ObservableObject
struct AppearanceSnapshot: Equatable {
    let fontScale: FontScaleLevel
    let accentTheme: AccentTheme

    var accent: Color { accentTheme.color }
    var onAccent: Color { accentTheme.onColor }
    var accentUIColor: UIColor { accentTheme.uiColor }
    var scale: CGFloat { fontScale.multiplier }
    var bodySize: CGFloat { (15.5 * scale).rounded(.toNearestOrAwayFromZero) }
    var inlineCodeSize: CGFloat { (13.5 * scale).rounded(.toNearestOrAwayFromZero) }
    var codeBlockSize: CGFloat { (12.5 * scale).rounded(.toNearestOrAwayFromZero) }
    var mathSize: CGFloat { (16.5 * scale).rounded(.toNearestOrAwayFromZero) }

    func headingSize(_ level: Int) -> CGFloat {
        let base: CGFloat
        switch level {
        case 1: base = 20.5
        case 2: base = 18.0
        case 3: base = 16.0
        default: base = 15.0
        }
        return (base * scale).rounded(.toNearestOrAwayFromZero)
    }

    static let `default` = AppearanceSnapshot(fontScale: .standard, accentTheme: .ember)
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
        let savedTheme = UserDefaults.standard.string(forKey: "agy_accent_theme_v1")
        self.accentTheme = savedTheme.flatMap(AccentTheme.init(rawValue:)) ?? .ember
    }

    var snapshot: AppearanceSnapshot {
        AppearanceSnapshot(fontScale: fontScale, accentTheme: accentTheme)
    }

    var accent: Color { accentTheme.color }
    var onAccent: Color { accentTheme.onColor }
    var accentUIColor: UIColor { accentTheme.uiColor }
    var scale: CGFloat { fontScale.multiplier }
    var bodySize: CGFloat { snapshot.bodySize }
    var inlineCodeSize: CGFloat { snapshot.inlineCodeSize }
    var codeBlockSize: CGFloat { snapshot.codeBlockSize }
    var mathSize: CGFloat { snapshot.mathSize }

    func headingSize(_ level: Int) -> CGFloat {
        snapshot.headingSize(level)
    }
}
