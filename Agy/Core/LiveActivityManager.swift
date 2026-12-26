import Foundation

/// iOS 15 轻量版空实现：ActivityKit / 灵动岛仅在 iOS 16.1+ 可用，这里安全降级为无操作 stub。
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    func start(
        title: String,
        sessionKey: String,
        step: String = "正在思考…",
        startedAt: Date = Date(),
        subagentCount: Int = 0
    ) {}

    func update(
        title: String? = nil,
        step: String? = nil,
        running: Bool? = nil,
        subagentCount: Int? = nil
    ) {}

    func refreshPrivacyMode() {}

    func end(step: String = "已完成", immediate: Bool = false) {}

    func endAllImmediately() {}

    nonisolated static func terminateAllActivitiesSync() {}
}
