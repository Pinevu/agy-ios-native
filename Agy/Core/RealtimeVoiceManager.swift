import Foundation
import AVFoundation
import SwiftUI
import UIKit

// MARK: - 实时语音 Live 配置（动态模型与网关，兼容 xAI Grok Voice & OpenAI Realtime 协议）

enum RealtimeRoutingMode: String, Codable, CaseIterable, Identifiable {
    case smartBridge = "smart"
    case alwaysAgent = "always"
    case voiceOnly = "voice_only"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .smartBridge: return "智能分流（推荐）"
        case .alwaysAgent: return "全程调 Antigravity"
        case .voiceOnly: return "纯语音直聊"
        }
    }

    var shortLabel: String {
        switch self {
        case .smartBridge: return "智能桥接"
        case .alwaysAgent: return "全程 Agent"
        case .voiceOnly: return "纯语音"
        }
    }

    var detail: String {
        switch self {
        case .smartBridge:
            return "日常闲聊与追问由实时语音模型毫秒级直回；涉及查代码、操作 VPS、工具调用或深度分析时自动调用当前 Antigravity 会话并口语播报结果。"
        case .alwaysAgent:
            return "除简单打招呼外，所有问题均优先派发给当前 Antigravity 会话执行，实时语音层负责低延迟听写、安抚过渡与口语播报。"
        case .voiceOnly:
            return "仅使用实时语音模型直接对话，不向 Antigravity 派发任务。"
        }
    }
}

struct RealtimeVoiceConfig: Codable, Equatable {
    var baseURL: String = ""
    var model: String = ""
    var voice: String = "Ara"
    var sampleRate: Int = 24000
    var routingMode: RealtimeRoutingMode = .smartBridge
    var customInstructions: String = ""
    var vadThreshold: Double = 0.72
    var silenceDurationMs: Int = 550
    var showCaptionsByDefault: Bool = true
    var preferSpeaker: Bool = true
    var cachedModels: [String] = []

    var isConfigured: Bool {
        resolvedWebSocketURL != nil && !trimmedModel.isEmpty
    }

    var trimmedBaseURL: String {
        baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
    }

    var trimmedModel: String {
        model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedVoice: String {
        let v = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? "Ara" : v
    }

    var shortModelLabel: String {
        let clean = trimmedModel
        guard !clean.isEmpty else { return "未选模型" }
        let last = clean.split(separator: "/").last.map(String.init) ?? clean
        return last
    }

    /// 推导 GET /v1/models 地址，用于动态拉取可用模型列表
    var resolvedModelsURL: URL? {
        let raw = trimmedBaseURL
        guard !raw.isEmpty else { return nil }
        var httpRaw = raw
        if httpRaw.lowercased().hasPrefix("wss://") {
            httpRaw = "https://" + httpRaw.dropFirst(6)
        } else if httpRaw.lowercased().hasPrefix("ws://") {
            httpRaw = "http://" + httpRaw.dropFirst(5)
        }
        guard var comps = URLComponents(string: httpRaw),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        comps.query = nil
        comps.fragment = nil
        var path = comps.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        if path.lowercased().hasSuffix("/realtime") {
            path = String(path.dropLast("/realtime".count))
        }
        if path.lowercased().hasSuffix("/models") {
            comps.path = path
        } else if path.lowercased().hasSuffix("/v1") || path.lowercased().contains("/v1/") {
            comps.path = "\(path)/models"
        } else {
            comps.path = "\(path)/v1/models"
        }
        return comps.url
    }

    /// 推导 WebSocket /v1/realtime?model=... 地址（支持 http/https/ws/wss Base URL 或完整 WS 端点）
    var resolvedWebSocketURL: URL? {
        let raw = trimmedBaseURL
        guard !raw.isEmpty else { return nil }
        var wsRaw = raw
        if wsRaw.lowercased().hasPrefix("https://") {
            wsRaw = "wss://" + wsRaw.dropFirst(8)
        } else if wsRaw.lowercased().hasPrefix("http://") {
            wsRaw = "ws://" + wsRaw.dropFirst(7)
        }
        guard var comps = URLComponents(string: wsRaw),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "ws" || scheme == "wss"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        var path = comps.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let lowerPath = path.lowercased()
        if !lowerPath.hasSuffix("/realtime") && !lowerPath.contains("/realtime") && !lowerPath.hasSuffix("/ws") {
            if lowerPath.hasSuffix("/v1") || lowerPath.contains("/v1/") {
                path = "\(path)/realtime"
            } else {
                path = "\(path)/v1/realtime"
            }
        }
        comps.path = path
        let m = trimmedModel
        if !m.isEmpty {
            var q = comps.queryItems ?? []
            if !q.contains(where: { $0.name == "model" }) {
                q.append(URLQueryItem(name: "model", value: m))
                comps.queryItems = q
            }
        }
        return comps.url
    }
}

// MARK: - 实时通话状态与字幕条目

enum LiveVoicePhase: Equatable {
    case idle
    case connecting
    case listening
    case userSpeaking
    case thinking
    case runningAgent(step: String)
    case speaking
    case error(String)

    var title: String {
        switch self {
        case .idle: return "准备就绪"
        case .connecting: return "正在连接实时语音…"
        case .listening: return "正在聆听"
        case .userSpeaking: return "正在听你说…"
        case .thinking: return "正在思考…"
        case .runningAgent(let step): return step
        case .speaking: return "正在回复"
        case .error: return "连接异常"
        }
    }

    var isActiveSession: Bool {
        switch self {
        case .idle, .error: return false
        default: return true
        }
    }
}

struct LiveCaptionEntry: Identifiable, Equatable {
    enum Role: String, Equatable {
        case user
        case assistant
        case agent
        case system
    }

    let id: UUID
    let role: Role
    var text: String
    let timestamp: Date

    init(id: UUID = UUID(), role: Role, text: String, timestamp: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
    }
}

// MARK: - 全双工 PCM16 音频引擎（非 MainActor，独立串行队列，零锁死、硬件回声消除）

private final class RealtimeAudioPipeline {
    private let queue = DispatchQueue(label: "cc.nooh.agy.realtime.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()

    private var targetSampleRate: Double = 24000
    private var preferSpeaker: Bool = true
    private var isRunning = false
    private var isMuted = false
    private var isNodeAttached = false

    private var pcm16Format: AVAudioFormat?
    private var playbackFloatFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var micBuffer = Data()
    private var chunkByteThreshold: Int = 2880 // ~60ms @ 24kHz PCM16 mono

    private var playbackGeneration: Int = 0
    private var scheduledBuffers: Int = 0

    private var onMicChunk: ((Data, Float) -> Void)?
    private var onPlaybackLevel: ((Float) -> Void)?
    private var onPlaybackFinished: (() -> Void)?
    private var onAudioError: ((String) -> Void)?

    private var routeObserver: NSObjectProtocol?
    private var interruptObserver: NSObjectProtocol?

    func start(
        sampleRate: Int,
        preferSpeaker: Bool,
        onMicChunk: @escaping (Data, Float) -> Void,
        onPlaybackLevel: @escaping (Float) -> Void,
        onPlaybackFinished: @escaping () -> Void,
        onAudioError: @escaping (String) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.targetSampleRate = Double(max(8000, min(48000, sampleRate)))
            self.preferSpeaker = preferSpeaker
            self.chunkByteThreshold = max(1600, Int(self.targetSampleRate * 0.06) * 2) // 60ms Int16 mono
            self.onMicChunk = onMicChunk
            self.onPlaybackLevel = onPlaybackLevel
            self.onPlaybackFinished = onPlaybackFinished
            self.onAudioError = onAudioError
            self.installObserversIfNeeded()
            self.startEngineLocked()
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            self?.isMuted = muted
            if muted {
                self?.micBuffer.removeAll(keepingCapacity: true)
            }
        }
    }

    func setPreferSpeaker(_ speaker: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.preferSpeaker = speaker
            let session = AVAudioSession.sharedInstance()
            let hasExternalRoute = session.currentRoute.outputs.contains {
                $0.portType == .bluetoothHFP || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE || $0.portType == .headphones || $0.portType == .usbAudio
            }
            if !hasExternalRoute {
                try? session.overrideOutputAudioPort(speaker ? .speaker : .none)
            }
        }
    }

    func enqueuePCM16Output(_ pcmData: Data) {
        guard !pcmData.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, self.isRunning, let playFmt = self.playbackFloatFormat else { return }
            let frameCount = pcmData.count / 2
            guard frameCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: playFmt, frameCapacity: AVAudioFrameCount(frameCount)),
                  let floatChannel = buffer.floatChannelData?[0] else {
                return
            }
            buffer.frameLength = AVAudioFrameCount(frameCount)
            var sumSq: Float = 0
            pcmData.withUnsafeBytes { rawBuf in
                let samples = rawBuf.bindMemory(to: Int16.self)
                let count = min(frameCount, samples.count)
                for i in 0..<count {
                    let v = Float(Int16(littleEndian: samples[i])) / 32768.0
                    floatChannel[i] = v
                    sumSq += v * v
                }
            }
            let rms = sqrtf(sumSq / Float(max(1, frameCount)))
            let normLevel = min(1.0, max(0.0, rms * 3.6))
            self.onPlaybackLevel?(normLevel)

            if !self.engine.isRunning {
                try? self.engine.start()
            }
            if !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            let gen = self.playbackGeneration
            self.scheduledBuffers += 1
            self.playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    guard self.playbackGeneration == gen else { return }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                    if self.scheduledBuffers == 0 {
                        self.onPlaybackLevel?(0)
                        self.onPlaybackFinished?()
                    }
                }
            }
        }
    }

    func interruptPlayback() {
        queue.async { [weak self] in
            guard let self else { return }
            self.playbackGeneration &+= 1
            self.scheduledBuffers = 0
            if self.isNodeAttached {
                self.playerNode.stop()
                self.playerNode.reset()
                if self.isRunning && self.engine.isRunning {
                    self.playerNode.play()
                }
            }
            self.onPlaybackLevel?(0)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.removeObservers()
            self.stopEngineLocked(deactivateSession: true)
            self.onMicChunk = nil
            self.onPlaybackLevel = nil
            self.onPlaybackFinished = nil
            self.onAudioError = nil
        }
    }

    private func startEngineLocked() {
        stopEngineLocked(deactivateSession: false)
        do {
            let session = AVAudioSession.sharedInstance()
            let opts: AVAudioSession.CategoryOptions = preferSpeaker
                ? [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
                : [.allowBluetooth, .allowBluetoothA2DP]
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: opts)
            try session.setPreferredSampleRate(targetSampleRate)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let hasExternalRoute = session.currentRoute.outputs.contains {
                $0.portType == .bluetoothHFP || $0.portType == .bluetoothA2DP || $0.portType == .bluetoothLE || $0.portType == .headphones || $0.portType == .usbAudio
            }
            if !hasExternalRoute {
                try? session.overrideOutputAudioPort(preferSpeaker ? .speaker : .none)
            }

            guard let pcmFmt = AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: targetSampleRate,
                channels: 1,
                interleaved: true
            ), let floatFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: targetSampleRate,
                channels: 1,
                interleaved: false
            ) else {
                onAudioError?("音频格式初始化失败")
                return
            }
            pcm16Format = pcmFmt
            playbackFloatFormat = floatFmt

            if !isNodeAttached {
                engine.attach(playerNode)
                isNodeAttached = true
            }
            engine.disconnectNodeOutput(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: floatFmt)

            let inputNode = engine.inputNode
            inputNode.removeTap(onBus: 0)
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                onAudioError?("麦克风输入格式不可用")
                return
            }
            guard let conv = AVAudioConverter(from: hwFormat, to: pcmFmt) else {
                onAudioError?("音频采样率转换器创建失败")
                return
            }
            converter = conv
            micBuffer.removeAll(keepingCapacity: true)

            let tapFrames: AVAudioFrameCount = max(512, AVAudioFrameCount(hwFormat.sampleRate * 0.02))
            inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: hwFormat) { [weak self] buffer, _ in
                self?.handleCapturedBuffer(buffer)
            }

            engine.prepare()
            try engine.start()
            playerNode.play()
            isRunning = true
        } catch {
            isRunning = false
            onAudioError?("音频引擎启动失败：\(error.localizedDescription)")
        }
    }

    private func handleCapturedBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        queue.async { [weak self] in
            guard let self, self.isRunning, !self.isMuted,
                  let conv = self.converter,
                  let targetFmt = self.pcm16Format else {
                return
            }
            let ratio = targetFmt.sampleRate / max(1.0, inputBuffer.format.sampleRate)
            let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 64
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCapacity) else { return }

            var consumed = false
            var convError: NSError?
            let status = conv.convert(to: outBuf, error: &convError) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return inputBuffer
            }
            guard status != .error, convError == nil, outBuf.frameLength > 0,
                  let int16Ptr = outBuf.int16ChannelData?[0] else {
                return
            }

            let count = Int(outBuf.frameLength)
            var sumSq: Float = 0
            for i in 0..<count {
                let s = Float(int16Ptr[i]) / 32768.0
                sumSq += s * s
            }
            let rms = sqrtf(sumSq / Float(max(1, count)))
            let normLevel = min(1.0, max(0.0, rms * 4.5))

            self.micBuffer.append(UnsafeBufferPointer(start: int16Ptr, count: count))
            if self.micBuffer.count >= self.chunkByteThreshold {
                let chunk = self.micBuffer
                self.micBuffer = Data(capacity: self.chunkByteThreshold * 2)
                self.onMicChunk?(chunk, normLevel)
            }
        }
    }

    private func stopEngineLocked(deactivateSession: Bool) {
        isRunning = false
        playbackGeneration &+= 1
        scheduledBuffers = 0
        micBuffer.removeAll(keepingCapacity: false)
        converter = nil
        engine.inputNode.removeTap(onBus: 0)
        if isNodeAttached {
            playerNode.stop()
            playerNode.reset()
        }
        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
        isNodeAttached = false
        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func installObserversIfNeeded() {
        if routeObserver == nil {
            routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self,
                      let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
                if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
                    self.queue.async {
                        guard self.isRunning else { return }
                        self.startEngineLocked()
                    }
                }
            }
        }
        if interruptObserver == nil {
            interruptObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self,
                      let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                self.queue.async {
                    guard self.isRunning else { return }
                    if type == .began {
                        self.playerNode.pause()
                    } else if type == .ended {
                        self.startEngineLocked()
                    }
                }
            }
        }
    }

    private func removeObservers() {
        if let o = routeObserver {
            NotificationCenter.default.removeObserver(o)
            routeObserver = nil
        }
        if let o = interruptObserver {
            NotificationCenter.default.removeObserver(o)
            interruptObserver = nil
        }
    }
}

// MARK: - 实时语音 Live 管理器（WebSocket 全双工 + Antigravity Tool Bridge）

@MainActor
final class RealtimeVoiceManager: ObservableObject {
    static let shared = RealtimeVoiceManager()

    private static let configKey = "agy_realtime_voice_config_v1"
    private static let apiKeyAccount = "agy_custom_realtime_api_key"

    @Published var config: RealtimeVoiceConfig {
        didSet {
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: Self.configKey)
            }
        }
    }

    var apiKey: String {
        get { KeychainStore.load(account: Self.apiKeyAccount) ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                KeychainStore.delete(account: Self.apiKeyAccount)
            } else {
                KeychainStore.save(trimmed, account: Self.apiKeyAccount)
            }
            objectWillChange.send()
        }
    }

    // MARK: - 通话运行态 UI 绑定
    @Published var phase: LiveVoicePhase = .idle
    @Published var isMuted: Bool = false
    @Published var preferSpeaker: Bool = true
    @Published var showCaptions: Bool = true
    @Published var audioLevel: CGFloat = 0
    @Published var captions: [LiveCaptionEntry] = []
    @Published var activeAgentStep: String? = nil
    @Published var callStartedAt: Date? = nil
    @Published var connectedServerModel: String? = nil

    // 内部连接状态
    private let audioPipeline = RealtimeAudioPipeline()
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var activeToolTasks: [String: Task<Void, Never>] = [:]
    private var handledCallIds: Set<String> = []
    private var connectionEpoch: Int = 0
    private var isAudioPlaying = false
    private var activeAssistantCaptionId: UUID? = nil
    private var pendingContextSummary: String = ""
    private var sessionUpdateSent = false
    private weak var boundAppState: AppState?

    private let httpSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.configKey),
           let decoded = try? JSONDecoder().decode(RealtimeVoiceConfig.self, from: d) {
            self.config = decoded
            self.preferSpeaker = decoded.preferSpeaker
            self.showCaptions = decoded.showCaptionsByDefault
        } else {
            self.config = RealtimeVoiceConfig()
        }
    }

    var isConfigured: Bool { config.isConfigured }

    // MARK: - 动态拉取模型列表 & 连通性探测

    func fetchAvailableModels(baseURL: String, apiKey: String) async -> (models: [String], error: String?) {
        var temp = RealtimeVoiceConfig()
        temp.baseURL = baseURL
        guard let url = temp.resolvedModelsURL else {
            return ([], "请先输入有效的 Base URL（如 https://.../v1）")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, resp) = try await httpSession.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return ([], "未收到有效 HTTP 响应")
            }
            guard (200..<300).contains(http.statusCode) else {
                let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
                return ([], "拉取失败 (HTTP \(http.statusCode)) \(snippet)")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = json["data"] as? [[String: Any]] else {
                return ([], "返回格式非 OpenAI /v1/models 列表")
            }
            let rawIds = arr.compactMap { ($0["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let unique = Array(Set(rawIds))
            // 优先把实时语音/音频模型排到最前，但保留全部模型供自由选择
            let sorted = unique.sorted { a, b in
                let sa = Self.voiceModelScore(a)
                let sb = Self.voiceModelScore(b)
                if sa != sb { return sa > sb }
                return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
            }
            if sorted.isEmpty {
                return ([], "接口返回了空模型列表")
            }
            return (sorted, nil)
        } catch {
            return ([], "网络错误：\(error.localizedDescription)")
        }
    }

    private static func voiceModelScore(_ id: String) -> Int {
        let lower = id.lowercased()
        if lower.contains("realtime") { return 4 }
        if lower.contains("voice") { return 3 }
        if lower.contains("omni") || lower.contains("audio") { return 2 }
        if lower.contains("live") { return 1 }
        return 0
    }

    func testConnection(config testCfg: RealtimeVoiceConfig, apiKey testKey: String) async -> (ok: Bool, latencyMs: Int, detail: String) {
        guard let url = testCfg.resolvedWebSocketURL else {
            return (false, 0, "请先填写有效的 Base URL 与模型 ID")
        }
        guard !testCfg.trimmedModel.isEmpty else {
            return (false, 0, "请先选择或输入实时语音模型 ID")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        let key = testKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let host = url.host?.lowercased(), host.contains("openai.com") {
            req.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        let session = URLSession(configuration: cfg)
        let task = session.webSocketTask(with: req)
        let started = Date()
        task.resume()
        defer {
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        do {
            let msg = try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
                group.addTask {
                    try await task.receive()
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                    throw URLError(.timedOut)
                }
                guard let first = try await group.next() else {
                    throw URLError(.unknown)
                }
                group.cancelAll()
                return first
            }
            let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
            if case .string(let text) = msg,
               let data = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let type = obj["type"] as? String ?? "connected"
                if type == "error" {
                    let errMsg = (obj["error"] as? [String: Any])?["message"] as? String
                        ?? (obj["message"] as? String) ?? text
                    return (false, ms, "服务端报错：\(errMsg)")
                }
                let serverModel = (obj["session"] as? [String: Any])?["model"] as? String
                if let sm = serverModel, !sm.isEmpty {
                    return (true, ms, "握手成功（\(type) · 服务端模型 \(sm) · \(ms) ms）")
                }
                return (true, ms, "握手成功（收到 \(type) · \(ms) ms）")
            }
            return (true, ms, "WebSocket 握手成功（\(ms) ms）")
        } catch {
            let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
            return (false, ms, "连接失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 启动与结束实时语音通话

    func startSession(appState: AppState) async {
        stopSession()

        guard let wsURL = config.resolvedWebSocketURL, !config.trimmedModel.isEmpty else {
            phase = .error("请先在「语音服务 → 实时语音」中配置接口地址与模型")
            return
        }

        // 先停止普通听写/朗读，避免音频会话冲突
        SpeechManager.shared.stopSpeaking()
        SpeechManager.shared.cancelRecording()

        let micGranted = await requestMicPermission()
        guard micGranted else {
            phase = .error("请在系统设置中开启 Antigravity 的麦克风权限")
            return
        }

        boundAppState = appState
        pendingContextSummary = buildRecentChatContext(from: appState.items)
        preferSpeaker = config.preferSpeaker
        showCaptions = config.showCaptionsByDefault
        isMuted = false
        audioLevel = 0
        captions = []
        activeAgentStep = nil
        activeAssistantCaptionId = nil
        handledCallIds.removeAll()
        sessionUpdateSent = false
        connectedServerModel = nil
        callStartedAt = Date()
        phase = .connecting

        connectionEpoch &+= 1
        let epoch = connectionEpoch

        UIApplication.shared.isIdleTimerDisabled = true

        var req = URLRequest(url: wsURL)
        req.timeoutInterval = 20
        let key = apiKey
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let host = wsURL.host?.lowercased(), host.contains("openai.com") {
            req.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3600
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        let task = session.webSocketTask(with: req)
        wsSession = session
        wsTask = task
        task.resume()

        // 启动全双工音频管道（带 .voiceChat 硬件回声消除）
        audioPipeline.start(
            sampleRate: config.sampleRate,
            preferSpeaker: preferSpeaker,
            onMicChunk: { [weak self] pcmData, rms in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    if self.phase == .listening || self.phase == .userSpeaking {
                        self.audioLevel = CGFloat(rms)
                    }
                    self.sendMicAudio(pcmData, epoch: epoch)
                }
            },
            onPlaybackLevel: { [weak self] rms in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    if self.isAudioPlaying || rms > 0.01 {
                        self.audioLevel = CGFloat(rms)
                    }
                }
            },
            onPlaybackFinished: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    self.isAudioPlaying = false
                    if self.activeAgentStep == nil && self.phase == .speaking {
                        self.phase = .listening
                    }
                }
            },
            onAudioError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    self.phase = .error(msg)
                }
            }
        )

        // 启动 WebSocket 收包循环
        receiveTask = Task { @MainActor [weak self] in
            await self?.runReceiveLoop(task: task, epoch: epoch)
        }

        // 启动心跳保活（每 25 秒 ping）
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self, self.connectionEpoch == epoch, let ws = self.wsTask else { return }
                ws.sendPing { _ in }
            }
        }
    }

    func stopSession() {
        connectionEpoch &+= 1
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        for (_, t) in activeToolTasks {
            t.cancel()
        }
        activeToolTasks.removeAll()
        handledCallIds.removeAll()

        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsSession?.invalidateAndCancel()
        wsSession = nil

        audioPipeline.stop()
        UIApplication.shared.isIdleTimerDisabled = false

        isAudioPlaying = false
        audioLevel = 0
        activeAgentStep = nil
        activeAssistantCaptionId = nil
        callStartedAt = nil
        sessionUpdateSent = false
        boundAppState = nil
        phase = .idle
    }

    func toggleMute() {
        isMuted.toggle()
        audioPipeline.setMuted(isMuted)
        if isMuted && phase == .userSpeaking {
            phase = .listening
        }
    }

    func toggleSpeaker() {
        preferSpeaker.toggle()
        config.preferSpeaker = preferSpeaker
        audioPipeline.setPreferSpeaker(preferSpeaker)
    }

    func toggleCaptions() {
        showCaptions.toggle()
        config.showCaptionsByDefault = showCaptions
    }

    /// 手动打断当前语音播报（Barge-in）
    func interruptNow() {
        audioPipeline.interruptPlayback()
        isAudioPlaying = false
        activeAssistantCaptionId = nil
        sendJSON(["type": "response.cancel"])
        if activeAgentStep == nil && phase.isActiveSession {
            phase = .listening
        }
    }

    /// 通话中热切换路由模式
    func setRoutingMode(_ mode: RealtimeRoutingMode) {
        config.routingMode = mode
        if phase.isActiveSession {
            sendSessionUpdate(useNestedAudioSchema: lastUsedNestedAudioSchema)
        }
    }

    // MARK: - WebSocket 协议收发

    private var lastUsedNestedAudioSchema = true

    private func runReceiveLoop(task: URLSessionWebSocketTask, epoch: Int) async {
        while !Task.isCancelled && connectionEpoch == epoch {
            do {
                let message = try await task.receive()
                guard connectionEpoch == epoch else { return }
                switch message {
                case .string(let text):
                    handleServerText(text, epoch: epoch)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        handleServerText(text, epoch: epoch)
                    }
                @unknown default:
                    break
                }
            } catch {
                guard connectionEpoch == epoch else { return }
                if !Task.isCancelled {
                    audioPipeline.stop()
                    UIApplication.shared.isIdleTimerDisabled = false
                    phase = .error("实时语音连接中断：\(error.localizedDescription)")
                }
                return
            }
        }
    }

    private func handleServerText(_ text: String, epoch: Int) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }

        switch type {
        case "session.created":
            let sess = obj["session"] as? [String: Any]
            if let sm = sess?["model"] as? String, !sm.isEmpty {
                connectedServerModel = sm
            }
            // 自动协商协议格式：xAI Grok Voice 3.0 & OpenAI Realtime GA 使用 session.audio.input/output；
            // 旧版 OpenAI Realtime Beta 使用顶层 input_audio_format / output_audio_format
            let hasNestedAudio = (sess?["audio"] != nil) || (sess?["input_audio_format"] == nil)
            lastUsedNestedAudioSchema = hasNestedAudio
            if !sessionUpdateSent {
                sessionUpdateSent = true
                sendSessionUpdate(useNestedAudioSchema: hasNestedAudio)
            }
            if phase == .connecting {
                phase = .listening
            }

        case "session.updated":
            if let sm = (obj["session"] as? [String: Any])?["model"] as? String, !sm.isEmpty {
                connectedServerModel = sm
            }
            if phase == .connecting {
                phase = .listening
            }

        case "input_audio_buffer.speech_started":
            // 服务端检测到用户开口：立即执行本地 Barge-in 打断
            audioPipeline.interruptPlayback()
            isAudioPlaying = false
            activeAssistantCaptionId = nil
            if activeAgentStep == nil {
                phase = .userSpeaking
            }

        case "input_audio_buffer.speech_stopped":
            if activeAgentStep == nil {
                phase = .thinking
            }

        case let t where t.hasPrefix("conversation.item.input_audio_transcription") && t.hasSuffix(".completed"):
            let tr = (obj["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !tr.isEmpty {
                appendCaption(role: .user, text: tr)
            }

        case "response.output_audio.delta", "response.audio.delta":
            if let b64 = obj["delta"] as? String,
               let pcm = Data(base64Encoded: b64), !pcm.isEmpty {
                isAudioPlaying = true
                if activeAgentStep == nil {
                    phase = .speaking
                }
                audioPipeline.enqueuePCM16Output(pcm)
            }

        case "response.output_audio_transcript.delta", "response.audio_transcript.delta", "response.text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                appendOrUpdateAssistantCaption(delta: delta)
            }

        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            let finalTr = (obj["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalTr.isEmpty {
                finalizeAssistantCaption(fullText: finalTr)
            } else {
                activeAssistantCaptionId = nil
            }

        case "response.function_call_arguments.done":
            let callId = (obj["call_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (obj["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let argsStr = obj["arguments"] as? String ?? "{}"
            guard !callId.isEmpty, !handledCallIds.contains(callId) else { return }
            handledCallIds.insert(callId)
            handleToolCall(callId: callId, name: name, argumentsJSON: argsStr, epoch: epoch)

        case "response.output_item.done":
            if let item = obj["item"] as? [String: Any],
               (item["type"] as? String) == "function_call" {
                let callId = (item["call_id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let name = (item["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let argsStr = item["arguments"] as? String ?? "{}"
                guard !callId.isEmpty, !handledCallIds.contains(callId) else { return }
                handledCallIds.insert(callId)
                handleToolCall(callId: callId, name: name, argumentsJSON: argsStr, epoch: epoch)
            }

        case "response.done":
            activeAssistantCaptionId = nil
            if !isAudioPlaying && activeAgentStep == nil && phase.isActiveSession {
                phase = .listening
            }

        case "error":
            let errObj = obj["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String)
                ?? (obj["message"] as? String)
                ?? "实时语音服务端返回错误"
            // 忽略无害的取消竞争报错（如当前无可取消回复）
            let lower = msg.lowercased()
            if lower.contains("no active response") || lower.contains("cancellation failed") {
                return
            }
            appendCaption(role: .system, text: "错误：\(msg)")
            if phase == .connecting {
                phase = .error(msg)
            }

        default:
            break
        }
    }

    private func sendSessionUpdate(useNestedAudioSchema: Bool) {
        let rate = max(8000, min(48000, config.sampleRate))
        let instructions = buildSystemInstructions()
        var sessionDict: [String: Any] = [
            "voice": config.trimmedVoice,
            "instructions": instructions,
            "turn_detection": [
                "type": "server_vad",
                "threshold": config.vadThreshold,
                "silence_duration_ms": config.silenceDurationMs,
                "prefix_padding_ms": 300
            ]
        ]

        if useNestedAudioSchema {
            sessionDict["audio"] = [
                "input": ["format": ["type": "audio/pcm", "rate": rate]],
                "output": ["format": ["type": "audio/pcm", "rate": rate]]
            ]
        } else {
            sessionDict["modalities"] = ["text", "audio"]
            sessionDict["input_audio_format"] = "pcm16"
            sessionDict["output_audio_format"] = "pcm16"
            sessionDict["input_audio_transcription"] = ["model": "whisper-1"]
        }

        if config.routingMode != .voiceOnly {
            sessionDict["tools"] = [
                [
                    "type": "function",
                    "name": "ask_antigravity",
                    "description": "将任务或深度问题交给当前 Antigravity Agent 会话执行。Antigravity 拥有完整 VPS 终端、文件读写、代码分析、MCP 工具、联网检索与长期记忆能力。凡是需要查询真实服务器/代码/文件/网络状态、修改文件、执行命令或复杂推理的请求，都应调用此工具。",
                    "parameters": [
                        "type": "object",
                        "properties": [
                            "prompt": [
                                "type": "string",
                                "description": "要派发给 Antigravity 执行的清晰完整任务指令"
                            ]
                        ],
                        "required": ["prompt"]
                    ]
                ]
            ]
            sessionDict["tool_choice"] = "auto"
        } else {
            sessionDict["tools"] = []
        }

        sendJSON([
            "type": "session.update",
            "session": sessionDict
        ])
    }

    private func buildSystemInstructions() -> String {
        var lines: [String] = [
            "你是 Antigravity 移动端的实时语音助手，正在与用户进行全双工语音通话。",
            "表达要求：全程用自然、简洁、亲切的口语回复，避免朗读 Markdown 符号、长代码块、URL 或大段列表。"
        ]
        switch config.routingMode {
        case .smartBridge:
            lines.append("工具策略：日常寒暄、简短确认直接口语秒回；只要涉及查询服务器/VPS、读写项目文件、写代码、查最新资料、调用 MCP 工具或复杂排查，先用一句话自然告知用户正在处理，并立即调用 ask_antigravity 工具，拿到真实结果后再口语化汇报核心结论。")
        case .alwaysAgent:
            lines.append("工具策略：除极简单的打招呼或确认外，所有实质性提问与任务都先简短回应一句“好，我交给 Antigravity 处理”，然后调用 ask_antigravity 工具，等结果返回后提炼重点口语播报。")
        case .voiceOnly:
            lines.append("当前为纯语音直聊模式，直接自然对话即可。")
        }
        let custom = config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            lines.append("用户自定义补充指令：\(custom)")
        }
        if !pendingContextSummary.isEmpty {
            lines.append("当前文字会话最近上下文供参考：\n\(pendingContextSummary)")
        }
        return lines.joined(separator: "\n")
    }

    private func buildRecentChatContext(from items: [ChatItem]) -> String {
        var snippets: [String] = []
        for item in items.suffix(12) {
            switch item.kind {
            case .user(let text, _, _):
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    snippets.append("用户：\(String(clean.prefix(240)))")
                }
            case .assistant(let text):
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    snippets.append("Antigravity：\(String(clean.prefix(320)))")
                }
            default:
                break
            }
        }
        let joined = snippets.suffix(6).joined(separator: "\n")
        return String(joined.prefix(1500))
    }

    // MARK: - Antigravity 工具桥接执行

    private func handleToolCall(callId: String, name: String, argumentsJSON: String, epoch: Int) {
        guard name == "ask_antigravity" else {
            sendToolOutput(callId: callId, output: "{\"error\":\"unsupported tool: \(name)\"}")
            return
        }
        var prompt = ""
        if let data = argumentsJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let p = obj["prompt"] as? String {
            prompt = p.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if prompt.isEmpty {
            prompt = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !prompt.isEmpty else {
            sendToolOutput(callId: callId, output: "{\"error\":\"empty prompt\"}")
            return
        }
        guard let appState = boundAppState else {
            sendToolOutput(callId: callId, output: "{\"error\":\"Antigravity session unavailable\"}")
            return
        }

        let stepText = "Antigravity 正在处理…"
        activeAgentStep = stepText
        phase = .runningAgent(step: stepText)
        appendCaption(role: .agent, text: "派发任务：\(prompt)")

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.connectionEpoch == epoch {
                    self.activeToolTasks.removeValue(forKey: callId)
                }
            }
            let result = await appState.executeLiveVoiceTask(prompt: prompt) { [weak self] step in
                guard let self, self.connectionEpoch == epoch else { return }
                let label = "Antigravity · \(step)"
                self.activeAgentStep = label
                self.phase = .runningAgent(step: label)
            }
            guard let self, self.connectionEpoch == epoch, !Task.isCancelled else { return }

            self.activeAgentStep = nil
            self.phase = .thinking

            // 限制回传给语音层的长度，避免超长日志阻塞语音播报
            let maxLen = 3200
            let trimmedResult: String
            if result.count > maxLen {
                trimmedResult = String(result.prefix(maxLen)) + "\n…（完整内容与代码已写入当前文字聊天记录，请用简洁口语向用户汇报重点）"
            } else {
                trimmedResult = result
            }
            self.appendCaption(role: .agent, text: "执行完成，正在口语播报…")

            let payloadObj: [String: Any] = [
                "status": "completed",
                "result": trimmedResult,
                "hint": "请用自然简短的口语向用户总结核心结果；如有详细代码或长日志，告知用户已同步保存在文字对话中。"
            ]
            let jsonOut: String
            if let d = try? JSONSerialization.data(withJSONObject: payloadObj),
               let s = String(data: d, encoding: .utf8) {
                jsonOut = s
            } else {
                jsonOut = trimmedResult
            }
            self.sendToolOutput(callId: callId, output: jsonOut)
        }
        activeToolTasks[callId] = task
    }

    private func sendToolOutput(callId: String, output: String) {
        sendJSON([
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callId,
                "output": output
            ]
        ])
        sendJSON(["type": "response.create"])
    }

    private func sendMicAudio(_ pcmData: Data, epoch: Int) {
        guard connectionEpoch == epoch, sessionUpdateSent, !isMuted, wsTask != nil else { return }
        sendJSON([
            "type": "input_audio_buffer.append",
            "audio": pcmData.base64EncodedString()
        ])
    }

    private func sendJSON(_ dict: [String: Any]) {
        guard let ws = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        ws.send(.string(text)) { _ in }
    }

    // MARK: - 字幕辅助

    private func appendCaption(role: LiveCaptionEntry.Role, text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        captions.append(LiveCaptionEntry(role: role, text: clean))
        if captions.count > 60 {
            captions.removeFirst(captions.count - 60)
        }
    }

    private func appendOrUpdateAssistantCaption(delta: String) {
        if let id = activeAssistantCaptionId,
           let idx = captions.firstIndex(where: { $0.id == id }) {
            captions[idx].text += delta
        } else {
            let entry = LiveCaptionEntry(role: .assistant, text: delta)
            activeAssistantCaptionId = entry.id
            captions.append(entry)
            if captions.count > 60 {
                captions.removeFirst(captions.count - 60)
            }
        }
    }

    private func finalizeAssistantCaption(fullText: String) {
        if let id = activeAssistantCaptionId,
           let idx = captions.firstIndex(where: { $0.id == id }) {
            captions[idx].text = fullText
        } else {
            appendCaption(role: .assistant, text: fullText)
        }
        activeAssistantCaptionId = nil
    }

    // MARK: - 权限

    private func requestMicPermission() async -> Bool {
        await withCheckedContinuation { cont in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                cont.resume(returning: granted)
            }
        }
    }
}
