import SwiftUI
import UIKit

/// Antigravity Obsidian Studio 统一视觉令牌（Stitch 设计系统双主题动态适配）
/// - 深色模式：Obsidian Slate (#0B0C0F) + Carbon Surface (#13151B) + Graphite Panel (#171920) + Hairline Ink (#232732)
/// - 浅色模式：Warm Porcelain (#F6F6F8) + Pure Surface (#FFFFFF) + Cool Pill (#ECEEF3) + Hairline (#E2E5EE)
/// - 零重模糊、零大面积动态阴影，全部通过精确明度层级与 0.5pt–1pt 结构细线实现 120fps 高帧率渲染
enum AgyTheme {
    private static func dynamic(light: UInt32, dark: UInt32, alphaLight: CGFloat = 1, alphaDark: CGFloat = 1) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            let alpha = traits.userInterfaceStyle == .dark ? alphaDark : alphaLight
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: alpha
            )
        }
    }

    // MARK: - 表面层级（UIColor & Color）
    static let canvasUI = dynamic(light: 0xF6F6F8, dark: 0x0B0C0F)
    static let canvasGroupedUI = dynamic(light: 0xF2F3F6, dark: 0x0B0C0F)
    static let sidebarCanvasUI = dynamic(light: 0xF3F4F7, dark: 0x0E1015)
    static let surfaceUI = dynamic(light: 0xFFFFFF, dark: 0x13151B)
    static let surfaceElevatedUI = dynamic(light: 0xFFFFFF, dark: 0x171920)
    static let surfacePillUI = dynamic(light: 0xECEDF2, dark: 0x1E212A)
    static let surfaceCodeHeaderUI = dynamic(light: 0xF0F2F6, dark: 0x171920)
    static let surfaceCodeBodyUI = dynamic(light: 0xF8F9FB, dark: 0x0F1117)
    static let inlineCodeBgUI = dynamic(light: 0xECEEF4, dark: 0x1B1E27)

    static let hairlineUI = dynamic(light: 0xE2E5EE, dark: 0x232732)
    static let hairlineStrongUI = dynamic(light: 0xCFD4E1, dark: 0x333847)

    static let textPrimaryUI = dynamic(light: 0x14161C, dark: 0xECEEF2)
    static let textSecondaryUI = dynamic(light: 0x5E6575, dark: 0x9096A6)
    static let textTertiaryUI = dynamic(light: 0x8B92A3, dark: 0x5E6474)

    static let emberCoralUI = dynamic(light: 0xE05626, dark: 0xF26B3A)
    static let emberWashUI = dynamic(light: 0xFFF0E9, dark: 0x2E1912)
    static let emberEdgeUI = dynamic(light: 0xF5C7B3, dark: 0x4B281B)

    static let mintUI = dynamic(light: 0x199E6A, dark: 0x34C98E)
    static let amberUI = dynamic(light: 0xD67E14, dark: 0xE8A23B)
    static let crimsonUI = dynamic(light: 0xD93B3B, dark: 0xE85454)

    static var canvas: Color { Color(uiColor: canvasUI) }
    static var canvasGrouped: Color { Color(uiColor: canvasGroupedUI) }
    static var sidebarCanvas: Color { Color(uiColor: sidebarCanvasUI) }
    static var surface: Color { Color(uiColor: surfaceUI) }
    static var surfaceElevated: Color { Color(uiColor: surfaceElevatedUI) }
    static var surfacePill: Color { Color(uiColor: surfacePillUI) }
    static var surfaceCodeHeader: Color { Color(uiColor: surfaceCodeHeaderUI) }
    static var surfaceCodeBody: Color { Color(uiColor: surfaceCodeBodyUI) }
    static var inlineCodeBg: Color { Color(uiColor: inlineCodeBgUI) }

    static var hairline: Color { Color(uiColor: hairlineUI) }
    static var hairlineStrong: Color { Color(uiColor: hairlineStrongUI) }

    static var textPrimary: Color { Color(uiColor: textPrimaryUI) }
    static var textSecondary: Color { Color(uiColor: textSecondaryUI) }
    static var textTertiary: Color { Color(uiColor: textTertiaryUI) }

    static var emberCoral: Color { Color(uiColor: emberCoralUI) }
    static var emberWash: Color { Color(uiColor: emberWashUI) }
    static var emberEdge: Color { Color(uiColor: emberEdgeUI) }

    static var mint: Color { Color(uiColor: mintUI) }
    static var amber: Color { Color(uiColor: amberUI) }
    static var crimson: Color { Color(uiColor: crimsonUI) }
}

/// 兼容 iOS 16.2+ 的非对称圆角气泡形状（右下角轻收敛 6pt，对齐 Stitch 对话气泡规范）
struct AsymmetricRoundedRectangle: Shape {
    var topLeading: CGFloat
    var topTrailing: CGFloat
    var bottomLeading: CGFloat
    var bottomTrailing: CGFloat

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let tl = min(topLeading, min(w, h) * 0.5)
        let tr = min(topTrailing, min(w, h) * 0.5)
        let bl = min(bottomLeading, min(w, h) * 0.5)
        let br = min(bottomTrailing, min(w, h) * 0.5)

        var p = Path()
        p.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        p.addArc(
            center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(-90),
            endAngle: .degrees(0),
            clockwise: false
        )
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        p.addArc(
            center: CGPoint(x: rect.maxX - br, y: rect.maxY - br),
            radius: br,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        p.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        p.addArc(
            center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl),
            radius: bl,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        p.addArc(
            center: CGPoint(x: rect.minX + tl, y: rect.minY + tl),
            radius: tl,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )
        p.closeSubpath()
        return p
    }
}

/// 统一透明底品牌标识（支持无框通透 `.plain` 与充裕留白 `.badge` 两种形态，彻底消除白底灰框割裂感）
struct AgyBrandMark: View {
    enum Style {
        case plain
        case badge
    }

    var size: CGFloat
    var style: Style = .plain

    var body: some View {
        switch style {
        case .plain:
            Image("AppLogo")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
        case .badge:
            let radius = max(8, (size * 0.27).rounded())
            let inset = max(5, (size * 0.20).rounded())
            ZStack {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(AgyTheme.surface)
                Image("AppLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(inset)
            }
            .frame(width: size, height: size)
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(AgyTheme.hairline, lineWidth: 0.75)
            )
        }
    }
}

/// 极简用户账号首字母头像（与顶部品牌 Logo 清晰区分，不再把 AppLogo 硬裁进圆圈）
struct AgyAccountAvatar: View {
    let label: String
    let accent: Color
    var size: CGFloat = 36
    var showOnlineDot: Bool = false
    var dotBorderColor: Color = AgyTheme.canvas

    private var initial: String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return nil }
        return String(first).uppercased()
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                Circle()
                    .fill(accent.opacity(0.14))
                if let initial {
                    Text(initial)
                        .font(.system(size: (size * 0.44).rounded(), weight: .bold, design: .rounded))
                        .foregroundStyle(accent)
                } else {
                    Image(systemName: "person.fill")
                        .font(.system(size: (size * 0.42).rounded(), weight: .semibold))
                        .foregroundStyle(accent)
                }
            }
            .frame(width: size, height: size)
            .overlay(
                Circle().stroke(accent.opacity(0.28), lineWidth: 0.75)
            )

            if showOnlineDot {
                Circle()
                    .fill(AgyTheme.mint)
                    .frame(width: 8.5, height: 8.5)
                    .overlay(Circle().stroke(dotBorderColor, lineWidth: 1.8))
                    .offset(x: 0.5, y: 0.5)
            }
        }
    }
}
