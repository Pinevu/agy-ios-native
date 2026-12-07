import Foundation
import AppIntents

/// iOS 16.2+ 安全的 Siri 与快捷指令集成（严格遵循无参短语规范，避开 iOS 16 AppEntity 初始化崩溃）

struct AskAgyIntent: AppIntent {
    static var title: LocalizedStringResource = "向 Antigravity 提问"
    static var description = IntentDescription("打开 Antigravity 并自动发送一条提示词")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "提问内容")
    var prompt: String

    @MainActor
    func perform() async throws -> some IntentResult {
        DeepLinkRouter.shared.enqueue(.newChat(prompt: prompt, autoSend: true))
        return .result()
    }
}

struct OpenAgyNewChatIntent: AppIntent {
    static var title: LocalizedStringResource = "发起新对话"
    static var description = IntentDescription("直接打开 Antigravity 新对话界面")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        DeepLinkRouter.shared.enqueue(.newChat(prompt: nil, autoSend: false))
        return .result()
    }
}

struct OpenAgyVoiceIntent: AppIntent {
    static var title: LocalizedStringResource = "语音提问 Antigravity"
    static var description = IntentDescription("打开 Antigravity 并立即开始语音输入")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        DeepLinkRouter.shared.enqueue(.voice)
        return .result()
    }
}

struct OpenAgyJobsIntent: AppIntent {
    static var title: LocalizedStringResource = "打开定时任务中心"
    static var description = IntentDescription("查看并管理 Antigravity 定时 Cron 任务")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        DeepLinkRouter.shared.enqueue(.jobs)
        return .result()
    }
}

struct GetAgyRunningStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "查询运行中任务"
    static var description = IntentDescription("不打开 App，直接通过 Siri 播报当前运行中的任务状态")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let snap = AgySharedStore.load()
        if snap.runningCount > 0 {
            let title = snap.activeTaskTitle ?? "后台任务"
            let tool = snap.activeTaskTool.map { "，正在执行 \($0)" } ?? ""
            let msg = "当前有 \(snap.runningCount) 个任务运行中：\(title)\(tool)。"
            return .result(dialog: IntentDialog(stringLiteral: msg))
        }
        return .result(dialog: IntentDialog(stringLiteral: "Antigravity 当前没有正在运行的任务。"))
    }
}

/// 对标 OpenMinis QuickTaskIntent：后台无界面向 VPS 提问并把回答文本直接返回给苹果快捷指令编排
struct QuickAskAgyIntent: AppIntent {
    static var title: LocalizedStringResource = "静默向 Antigravity 提问并返回文本"
    static var description = IntentDescription("不打开 App，直接把问题发给当前 VPS 实例并把回复文本返回给后续快捷指令操作")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "提问内容")
    var prompt: String

    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(value: "", dialog: "提问内容不能为空。")
        }
        let api = APIClient.shared
        guard api.isLoggedIn else {
            let msg = "请先打开 Antigravity 并登录后端实例。"
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }

        let modelKey = "agy_model::" + api.baseURLString
        var model = UserDefaults.standard.string(forKey: modelKey)
            ?? UserDefaults.standard.string(forKey: "agy_model")
        if let remoteModels = try? await api.models(force: false), !remoteModels.isEmpty {
            if model == nil || !remoteModels.contains(where: { $0.id == model }) {
                model = remoteModels.first(where: { $0.id.lowercased().contains("gemini") })?.id
                    ?? remoteModels[0].id
            }
        }

        do {
            let run = try await api.run(prompt: trimmed, model: model, conversationId: nil, sessionId: nil)
            let deadline = Date().addingTimeInterval(26)
            var latestText = ""
            var latestError: String? = nil
            var ended = false
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if let events = try? await api.replay(run.id) {
                    var chunks: [String] = []
                    var errText: String? = nil
                    var isDone = false
                    for ev in events {
                        if ev.type == "text", let t = ev.text { chunks.append(t) }
                        if ev.type == "error", let e = ev.error ?? ev.text, !e.isEmpty { errText = e }
                        if ev.type == "end" {
                            if let e = ev.error, !e.isEmpty { errText = e }
                            isDone = true
                        }
                    }
                    latestText = chunks.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                    latestError = errText
                    if isDone {
                        ended = true
                        break
                    }
                }
            }
            let out: String
            if let err = latestError, !err.isEmpty {
                out = latestText.isEmpty ? "执行失败：\(err)" : "\(latestText)\n\n[异常中断：\(err)]"
            } else if !latestText.isEmpty {
                out = latestText
            } else if ended {
                out = "任务已完成，但未返回文本内容。"
            } else {
                out = "任务已在后台启动（ID: \(run.id)），请稍后在 App 查看完整结果。"
            }
            let spoken = out.count > 220 ? String(out.prefix(220)) + "…" : out
            return .result(value: out, dialog: IntentDialog(stringLiteral: spoken))
        } catch {
            let msg = "请求失败：\(error.localizedDescription)"
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }
    }
}

@available(iOS 17.0, *)
struct AgyShortcutsProvider: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .orange }

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenAgyNewChatIntent(),
            phrases: [
                "在 \(.applicationName) 发起新对话",
                "打开 \(.applicationName) 新对话"
            ],
            shortTitle: "新对话",
            systemImageName: "square.and.pencil"
        )
        AppShortcut(
            intent: OpenAgyVoiceIntent(),
            phrases: [
                "用 \(.applicationName) 语音提问",
                "对 \(.applicationName) 说话"
            ],
            shortTitle: "语音提问",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: GetAgyRunningStatusIntent(),
            phrases: [
                "查看 \(.applicationName) 任务状态",
                "\(.applicationName) 还在跑吗"
            ],
            shortTitle: "任务状态",
            systemImageName: "bolt.circle"
        )
        AppShortcut(
            intent: OpenAgyJobsIntent(),
            phrases: [
                "打开 \(.applicationName) 定时任务"
            ],
            shortTitle: "定时任务",
            systemImageName: "clock.badge.checkmark"
        )
    }
}
