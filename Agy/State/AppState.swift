import UIKit
import Foundation
import SwiftUI
import Combine
import WidgetKit

struct RunningTask {
    let taskId: String
    var sessionId: String
    var conversationId: String?
    var stream: Task<Void, Never>?
    var title: String = ""
    var startedAt: Date = Date()
    var latestTool: String? = nil
    var subagentCount: Int = 0
    var accountEmail: String? = nil
}

struct DraftTransferUndo {
    let fromKey: String
    let toKey: String
    let prevFromDraft: String
    let prevToDraft: String
}

struct LiveVoiceTaskHook {
    let userBubbleId: UUID
    let onStep: (String) -> Void
    let continuation: CheckedContinuation<String, Never>
}

/// 核心全局状态（按职责拆分至 AppState+Sessions / AppState+Streaming / AppState+JobsAndSkills）
@MainActor
final class AppState: ObservableObject {
    // MARK: - 鉴权
    @Published var isLoggedIn = false
    @Published var isBooting = false
    @Published var loginError: String?
    @Published var isLoggingIn = false

    // MARK: - 会话 & 元数据
    @Published var sessions: [Session] = []
    @Published var currentSession: Session?
    @Published var items: [ChatItem] = []
    @Published var sessionMeta: SessionMeta = .empty
    @Published var searchResults: [SearchResultItem] = []
    @Published var isSearchingFullText = false

    // MARK: - 定时任务 & 技能 & Agent 扩展（环境变量 / MCP / 记忆 / 推理参数）
    @Published var jobs: [ScheduledJob] = []
    @Published var isLoadingJobs = false
    @Published var skills: [Skill] = []
    @Published var skillsCatalog: [SkillCatalogItem] = []

    @Published var envVars: [EnvVarItem] = []
    @Published var envPrivacyMode: Bool = false
    @Published var mcpServers: [MCPServerItem] = []
    @Published var mcpPresets: [MCPServerItem] = []

    @Published var agentMemoryEnabled: Bool = true
    @Published var agentInjectNotes: Bool = true
    @Published var agentSoul: AgentSoulConfig = .empty
    @Published var globalMemory: String = ""
    @Published var memoryFiles: [MemoryNoteFile] = []
    @Published var memoryCharCount: Int = 0
    @Published var memoryCharLimit: Int = 22000

    @Published var reasoningEffort: String = ""
    @Published var agentMode: String = "auto"

    // MARK: - 运行态
    @Published var running: [String: RunningTask] = [:]
    @Published var serverRunning: [String: ServerRunning] = [:]
    @Published var streamTick: Int = 0
    @Published var pendingPrompts: [String: String] = [:]
    @Published var conversationId: String?

    // 内部缓存（供扩展文件访问，不触发视图刷屏）
    var sessionItems: [String: [ChatItem]] = [:]
    var taskBuffers: [String: [ChatItem]] = [:]
    var pendingText: [String: String] = [:]
    var flushScheduled: Set<String> = []
    var runningPoller: Task<Void, Never>?
    var reconciledTaskIds: Set<String> = []
    var lastActiveTaskId: String?
    var reconnects: [String: Int] = [:]
    var received: [String: Int] = [:]
    var lastStreamActivity: [String: Date] = [:]
    var streamEpoch: [String: Int] = [:]
    var lastRemoteReconcile: [String: Date] = [:]
    var remoteRecoveryInFlight: Set<String> = []
    var reconcileInFlight: Set<String> = []
    /// 隔离式 60fps 流式缓冲：不加 @Published，杜绝吐字时触发全局 AppState 广播
    let liveStream = LiveStreamStore()
    @Published var draftSessionKey = "draft-\(UUID().uuidString)"
    /// 列表身份键：首轮新对话落库升格为正式会话时保持不变，避免任务刚完成就销毁重建整张 List
    @Published var listSessionKey = ""
    /// 显式发起新对话时递增，确保即使从空会话再点新对话也会清空输入框残留
    @Published var newSessionDraftResetSeq: Int = 0
    /// 仅由 bindDraftSessionIfAvailable 在草稿首轮落库升格为正式会话时标记，区分「升格」与「从新对话打开历史会话」
    var promotedSessionId: String? = nil
    var assistantIndex: Int?

    init() {
        listSessionKey = draftSessionKey
        // 清理旧版跨会话草稿污染的 v1 缓存，避免升级后残留幽灵草稿
        if UserDefaults.standard.object(forKey: "agy_session_drafts_v1") != nil {
            UserDefaults.standard.removeObject(forKey: "agy_session_drafts_v1")
        }
    }
    var titleMemo: [String: (stamp: Double, text: String)] = [:]
    var liveVoiceHooks: [String: LiveVoiceTaskHook] = [:]
    /// 切换实例世代号：所有异步响应返回时必须比对世代号，杜绝旧实例的延迟回包污染新实例
    var instanceEpoch: Int = 0
    @Published var lastQuotaSnapshot: QuotaResponse?
    @Published var isLoadingModels = false
    @Published var accounts: [AgyAccountItem] = []
    @Published var activeAccountId: String? = nil
    @Published var isLoadingAccounts = false
    @Published var isSwitchingAccount = false
    var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    var uploadBgTaskId: UIBackgroundTaskIdentifier = .invalid

    // MARK: - 输入与跨会话草稿
    @Published var draft: String = ""
    @Published var attachments: [Attachment] = []
    @Published var isUploadingAttachments = false
    @Published var uploadingStatusText: String? = nil
    @Published var uploadingProgress: Double = 0
    @Published var uploadingDetailText: String? = nil
    var activeUploadTask: Task<[String]?, Never>? = nil
    @Published var sessionDrafts: [String: String] = {
        let raw = (UserDefaults.standard.dictionary(forKey: "agy_session_drafts_v2") as? [String: String]) ?? [:]
        return raw.filter { $0.key != "__new__" && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }() {
        didSet {
            // 仅持久化具名历史会话的草稿，不把临时新会话 "__new__" 写入冷启动缓存，避免下次打开残留旧字
            let persisted = sessionDrafts.filter { $0.key != "__new__" && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            UserDefaults.standard.set(persisted, forKey: "agy_session_drafts_v2")
        }
    }
    @Published var pendingUndoTransfer: DraftTransferUndo?

    // MARK: - 模型 & 外观 & 隐私设置
    @Published var model = UserDefaults.standard.string(forKey: "agy_model") ?? "gemini-3.8-flash-high"
    @Published var modelOptions: [ModelOption] = AppState.models
    /// 按实例隔离的「会话 ID -> 所选模型 ID」记忆表（持久化到 UserDefaults）
    var sessionModels: [String: String] = [:]
    var hasLoadedRemoteModels = false
    /// Toast 直接驱动独立顶层 UIWindow，避免每次弹窗触发全局 AppState 视图刷新
    var toast: String?
    private var toastSeq: Int = 0
    @Published var loadingSession: String?

    @Published var appearanceMode: String =
        UserDefaults.standard.string(forKey: "agy_appearance") ?? "system" {
        didSet { UserDefaults.standard.set(appearanceMode, forKey: "agy_appearance") }
    }

    @Published var liveActivityEnabled: Bool =
        (UserDefaults.standard.object(forKey: "agy_live_activity_enabled") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(liveActivityEnabled, forKey: "agy_live_activity_enabled")
            if !liveActivityEnabled {
                LiveActivityManager.shared.endAllImmediately()
            }
        }
    }

    @Published var liveActivityPrivacyMode: Bool = AgySharedStore.liveActivityPrivacyMode {
        didSet {
            AgySharedStore.liveActivityPrivacyMode = liveActivityPrivacyMode
            LiveActivityManager.shared.refreshPrivacyMode()
        }
    }

    // 本地偏好兜底（与服务端 /api/sessions/meta 双向同步）
    @Published var pinnedIds: [String] = UserDefaults.standard.stringArray(forKey: "agy_pinned") ?? [] {
        didSet { UserDefaults.standard.set(pinnedIds, forKey: "agy_pinned") }
    }
    @Published var customTitles: [String: String] =
        (UserDefaults.standard.dictionary(forKey: "agy_titles") as? [String: String]) ?? [:] {
        didSet { UserDefaults.standard.set(customTitles, forKey: "agy_titles") }
    }

    let api = APIClient.shared

    struct Attachment: Identifiable, Equatable {
        let id = UUID()
        let name: String
        let data: Data
        let isImage: Bool
        let fileURL: URL?
        let fileSize: Int
        /// 已成功上传至服务端的路径缓存（多文件部分失败重发时直接复用，绝不重复上传已传完的文件）
        var uploadedServerPath: String? = nil

        init(name: String, data: Data, isImage: Bool, fileURL: URL? = nil, fileSize: Int? = nil, uploadedServerPath: String? = nil) {
            self.name = name
            self.data = data
            self.isImage = isImage
            self.fileURL = fileURL
            self.fileSize = fileSize ?? data.count
            self.uploadedServerPath = uploadedServerPath
        }
    }

    func cancelAttachmentUpload() {
        activeUploadTask?.cancel()
        activeUploadTask = nil
    }

    func removeAttachment(_ att: Attachment) {
        attachments.removeAll { $0.id == att.id }
        if let url = att.fileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func clearAttachments() {
        let urls = attachments.compactMap { $0.fileURL }
        attachments = []
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    struct Instance: Identifiable, Codable, Hashable {
        var id: String
        var name: String
        var url: String
    }

    struct ModelOption: Identifiable, Hashable {
        let id: String
        let name: String
        let short: String
    }

    @Published var instances: [Instance] =
        (UserDefaults.standard.data(forKey: "agy_instances_v1").flatMap {
            try? JSONDecoder().decode([Instance].self, from: $0)
        }) ?? [Instance(id: "default", name: "chuncheon", url: "https://agy.nooh.cc")] {
        didSet {
            if let d = try? JSONEncoder().encode(instances) {
                UserDefaults.standard.set(d, forKey: "agy_instances_v1")
            }
        }
    }

    @Published var currentInstanceId: String =
        UserDefaults.standard.string(forKey: "agy_instance_id") ?? "default" {
        didSet { UserDefaults.standard.set(currentInstanceId, forKey: "agy_instance_id") }
    }

    var currentInstance: Instance {
        instances.first { $0.id == currentInstanceId } ?? instances[0]
    }

    static let models: [ModelOption] = [
        ModelOption(id: "gemini-3.8-flash-high", name: "Gemini 3.8 Flash · High", short: "Flash High"),
        ModelOption(id: "gemini-3.8-flash-medium", name: "Gemini 3.8 Flash · Medium", short: "Flash Med"),
        ModelOption(id: "gemini-3.8-flash-low", name: "Gemini 3.8 Flash · Low", short: "Flash Low"),
        ModelOption(id: "claude-sonnet-4-6", name: "Claude Sonnet 4.6", short: "Sonnet 4.6"),
        ModelOption(id: "claude-opus-4-6-thinking", name: "Claude Opus 4.6 Thinking", short: "Opus 4.6"),
        ModelOption(id: "gpt-oss-120b-medium", name: "GPT-OSS 120B", short: "GPT-OSS")
    ]

    /// 优先查服务端拉取的实时模型表，修复旧版只查静态兜底表导致新模型显示原始 id 的问题
    var currentModelName: String {
        modelOptions.first(where: { $0.id == model })?.name
            ?? Self.models.first(where: { $0.id == model })?.name
            ?? model
    }

    var colorScheme: ColorScheme? {
        switch appearanceMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var isDarkEffective: Bool {
        if let c = colorScheme { return c == .dark }
        return UITraitCollection.current.userInterfaceStyle == .dark
    }

    func toggleAppearance() {
        appearanceMode = isDarkEffective ? "light" : "dark"
    }

    var activeSessionKey: String {
        currentSession?.id ?? draftSessionKey
    }

    var lastSessionStorageKey: String {
        "agy_last_session::" + api.baseURLString
    }

    // MARK: - 启动 / 登录 / 实例

    func bootstrap() async {
        // 确保 APIClient 地址与当前选中实例严格对齐
        if api.baseURLString != currentInstance.url {
            api.setBase(currentInstance.url)
        }
        loadModelForCurrentInstance()
        isBooting = api.isLoggedIn
        defer { isBooting = false }

        guard api.isLoggedIn else {
            isLoggedIn = false
            LiveActivityManager.shared.endAllImmediately()
            return
        }

        let epoch = instanceEpoch
        let status = await api.checkSessionStatus(timeout: 8)
        guard epoch == instanceEpoch else { return }

        switch status {
        case .valid:
            isLoggedIn = true
            async let mdlTask: Void = refreshModels(force: false, forEpoch: epoch)
            async let sTask: Void = refreshSessions()
            async let mTask: Void = syncSessionMeta()
            async let rTask: Void = syncRunning()
            async let qTask: Void = prefetchQuotaForWidget(force: false, forEpoch: epoch)
            async let jTask: Void = refreshJobs()
            async let skTask: Void = refreshSkills()
            async let capTask: Void = refreshAgentCapabilities(forEpoch: epoch)
            async let accTask: Void = refreshAccounts(withQuota: false, force: false, forEpoch: epoch)
            _ = await (mdlTask, sTask, mTask, rTask, qTask, jTask, skTask, capTask, accTask)
            guard epoch == instanceEpoch else { return }

            // 若服务端有正在执行的任务，冷启动（划掉 App 重进）直接自动续接该会话并挂上实时 SSE
            if await resumeActiveRunningSessionIfNeeded() {
                syncWidgetSnapshot()
                return
            }

            currentSession = nil
            conversationId = nil
            items = []
            syncWidgetSnapshot()

        case .unauthorized:
            api.setToken(nil)
            isLoggedIn = false
            LiveActivityManager.shared.endAllImmediately()

        case .unreachable:
            // 网络短暂不可达时不误删有效 Keychain Token，保留登录态等待切回前台/轮询自动恢复
            isLoggedIn = true
            showToast("网络暂时不可用，恢复后自动同步")
        }
    }

    /// 划掉 App 重进或点灵动岛回跳时，自动找到服务端正在跑的会话并打开续接 SSE 流
    @discardableResult
    func resumeActiveRunningSessionIfNeeded() async -> Bool {
        guard !serverRunning.isEmpty else { return false }
        let lastSid = UserDefaults.standard.string(forKey: lastSessionStorageKey)
            ?? UserDefaults.standard.string(forKey: "agy_last_session")
        let sortedRunning = serverRunning.values.sorted { ($0.started ?? 0) > ($1.started ?? 0) }

        // 优先续接划掉 App 前正在看的那个运行中会话，其次取最新启动的运行中任务
        let preferred: ServerRunning? = {
            if let lastSid, !lastSid.isEmpty, lastSid != "draft",
               let hit = sortedRunning.first(where: {
                   $0.sessionId == lastSid || $0.conversationId == lastSid || $0.taskId == lastSid
               }) {
                return hit
            }
            return sortedRunning.first
        }()

        guard let target = preferred else { return false }
        if let matched = matchSession(for: target) {
            await open(matched)
            return true
        }
        // 新会话刚启动还未出现在初次 /api/tasks 时，补刷一次再匹配
        await refreshSessions()
        if let matched = matchSession(for: target) {
            await open(matched)
            return true
        }
        return false
    }

    func matchSession(for sr: ServerRunning) -> Session? {
        if let sid = sr.sessionId,
           let s = sessions.first(where: { $0.id == sid || $0.conversationId == sid }) {
            return s
        }
        if let cid = sr.conversationId,
           let s = sessions.first(where: { $0.id == cid || $0.conversationId == cid }) {
            return s
        }
        return sessions.first(where: { $0.latestTaskId == sr.taskId || $0.id == sr.taskId })
    }

    func login(_ password: String) async {
        isLoggingIn = true
        loginError = nil
        defer { isLoggingIn = false }
        let epoch = instanceEpoch
        do {
            _ = try await api.login(password: password)
            guard epoch == instanceEpoch else { return }
            isLoggedIn = true
            async let mdlTask: Void = refreshModels(force: true, forEpoch: epoch)
            async let mTask: Void = syncSessionMeta()
            async let sTask: Void = refreshSessions()
            async let rTask: Void = syncRunning()
            async let qTask: Void = prefetchQuotaForWidget(force: true, forEpoch: epoch)
            async let jTask: Void = refreshJobs()
            async let skTask: Void = refreshSkills()
            async let capTask: Void = refreshAgentCapabilities(forEpoch: epoch)
            async let accTask: Void = refreshAccounts(withQuota: false, force: false, forEpoch: epoch)
            _ = await (mdlTask, mTask, sTask, rTask, qTask, jTask, skTask, capTask, accTask)
            guard epoch == instanceEpoch else { return }
            syncWidgetSnapshot()
            startRunningPoller()
            if !(await resumeActiveRunningSessionIfNeeded()), let first = sessions.first {
                await open(first)
            }
        } catch {
            loginError = error.localizedDescription
        }
    }

    /// 彻底清空与当前实例绑定的全部运行态、流连接、会话、模型与用量缓存
    private func resetInstanceScopedState() {
        for rt in running.values {
            rt.stream?.cancel()
        }
        runningPoller?.cancel()
        runningPoller = nil

        running = [:]
        serverRunning = [:]
        taskBuffers = [:]
        pendingText = [:]
        flushScheduled = []
        reconnects = [:]
        received = [:]
        lastStreamActivity = [:]
        streamEpoch = [:]
        lastRemoteReconcile = [:]
        remoteRecoveryInFlight = []
        reconcileInFlight = []
        reconciledTaskIds = []
        lastActiveTaskId = nil
        liveStream.reset()
        promotedSessionId = nil
        draftSessionKey = "draft-\(UUID().uuidString)"
        listSessionKey = draftSessionKey

        sessions = []
        currentSession = nil
        conversationId = nil
        items = []
        assistantIndex = nil
        loadingSession = nil
        sessionItems = [:]
        sessionMeta = .empty
        pinnedIds = []
        customTitles = [:]
        titleMemo = [:]
        searchResults = []
        isSearchingFullText = false
        pendingPrompts = [:]
        pendingUndoTransfer = nil
        clearAttachments()
        activeUploadTask?.cancel()
        activeUploadTask = nil
        isUploadingAttachments = false
        uploadingStatusText = nil
        uploadingProgress = 0
        uploadingDetailText = nil

        jobs = []
        skills = []
        skillsCatalog = []
        envVars = []
        envPrivacyMode = false
        mcpServers = []
        mcpPresets = []
        agentMemoryEnabled = true
        agentInjectNotes = true
        agentSoul = .empty
        globalMemory = ""
        memoryFiles = []
        memoryCharCount = 0
        lastQuotaSnapshot = nil
        accounts = []
        activeAccountId = nil
        isLoadingAccounts = false
        isSwitchingAccount = false
        modelOptions = AppState.models
        hasLoadedRemoteModels = false
        sessionModels = [:]

        endBackgroundGraceTask()
        LiveActivityManager.shared.endAllImmediately()
        RealtimeVoiceManager.shared.stopSession(force: true)
        if !liveVoiceHooks.isEmpty {
            let pending = liveVoiceHooks
            liveVoiceHooks.removeAll()
            for (_, hook) in pending {
                hook.continuation.resume(returning: "会话已切换或退出")
            }
        }
    }

    func logout() {
        instanceEpoch &+= 1
        api.setToken(nil)
        isLoggedIn = false
        resetInstanceScopedState()
        syncWidgetSnapshot()
    }

    /// 切到后台时，若仍有任务在跑，向系统申请短暂后台保活窗口（~25s），让短/中任务完成时可自动收起灵动岛
    func appEnteredBackground() {
        syncWidgetSnapshot()
        guard isLoggedIn, runningCount > 0 else {
            endBackgroundGraceTask()
            return
        }
        guard bgTaskId == .invalid else { return }
        bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "agy-live-sync") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundGraceTask()
            }
        }
    }

    func endBackgroundGraceTask() {
        guard bgTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskId)
        bgTaskId = .invalid
    }

    func switchInstance(_ inst: Instance) async {
        // 点击当前已在线实例时，直接强制刷新模型、用量与会话，不做闪烁重置
        if inst.id == currentInstanceId && api.baseURLString == inst.url && isLoggedIn {
            let epoch = instanceEpoch
            async let mdlTask: Void = refreshModels(force: true, forEpoch: epoch)
            async let qTask: Void = prefetchQuotaForWidget(force: true, forEpoch: epoch)
            async let sTask: Void = refreshSessions()
            async let rTask: Void = syncRunning()
            async let capTask: Void = refreshAgentCapabilities(forEpoch: epoch)
            async let accTask: Void = refreshAccounts(withQuota: false, force: false, forEpoch: epoch)
            _ = await (mdlTask, qTask, sTask, rTask, capTask, accTask)
            syncWidgetSnapshot()
            showToast("已刷新 \(inst.name)")
            return
        }

        let prevToken = api.token
        instanceEpoch &+= 1
        let epoch = instanceEpoch

        resetInstanceScopedState()
        currentInstanceId = inst.id
        api.setBase(inst.url)
        loadModelForCurrentInstance()

        // 若目标实例暂无独立 Token，先尝试复用前实例 Token（兼容共用同一 JWT 密钥的多机无缝切换）
        var status: SessionCheckResult
        if api.isLoggedIn {
            status = await api.checkSessionStatus(timeout: 8)
        } else if let prevToken, !prevToken.isEmpty {
            let probe = await api.checkSessionStatus(timeout: 8, overrideToken: prevToken)
            if probe == .valid {
                api.setToken(prevToken)
            }
            status = probe
        } else {
            status = .unauthorized
        }

        guard epoch == instanceEpoch else { return }

        switch status {
        case .valid:
            isLoggedIn = true
            async let mdlTask: Void = refreshModels(force: true, forEpoch: epoch)
            async let mTask: Void = syncSessionMeta()
            async let sTask: Void = refreshSessions()
            async let rTask: Void = syncRunning()
            async let qTask: Void = prefetchQuotaForWidget(force: true, forEpoch: epoch)
            async let jTask: Void = refreshJobs()
            async let skTask: Void = refreshSkills()
            async let capTask: Void = refreshAgentCapabilities(forEpoch: epoch)
            async let accTask: Void = refreshAccounts(withQuota: false, force: false, forEpoch: epoch)
            _ = await (mdlTask, mTask, sTask, rTask, qTask, jTask, skTask, capTask, accTask)
            guard epoch == instanceEpoch else { return }
            syncWidgetSnapshot()
            startRunningPoller()
            if !(await resumeActiveRunningSessionIfNeeded()), let first = sessions.first {
                await open(first)
            }
            showToast("已切换至 \(inst.name)")

        case .unauthorized:
            api.setToken(nil)
            isLoggedIn = false
            syncWidgetSnapshot()

        case .unreachable:
            isLoggedIn = api.isLoggedIn
            syncWidgetSnapshot()
            showToast("无法连接到 \(inst.name)，请检查网络")
        }
    }

    func addInstance(name: String, url: String) async {
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard !clean.isEmpty, let u = URL(string: clean), u.host != nil else {
            showToast("地址格式不对"); return
        }
        if instances.contains(where: { $0.url == clean }) {
            showToast("这个实例已经加过了"); return
        }
        var infoName = name
        if let n = await Self.probe(clean), !n.isEmpty, name.isEmpty {
            infoName = n
        }
        let inst = Instance(id: UUID().uuidString, name: infoName.isEmpty ? clean : infoName, url: clean)
        instances.append(inst)
        showToast("已添加 \(inst.name)")
    }

    func removeInstance(_ inst: Instance) {
        guard instances.count > 1 else { showToast("至少保留一个实例"); return }
        let wasCurrent = (currentInstanceId == inst.id)
        instances.removeAll { $0.id == inst.id }
        if wasCurrent, let next = instances.first {
            Task { await switchInstance(next) }
        }
    }

    static func probe(_ base: String) async -> String? {
        guard let url = URL(string: base + "/api/info") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return obj["name"] as? String
    }

    // MARK: - 模型管理（支持按会话独立持久化记忆所选模型）

    private func modelKey(for url: String) -> String { "agy_model::" + url }
    private func sessionModelsKey(for url: String) -> String { "agy_session_models::" + url }
    private func effortKey(for url: String) -> String { "agy_effort::" + url }
    private func modeKey(for url: String) -> String { "agy_mode::" + url }

    func defaultModelForCurrentInstance() -> String {
        UserDefaults.standard.string(forKey: modelKey(for: api.baseURLString)) ?? "gemini-3.8-flash-high"
    }

    private func persistSessionModels() {
        UserDefaults.standard.set(sessionModels, forKey: sessionModelsKey(for: api.baseURLString))
    }

    func rememberModel(_ modelId: String, forSessionId sid: String?, conversationId cid: String? = nil) {
        let clean = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        var changed = false
        if let sid, !sid.isEmpty, !sid.hasPrefix("draft-"), sessionModels[sid] != clean {
            sessionModels[sid] = clean
            changed = true
        }
        if let cid, !cid.isEmpty, sessionModels[cid] != clean {
            sessionModels[cid] = clean
            changed = true
        }
        if changed {
            persistSessionModels()
        }
    }

    func forgetSavedModels(for sessionIds: [String]) {
        guard !sessionIds.isEmpty else { return }
        var changed = false
        for sid in sessionIds {
            if sessionModels.removeValue(forKey: sid) != nil { changed = true }
        }
        if changed { persistSessionModels() }
    }

    func restoreModel(for session: Session) {
        let localSaved = sessionModels[session.id]
            ?? session.conversationId.flatMap { sessionModels[$0] }
        let target: String
        if let localSaved, !localSaved.isEmpty {
            target = localSaved
        } else if let srvModel = session.model?.trimmingCharacters(in: .whitespacesAndNewlines), !srvModel.isEmpty {
            target = srvModel
            rememberModel(srvModel, forSessionId: session.id, conversationId: session.conversationId)
        } else {
            target = defaultModelForCurrentInstance()
        }
        if model != target {
            model = target
        }
        resolveAvailableModelIfNeeded(silent: true)
    }

    /// 若当前所选模型（含旧历史会话记住的已下线模型）不在服务端可用列表中，自动匹配同家族可用模型避免报 invalid model
    @discardableResult
    func resolveAvailableModelIfNeeded(silent: Bool = false) -> String? {
        guard hasLoadedRemoteModels, !modelOptions.isEmpty else { return nil }
        guard !modelOptions.contains(where: { $0.id == model }) else { return nil }
        let low = model.lowercased()
        let fallback: ModelOption
        if low.contains("claude") {
            let wantOpus = low.contains("opus")
            fallback = modelOptions.first(where: { wantOpus ? $0.id.lowercased().contains("claude-opus") : $0.id.lowercased().contains("claude-sonnet") })
                ?? modelOptions.first(where: { $0.id.lowercased().contains("claude") })
                ?? modelOptions[0]
        } else if low.contains("gpt") {
            fallback = modelOptions.first(where: { $0.id.lowercased().contains("gpt") }) ?? modelOptions[0]
        } else {
            fallback = modelOptions.first(where: { $0.id.lowercased().contains("gemini") }) ?? modelOptions[0]
        }
        setModel(fallback.id)
        if !silent {
            showToast("原模型已下线，已自动匹配 \(fallback.short)")
        }
        return fallback.short
    }

    func restoreDefaultModelForNewSession() {
        let fallback = defaultModelForCurrentInstance()
        if model != fallback {
            model = fallback
        }
    }

    func setModel(_ id: String) {
        model = id
        if let cur = currentSession {
            rememberModel(id, forSessionId: cur.id, conversationId: cur.conversationId ?? conversationId)
        } else {
            UserDefaults.standard.set(id, forKey: modelKey(for: api.baseURLString))
            if let cid = conversationId, !cid.isEmpty {
                rememberModel(id, forSessionId: cid, conversationId: cid)
            }
        }
    }

    func setReasoningEffort(_ val: String) {
        reasoningEffort = val
        UserDefaults.standard.set(val, forKey: effortKey(for: api.baseURLString))
    }

    func setAgentMode(_ val: String) {
        agentMode = val
        UserDefaults.standard.set(val, forKey: modeKey(for: api.baseURLString))
    }

    func loadModelForCurrentInstance() {
        sessionModels = (UserDefaults.standard.dictionary(forKey: sessionModelsKey(for: api.baseURLString)) as? [String: String]) ?? [:]
        model = defaultModelForCurrentInstance()
        reasoningEffort = UserDefaults.standard.string(forKey: effortKey(for: api.baseURLString)) ?? ""
        agentMode = UserDefaults.standard.string(forKey: modeKey(for: api.baseURLString)) ?? "auto"
    }

    func refreshModels(force: Bool = false, forEpoch: Int? = nil) async {
        let epoch = forEpoch ?? instanceEpoch
        isLoadingModels = true
        defer {
            if epoch == instanceEpoch { isLoadingModels = false }
        }
        guard let list = try? await api.models(force: force), !list.isEmpty else { return }
        guard epoch == instanceEpoch else { return }
        let opts = list.map { m in
            ModelOption(id: m.id, name: Self.prettyName(m.name), short: Self.shortName(m.name))
        }
        modelOptions = opts
        hasLoadedRemoteModels = true
        // 若当前模型不在服务端可用列表内（含新实例默认模型或已下线历史模型），自动回退到同家族可用模型
        resolveAvailableModelIfNeeded(silent: true)
    }

    private static func prettyName(_ raw: String) -> String {
        raw.replacingOccurrences(of: " (", with: " · ")
           .replacingOccurrences(of: ")", with: "")
    }

    private static func shortName(_ raw: String) -> String {
        let t = raw.replacingOccurrences(of: ")", with: "")
        let parts = t.components(separatedBy: " (")
        guard parts.count == 2 else { return String(t.prefix(18)) }
        let head = parts[0].replacingOccurrences(of: "Gemini ", with: "")
        return "\(head) \(parts[1])"
    }

    // MARK: - 提示与小组件快照同步

    func showToast(_ s: String) {
        toastSeq &+= 1
        let seq = toastSeq
        toast = s
        GlobalOverlayWindowManager.shared.updateToast(s)
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if toastSeq == seq {
                toast = nil
                GlobalOverlayWindowManager.shared.updateToast(nil)
            }
        }
    }

    func prefetchQuotaForWidget(force: Bool = false, forEpoch: Int? = nil) async {
        let epoch = forEpoch ?? instanceEpoch
        if let q = try? await api.quota(force: force) {
            guard epoch == instanceEpoch else { return }
            lastQuotaSnapshot = q
            syncWidgetSnapshot()
        }
    }

    func syncWidgetSnapshot() {
        let active = mergedRunning.first
        let recentItems = sessions.prefix(5).map { s in
            AgyWidgetSessionItem(
                id: s.id,
                title: title(of: s),
                updated: s.updated ?? s.started,
                running: !s.done || serverRunning[s.id] != nil,
                unread: isUnread(s)
            )
        }
        let primaryWindow = lastQuotaSnapshot?.groups?.first?.windows.first(where: { $0.remaining != nil })
        let quotaItem: AgyWidgetQuotaItem? = primaryWindow.flatMap { w in
            w.remaining.map { AgyWidgetQuotaItem(label: w.label, remaining: $0) }
        } ?? lastQuotaSnapshot?.buckets?.first(where: { $0.remaining != nil }).flatMap { b in
            b.remaining.map { AgyWidgetQuotaItem(label: b.label, remaining: $0) }
        }

        let snap = AgySharedSnapshot(
            instanceName: currentInstance.name,
            runningCount: runningCount,
            activeTaskTitle: active?.title,
            activeTaskTool: active?.latestTool.map { ToolDescribe.title($0) },
            recentSessions: recentItems,
            quotaPlan: lastQuotaSnapshot?.plan,
            quotaPrimary: quotaItem,
            updatedAt: Date()
        )
        AgySharedStore.save(snap)
        WidgetCenter.shared.reloadAllTimelines()
    }
}
