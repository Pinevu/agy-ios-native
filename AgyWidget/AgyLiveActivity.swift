import WidgetKit
import SwiftUI
import UIKit
import ActivityKit

@main
struct AgyWidgetBundle: WidgetBundle {
    var body: some Widget {
        AgyLiveActivity()
        AgyRecentSessionsWidget()
        AgyQuickActionsWidget()
        AgyQuotaWidget()
    }
}

// MARK: - Obsidian Studio Widget 语义视觉令牌（对齐 Stitch Design System）

private enum AgyWidgetTheme {
    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: 1
            )
        })
    }

    static let canvas = dynamic(light: 0xF6F6F8, dark: 0x0B0C0F)
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x13151B)
    static let hairline = dynamic(light: 0xE2E5EE, dark: 0x232732)
    static let textPrimary = dynamic(light: 0x14161C, dark: 0xECEEF2)
    static let textSecondary = dynamic(light: 0x5E6575, dark: 0x9096A6)
    static let ember = dynamic(light: 0xE05626, dark: 0xF26B3A)
    static let mint = dynamic(light: 0x199E6A, dark: 0x34C98E)
    static let amber = dynamic(light: 0xD67E14, dark: 0xE8A23B)
    static let crimson = dynamic(light: 0xD93B3B, dark: 0xE85454)

    static let fallbackOpenURL = URL(string: "antigravity://open")!

    static func sessionURL(for id: String) -> URL {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("draft-"),
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "antigravity://session/\(encoded)") else {
            return fallbackOpenURL
        }
        return url
    }

    static func routeURL(_ route: String) -> URL {
        URL(string: "antigravity://\(route)") ?? fallbackOpenURL
    }
}

// MARK: - iOS 16.2 / 17+ Widget 容器背景兼容

private extension View {
    @ViewBuilder
    func agyWidgetBackground<BG: View>(_ background: BG) -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(for: .widget) { background }
        } else {
            self.padding(14).background(background)
        }
    }
}

// MARK: - 1. 灵动岛与锁屏实时活动（零轮询原生计时 + Obsidian Studio 视觉）

struct AgyLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AgyActivityAttributes.self) { context in
            let s = context.state
            let stale = context.isStale
            let active = s.running && !stale
            let isErrorStep = !s.running && (s.step.contains("中断") || s.step.contains("失败") || s.step.contains("错误"))
            let dotColor: Color = active ? AgyWidgetTheme.ember : (stale ? AgyWidgetTheme.textSecondary : (isErrorStep ? AgyWidgetTheme.crimson : AgyWidgetTheme.mint))

            HStack(spacing: 12) {
                statusLogo(s, isStale: stale, isError: isErrorStep, badgeBacking: AgyWidgetTheme.canvas)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(displayTitle(s))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AgyWidgetTheme.textPrimary)
                            .lineLimit(1)
                        if s.subagentCount > 0 && !s.privacyMode && active {
                            Text("+\(s.subagentCount)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(AgyWidgetTheme.ember, in: Capsule())
                        }
                    }
                    HStack(spacing: 5) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 6, height: 6)
                        Text(displayStep(s, isStale: stale))
                            .font(.system(size: 12))
                            .foregroundStyle(AgyWidgetTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                timerLabel(s, isStale: stale, compact: false, color: AgyWidgetTheme.textSecondary, size: 12.5)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .widgetURL(AgyWidgetTheme.sessionURL(for: context.attributes.sessionKey))
            .activityBackgroundTint(AgyWidgetTheme.canvas.opacity(0.95))
            .activitySystemActionForegroundColor(AgyWidgetTheme.textPrimary)

        } dynamicIsland: { context in
            let s = context.state
            let stale = context.isStale
            let active = s.running && !stale
            let isErrorStep = !s.running && (s.step.contains("中断") || s.step.contains("失败") || s.step.contains("错误"))
            let accentTint: Color = active ? AgyWidgetTheme.ember : (stale ? .gray : (isErrorStep ? AgyWidgetTheme.crimson : AgyWidgetTheme.mint))

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    statusLogo(s, isStale: stale, isError: isErrorStep, badgeBacking: .black)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    timerLabel(s, isStale: stale, compact: false, color: .secondary, size: 13)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(displayTitle(s))
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(accentTint)
                            .frame(width: 6, height: 6)
                        Text(displayStep(s, isStale: stale))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if s.subagentCount > 0 && !s.privacyMode && active {
                            Text("并发 \(s.subagentCount + 1)")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(AgyWidgetTheme.ember)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 2)
                }
            } compactLeading: {
                statusLogo(s, isStale: stale, isError: isErrorStep, badgeBacking: .black)
            } compactTrailing: {
                timerLabel(s, isStale: stale, compact: true, color: accentTint, size: 11.5)
                    .frame(maxWidth: 52, alignment: .trailing)
            } minimal: {
                statusLogo(s, isStale: stale, isError: isErrorStep, badgeBacking: .black)
            }
            .widgetURL(AgyWidgetTheme.sessionURL(for: context.attributes.sessionKey))
            .keylineTint(accentTint)
        }
    }

    private func displayTitle(_ s: AgyActivityAttributes.ContentState) -> String {
        if s.privacyMode { return "Antigravity" }
        return s.title.isEmpty ? "Antigravity" : s.title
    }

    private func displayStep(_ s: AgyActivityAttributes.ContentState, isStale: Bool) -> String {
        if isStale && s.running { return "后台连接已断开，点按查看结果" }
        if s.privacyMode { return s.running ? "任务执行中…" : (s.step.contains("中断") ? "任务已中断" : "任务已完成") }
        return s.step.isEmpty ? (s.running ? "正在思考…" : "已完成") : s.step
    }

    @ViewBuilder
    private func timerLabel(_ s: AgyActivityAttributes.ContentState, isStale: Bool, compact: Bool, color: Color, size: CGFloat) -> some View {
        if s.running && !isStale {
            Text(s.startedAt, style: .timer)
                .font(.system(size: size, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        } else if s.running && isStale {
            Text(compact ? "查看" : "点按查看")
                .font(.system(size: max(11, size - 1), weight: .medium))
                .foregroundStyle(color)
        } else {
            let sec = max(0, s.finalElapsed ?? Int(Date().timeIntervalSince(s.startedAt)))
            Text(formatSeconds(sec))
                .font(.system(size: size, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
        }
    }

    @ViewBuilder
    private func statusLogo(_ s: AgyActivityAttributes.ContentState, isStale: Bool, isError: Bool, badgeBacking: Color) -> some View {
        Image("AppLogo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: 22, height: 22)
            .overlay(alignment: .bottomTrailing) {
                if !s.running {
                    Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(isError ? AgyWidgetTheme.crimson : AgyWidgetTheme.mint)
                        .background(Circle().fill(badgeBacking).padding(0.5))
                } else if isStale {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(AgyWidgetTheme.textSecondary)
                        .background(Circle().fill(badgeBacking).padding(0.5))
                }
            }
    }

    private func formatSeconds(_ sec: Int) -> String {
        let h = sec / 3600
        let m = (sec % 3600) / 60
        let s = sec % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return m > 0 ? String(format: "%d:%02d", m, s) : "\(s)s"
    }
}

// MARK: - 共享 TimelineProvider

struct AgySnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: AgySharedSnapshot
}

struct AgySnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> AgySnapshotEntry {
        AgySnapshotEntry(date: Date(), snapshot: .empty)
    }

    func getSnapshot(in context: Context, completion: @escaping (AgySnapshotEntry) -> Void) {
        completion(AgySnapshotEntry(date: Date(), snapshot: AgySharedStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<AgySnapshotEntry>) -> Void) {
        let entry = AgySnapshotEntry(date: Date(), snapshot: AgySharedStore.load())
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

// MARK: - 2. 最近会话小组件

struct AgyRecentSessionsWidget: Widget {
    let kind = "AgyRecentSessionsWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AgySnapshotProvider()) { entry in
            AgyRecentSessionsWidgetView(snapshot: entry.snapshot)
                .agyWidgetBackground(AgyWidgetTheme.canvas)
        }
        .configurationDisplayName("最近对话")
        .description("快速查看运行状态并直达最近对话")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct AgyRecentSessionsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: AgySharedSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image("AppLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                Text(snapshot.instanceName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AgyWidgetTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if snapshot.runningCount > 0 {
                    Text("运行 \(snapshot.runningCount)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AgyWidgetTheme.ember, in: Capsule())
                }
            }

            if snapshot.recentSessions.isEmpty {
                Spacer(minLength: 0)
                Text("打开 Antigravity 同步最近对话")
                    .font(.system(size: 12))
                    .foregroundStyle(AgyWidgetTheme.textSecondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            } else {
                let limit = family == .systemSmall ? 2 : 3
                ForEach(snapshot.recentSessions.prefix(limit)) { item in
                    Link(destination: AgyWidgetTheme.sessionURL(for: item.id)) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(item.running ? AgyWidgetTheme.ember : (item.unread ? AgyWidgetTheme.ember.opacity(0.65) : AgyWidgetTheme.textSecondary.opacity(0.35)))
                                .frame(width: 6, height: 6)
                            Text(item.title)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(AgyWidgetTheme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 3)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .widgetURL(AgyWidgetTheme.fallbackOpenURL)
    }
}

// MARK: - 3. 快捷启动小组件

struct AgyQuickActionsWidget: Widget {
    let kind = "AgyQuickActionsWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AgySnapshotProvider()) { entry in
            AgyQuickActionsWidgetView(snapshot: entry.snapshot)
                .agyWidgetBackground(AgyWidgetTheme.canvas)
        }
        .configurationDisplayName("快捷入口")
        .description("一键新对话、语音提问、定时任务与技能商店")
        .supportedFamilies([.systemMedium])
    }
}

private struct AgyQuickActionsWidgetView: View {
    let snapshot: AgySharedSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image("AppLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 18, height: 18)
                Text("Antigravity")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(AgyWidgetTheme.textPrimary)
                Spacer()
                if snapshot.runningCount > 0 {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(AgyWidgetTheme.ember)
                            .frame(width: 5.5, height: 5.5)
                        Text("\(snapshot.runningCount) 运行中")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AgyWidgetTheme.ember)
                    }
                } else {
                    Text(snapshot.instanceName)
                        .font(.system(size: 11))
                        .foregroundStyle(AgyWidgetTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 8) {
                actionTile("新对话", icon: "square.and.pencil", route: "new", highlighted: true)
                actionTile("语音", icon: "mic", route: "voice")
                actionTile("定时", icon: "clock", route: "jobs")
                actionTile("技能", icon: "square.grid.2x2", route: "skills")
            }
        }
    }

    private func actionTile(_ title: String, icon: String, route: String, highlighted: Bool = false) -> some View {
        Link(destination: AgyWidgetTheme.routeURL(route)) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(highlighted ? AgyWidgetTheme.ember : AgyWidgetTheme.textPrimary)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(AgyWidgetTheme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AgyWidgetTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(highlighted ? AgyWidgetTheme.ember.opacity(0.32) : AgyWidgetTheme.hairline, lineWidth: 0.75)
            )
        }
    }
}

// MARK: - 4. 配额概览小组件（含锁屏圆形/矩形）

struct AgyQuotaWidget: Widget {
    let kind = "AgyQuotaWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: AgySnapshotProvider()) { entry in
            AgyQuotaWidgetView(snapshot: entry.snapshot)
                .agyWidgetBackground(AgyWidgetTheme.canvas)
        }
        .configurationDisplayName("用量与运行态")
        .description("在桌面或锁屏一眼查看剩余用量")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular])
    }
}

private struct AgyQuotaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: AgySharedSnapshot

    private var pct: Double {
        max(0, min(1, snapshot.quotaPrimary?.remaining ?? 1.0))
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            Gauge(value: pct) {
                Text("AGY")
            } currentValueLabel: {
                Text("\(Int(pct * 100))")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
            }
            .gaugeStyle(.accessoryCircular)

        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Text("Antigravity")
                    .font(.system(size: 12, weight: .semibold))
                if let q = snapshot.quotaPrimary {
                    Text("\(q.label) · 剩余 \(Int(pct * 100))%")
                        .font(.system(size: 11))
                        .lineLimit(1)
                } else {
                    Text(snapshot.runningCount > 0 ? "\(snapshot.runningCount) 个任务运行中" : "已就绪")
                        .font(.system(size: 11))
                }
            }

        default:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image("AppLogo")
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                    Spacer()
                    Text(snapshot.quotaPlan ?? "Antigravity")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(AgyWidgetTheme.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if let q = snapshot.quotaPrimary {
                    Text("\(Int(pct * 100))%")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(pct < 0.2 ? AgyWidgetTheme.crimson : (pct < 0.5 ? AgyWidgetTheme.amber : AgyWidgetTheme.mint))
                    Text(q.label)
                        .font(.system(size: 11.5))
                        .foregroundStyle(AgyWidgetTheme.textSecondary)
                        .lineLimit(1)
                } else {
                    Text(snapshot.runningCount > 0 ? "\(snapshot.runningCount) 运行中" : "就绪")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(AgyWidgetTheme.textPrimary)
                    Text(snapshot.instanceName)
                        .font(.system(size: 11.5))
                        .foregroundStyle(AgyWidgetTheme.textSecondary)
                        .lineLimit(1)
                }
            }
            .widgetURL(AgyWidgetTheme.routeURL("quota"))
        }
    }
}
