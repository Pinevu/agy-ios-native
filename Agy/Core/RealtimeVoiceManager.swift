import Foundation
import AVFoundation
import Accelerate
import SwiftUI
import UIKit

// MARK: - 实时语音 Live 配置（动态模型与网关，兼容 xAI Grok Voice / OpenAI Realtime GA & Beta）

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
    /// 派发任务给 Antigravity 前先向用户确认（支持口头或屏幕点击确认，默认开启）
    var confirmBeforeDispatch: Bool = true
    var customInstructions: String = ""
    var vadThreshold: Double = 0.35
    var silenceDurationMs: Int = 300
    var showCaptionsByDefault: Bool = true
    var preferSpeaker: Bool = true
    var cachedModels: [String] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        voice = try c.decodeIfPresent(String.self, forKey: .voice) ?? "Ara"
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate) ?? 24000
        routingMode = try c.decodeIfPresent(RealtimeRoutingMode.self, forKey: .routingMode) ?? .smartBridge
        confirmBeforeDispatch = try c.decodeIfPresent(Bool.self, forKey: .confirmBeforeDispatch) ?? true
        customInstructions = try c.decodeIfPresent(String.self, forKey: .customInstructions) ?? ""
        vadThreshold = try c.decodeIfPresent(Double.self, forKey: .vadThreshold) ?? 0.35
        silenceDurationMs = try c.decodeIfPresent(Int.self, forKey: .silenceDurationMs) ?? 300
        showCaptionsByDefault = try c.decodeIfPresent(Bool.self, forKey: .showCaptionsByDefault) ?? true
        preferSpeaker = try c.decodeIfPresent(Bool.self, forKey: .preferSpeaker) ?? true
        cachedModels = try c.decodeIfPresent([String].self, forKey: .cachedModels) ?? []
    }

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
        return clean.split(separator: "/").last.map(String.init) ?? clean
    }

    var isOpenAIOfficialHost: Bool {
        guard let host = resolvedWebSocketURL?.host?.lowercased() else { return false }
        return host == "api.openai.com" || host.hasSuffix(".openai.com")
    }

    /// OpenAI Realtime PCM16 仅支持 24000Hz，其他网关支持 16000/24000Hz
    var effectiveSampleRate: Int {
        if isOpenAIOfficialHost { return 24000 }
        return (sampleRate == 16000 || sampleRate == 24000) ? sampleRate : 24000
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

    /// 推导 WebSocket /v1/realtime?model=... 地址（P2-1: 严格路径后缀匹配 + 始终用当前 model 覆写 query）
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
        let isExplicitRealtimePath = lowerPath.hasSuffix("/realtime") || lowerPath.hasSuffix("/ws") || lowerPath.hasSuffix("/ws/realtime")
        if !isExplicitRealtimePath {
            if lowerPath.hasSuffix("/v1") || lowerPath.contains("/v1/") {
                path = "\(path)/realtime"
            } else {
                path = "\(path)/v1/realtime"
            }
        }
        comps.path = path
        let m = trimmedModel
        if !m.isEmpty {
            var q = (comps.queryItems ?? []).filter { $0.name != "model" }
            q.append(URLQueryItem(name: "model", value: m))
            comps.queryItems = q
        }
        return comps.url
    }
}

// MARK: - 实时通话状态与字幕条目

enum LiveVoicePhase: Equatable {
    case idle
    case connecting
    case reconnecting(attempt: Int)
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
        case .reconnecting(let n): return "网络重连中（第 \(n) 次）…"
        case .listening: return "正在聆听"
        case .userSpeaking: return "正在听你说…"
        case .thinking: return "正在思考…"
        case .runningAgent: return "Antigravity 执行中"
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

/// 进入实时语音时显式传递的目标会话上下文（避免从历史会话跳转时丢失 sessionId / conversationId / 标题）
struct LiveVoiceSessionContext: Equatable {
    let sessionId: String?
    let conversationId: String?
    let sessionTitle: String?
}

/// 待用户确认后才派发给 Antigravity 执行的实时语音任务
struct PendingAgentDispatch: Identifiable, Equatable {
    let id: String
    let prompt: String
    let epoch: Int
    let createdAt: Date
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

// MARK: - 线程安全传输态（供后台 WebSocket 收发直接读写，零 MainActor 阻塞）

private final class RealtimeTransportGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: Int = 0
    private var sessionReady: Bool = false
    private var muted: Bool = false
    private var cancelledResponseIds: Set<String> = []
    private var wsTask: URLSessionWebSocketTask?

    func reset(epoch: Int, wsTask: URLSessionWebSocketTask?) {
        lock.lock()
        self.epoch = epoch
        self.wsTask = wsTask
        self.sessionReady = false
        self.muted = false
        self.cancelledResponseIds.removeAll()
        lock.unlock()
    }

    func invalidate(epoch: Int) {
        lock.lock()
        self.epoch = epoch
        self.wsTask = nil
        self.sessionReady = false
        self.cancelledResponseIds.removeAll()
        lock.unlock()
    }

    func setSessionReady(_ ready: Bool, epoch: Int) {
        lock.lock()
        if self.epoch == epoch {
            self.sessionReady = ready
        }
        lock.unlock()
    }

    func setMuted(_ m: Bool) {
        lock.lock()
        self.muted = m
        lock.unlock()
    }

    func markResponseCancelled(_ responseId: String) {
        guard !responseId.isEmpty else { return }
        lock.lock()
        cancelledResponseIds.insert(responseId)
        if cancelledResponseIds.count > 64 {
            cancelledResponseIds.removeFirst()
        }
        lock.unlock()
    }

    func isResponseCancelled(_ responseId: String?) -> Bool {
        guard let responseId, !responseId.isEmpty else { return false }
        lock.lock()
        let hit = cancelledResponseIds.contains(responseId)
        lock.unlock()
        return hit
    }

    func currentTaskForMicSend(epoch: Int) -> URLSessionWebSocketTask? {
        lock.lock()
        let ok = (self.epoch == epoch && self.sessionReady && !self.muted)
        let task = ok ? self.wsTask : nil
        lock.unlock()
        return task
    }

    func isCurrentEpoch(_ epoch: Int) -> Bool {
        lock.lock()
        let ok = (self.epoch == epoch)
        lock.unlock()
        return ok
    }
}

// MARK: - WebSocket 生命周期代理（捕获建连、关闭码及 HTTP 401/403/404 状态）

private final class RealtimeWSDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: (() -> Void)?
    var onHTTPStatus: ((Int) -> Void)?
    var onClose: ((URLSessionWebSocketTask.CloseCode, String?) -> Void)?

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        onOpen?()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        let txt = reason.flatMap { String(data: $0, encoding: .utf8) }
        onClose?(closeCode, txt)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let http = task.response as? HTTPURLResponse {
            onHTTPStatus?(http.statusCode)
        }
    }
}

// MARK: - 实时语音音频输出设备模型

enum LiveAudioOutputKind: String, Equatable, Sendable {
    case speaker
    case receiver
    case bluetooth
    case headphones
    case usb
    case carAudio
    case airPlay
}

struct LiveAudioRouteOption: Identifiable, Equatable, Sendable {
    static let speakerID = "builtin:speaker"
    static let receiverID = "builtin:receiver"

    let id: String
    let kind: LiveAudioOutputKind
    let name: String
    let subtitle: String
    let systemImage: String
    let inputPortUID: String?
    let isOutputOnlyExternal: Bool

    static let builtInSpeaker = LiveAudioRouteOption(
        id: speakerID,
        kind: .speaker,
        name: "扬声器",
        subtitle: "免提外放 · 远场拾音",
        systemImage: "speaker.wave.2.fill",
        inputPortUID: nil,
        isOutputOnlyExternal: false
    )

    static let builtInReceiver = LiveAudioRouteOption(
        id: receiverID,
        kind: .receiver,
        name: "听筒",
        subtitle: "贴耳通话 · 近场拾音",
        systemImage: "iphone.gen3",
        inputPortUID: nil,
        isOutputOnlyExternal: false
    )

    var isExternal: Bool {
        kind != .speaker && kind != .receiver
    }
}

struct LiveAudioRouteSnapshot: Equatable, Sendable {
    let activeRoute: LiveAudioRouteOption
    let availableRoutes: [LiveAudioRouteOption]
    let externalRouteName: String?
    let isBuiltInSpeaker: Bool
    /// 是否属于公放声学环境（内置扬声器或车载蓝牙 A2DP / AirPlay 音响，音乐会回流至手机麦克风）
    let isOpenAirPlayback: Bool
}

// MARK: - 全双工 PCM16 音频引擎（防自我重启死循环 + VPIO 硬件 AEC 自愈降级 + 单声道提取 + 奇数字节安全）

private final class RealtimeAudioPipeline: @unchecked Sendable {
    private enum PreferredRouteTarget: Equatable {
        case auto
        case speaker
        case receiver
        case external(uid: String?, kind: LiveAudioOutputKind, name: String, preferA2DP: Bool)
    }

    private enum SessionRouteProfile {
        case a2dpMedia
        case pickerDiscovery
        case hfpVoice
        case builtInSpeaker
        case builtInReceiver
    }

    private enum MusicEchoGateState {
        case idle
        case probing
        case open
    }

    /// 麦克风采集与音频引擎生命周期队列（绝不执行 Core ML 推理）
    private let queue = DispatchQueue(label: "cc.nooh.agy.realtime.audio", qos: .userInteractive)
    /// 独立下行 TTS 播放调度队列（与采集/声纹推理彻底隔离，消除播放卡顿与串行等待）
    private let playbackQueue = DispatchQueue(label: "cc.nooh.agy.realtime.playback", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?

    // 以下播放态仅在 playbackQueue 读写，与采集队列零锁争用
    private var playbackEngine: AVAudioEngine?
    private var playbackPlayerNode: AVAudioPlayerNode?
    private var playbackRunning: Bool = false
    private var playbackSpeakerGate: SpeakerVerificationGate?
    private var playbackIsBuiltInSpeaker: Bool = true
    private var playbackCurrentGain: Float = 2.4

    private var targetSampleRate: Double = 24000
    private var preferSpeaker: Bool = true
    private var hasEarpiece: Bool = true
    private var routeTarget: PreferredRouteTarget = .auto
    private var suppressA2DPForReceiver: Bool = false
    private var isUsingBuiltInSpeaker: Bool = true
    private var isExternalSpeakerPlayback: Bool = false
    private var isCurrentRunA2DPMediaRoute: Bool = false
    private var isCurrentRunVPIOActive: Bool = false
    private var isSystemRoutePickerOpen: Bool = false
    private var lastConfiguredHardwareSampleRate: Double = 0
    private var useVoiceProcessing: Bool = true
    private var isRunning = false
    private var isConfiguringEngine = false
    private var isInterrupted = false
    private var isMuted = false
    private var startGeneration: Int = 0
    private var formatRetryCount: Int = 0
    private var lastEngineStartTime: CFTimeInterval = 0
    private var tapCallbacksInCurrentRun: Int = 0
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var vpioWatchdogWorkItem: DispatchWorkItem?
    private var speakerRouteVerifyWorkItem: DispatchWorkItem?

    private var pcm16Format: AVAudioFormat?
    private var playbackFloatFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var voiceprint16kFormat: AVAudioFormat?
    private var voiceprintConverter: AVAudioConverter?
    private var micBuffer = Data()
    private var micRaw16kSamples: [Float] = []
    private var micRawSumSq: Float = 0
    private var micRawFrameCount: Int = 0
    private var chunkByteThreshold: Int = 2880 // ~60ms @ 24kHz PCM16 mono

    // 远场自适应语音增益 + 65Hz 高通去直流/低频降噪 + 语音保持窗（仅在 queue 内读写）
    private var agcNoiseFloorRMS: Float = 0.002
    private var agcCurrentGain: Float = 1.0
    private var agcRecentRMSWindow: [Float] = []
    private let agcRMSWindowCapacity: Int = 40
    private var agcWarmupFrames: Int = 0
    private var agcSpeechHangoverFrames: Int = 0
    private var hpPrevX: Float = 0
    private var hpPrevY: Float = 0
    // 无声纹门禁时的内置扬声器外放回声抑制门控（防 AI 扬声器声音回流 server_vad 引发自激复读，保留高声打断与耳机全双工）
    private var echoGatePreRollChunks: [Data] = []
    private var echoGateBargeInStreak: Int = 0
    private var echoGateBargeInUnlocked: Bool = false
    // 公放背景音乐回声门控 + Duck-Probe 压音证伪（仅在 queue 内读写）
    private var bgMusicPlaying: Bool = false
    private var bgMusicEffectiveVolume: Float = 0
    private var bgMusicOnOpenAir: Bool = false
    private var bgMusicProbeDuckActive: Bool = false
    private var bgMusicLeakRMSWindow: [Float] = []
    private let bgMusicLeakWindowCapacity: Int = 45 // ~1.35s @ 30ms
    private var bgMusicLeakFloorRMS: Float = 0.008
    private var musicGateState: MusicEchoGateState = .idle
    private var musicGatePreRoll: [Data] = []
    private var musicGateProbeFrames: Int = 0
    private var musicGateProbePostDuckHits: Int = 0
    private var musicGateProbePeakRMS: Float = 0
    private var musicGateSilenceFrames: Int = 0
    private var musicGateRejectCooldownUntil: CFTimeInterval = 0

    private let playbackStateLock = NSLock()
    private var assistantPlaybackActive: Bool = false
    private var assistantPlaybackEndedAt: CFTimeInterval = 0
    private var assistantPlaybackTailDuration: CFTimeInterval = 0.45
    private var assistantPlaybackRawRMS: Float = 0
    private var playbackAcceptingInput: Bool = false
    private var lastSentMicPeakRawRMS: Float = 0
    private var lastSentMicPeakAt: CFTimeInterval = 0

    // 播放端奇数字节粘包缓存与 80ms 抖动预缓冲
    private var pcmCarryByte: UInt8? = nil
    private var prebufferQueue: [(buffer: AVAudioPCMBuffer, rms: Float)] = []
    private var prebufferedFrames: Int = 0
    private var prebufferThresholdFrames: Int = 1920 // 80ms @ 24kHz
    private var hasStartedTurnPlayback = false
    private var turnAudioStreamDone = false
    private var playbackGeneration: Int = 0
    private var scheduledBuffers: Int = 0
    private var lastLevelEmitTime: CFTimeInterval = 0

    private var onMicChunk: ((Data, Float) -> Void)?
    private var onMicLevel: ((Float) -> Void)?
    private var onPlaybackLevel: ((Float) -> Void)?
    private var onPlaybackFinished: ((Bool) -> Void)?
    private var onRouteStateChanged: ((LiveAudioRouteSnapshot) -> Void)?
    private var onAudioError: ((String) -> Void)?
    private var onMusicEchoProbeDuck: ((Bool) -> Void)?
    private var speakerGate: SpeakerVerificationGate?

    private var routeObserver: NSObjectProtocol?
    private var interruptObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?

    func start(
        sampleRate: Int,
        preferSpeaker: Bool,
        hasEarpiece: Bool,
        speakerGate: SpeakerVerificationGate? = nil,
        onMicChunk: @escaping (Data, Float) -> Void,
        onMicLevel: ((Float) -> Void)? = nil,
        onPlaybackLevel: @escaping (Float) -> Void,
        onPlaybackFinished: @escaping (Bool) -> Void,
        onRouteStateChanged: @escaping (LiveAudioRouteSnapshot) -> Void,
        onAudioError: @escaping (String) -> Void,
        onMusicEchoProbeDuck: ((Bool) -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelScheduledRestartsLocked()
            self.startGeneration &+= 1
            self.formatRetryCount = 0
            self.useVoiceProcessing = true
            self.isInterrupted = false
            self.targetSampleRate = Double(max(8000, min(48000, sampleRate)))
            self.hasEarpiece = hasEarpiece
            self.preferSpeaker = hasEarpiece ? preferSpeaker : true
            self.routeTarget = .auto
            self.suppressA2DPForReceiver = false
            self.isExternalSpeakerPlayback = false
            self.isCurrentRunA2DPMediaRoute = false
            self.isCurrentRunVPIOActive = false
            self.isSystemRoutePickerOpen = false
            self.lastConfiguredHardwareSampleRate = 0
            self.chunkByteThreshold = max(960, Int(self.targetSampleRate * 0.03) * 2)
            let prebufFrames = max(480, Int(self.targetSampleRate * 0.04))
            self.speakerGate?.onAsyncWakeup = nil
            self.speakerGate = speakerGate
            self.speakerGate?.resetSession()
            self.resetAssistantPlaybackGuard()
            let currentGen = self.startGeneration
            self.speakerGate?.onAsyncWakeup = { [weak self] in
                guard let self else { return }
                self.queue.async { [weak self] in
                    guard let self, self.startGeneration == currentGen,
                          self.isRunning, !self.isInterrupted, !self.isMuted,
                          let gate = self.speakerGate,
                          let ready = gate.drainReadyBurst() else { return }
                    for outChunk in ready.chunks {
                        self.onMicChunk?(outChunk, ready.normLevel)
                    }
                }
            }
            self.onMicChunk = onMicChunk
            self.onMicLevel = onMicLevel
            self.onRouteStateChanged = onRouteStateChanged
            self.onAudioError = onAudioError
            self.onMusicEchoProbeDuck = onMusicEchoProbeDuck
            self.resetMusicEchoGateLocked(releaseDuck: true)
            self.playbackQueue.sync {
                self.prebufferThresholdFrames = prebufFrames
                self.playbackSpeakerGate = speakerGate
                self.onPlaybackLevel = onPlaybackLevel
                self.onPlaybackFinished = onPlaybackFinished
            }
            self.installSessionObserversIfNeeded()
            self.startEngineLocked(gen: self.startGeneration)
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            self?.isMuted = muted
            if muted {
                self?.micBuffer.removeAll(keepingCapacity: true)
                self?.micRaw16kSamples.removeAll(keepingCapacity: true)
                self?.micRawSumSq = 0
                self?.micRawFrameCount = 0
                self?.agcSpeechHangoverFrames = 0
                self?.hpPrevX = 0
                self?.hpPrevY = 0
                self?.resetMusicEchoGateLocked(releaseDuck: true)
                self?.speakerGate?.reset()
            }
        }
    }

    func setBackgroundMusicState(playing: Bool, effectiveVolume: Float, onOpenAirSpeaker: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let wasOpenAirPlaying = self.bgMusicPlaying && self.bgMusicOnOpenAir
            self.bgMusicPlaying = playing
            self.bgMusicEffectiveVolume = max(0, min(1.0, effectiveVolume))
            self.bgMusicOnOpenAir = onOpenAirSpeaker
            let nowOpenAirPlaying = playing && onOpenAirSpeaker
            if wasOpenAirPlaying && !nowOpenAirPlaying {
                self.resetMusicEchoGateLocked(releaseDuck: true)
                self.bgMusicLeakRMSWindow.removeAll(keepingCapacity: true)
                self.bgMusicLeakFloorRMS = 0.008
            }
        }
    }

    func recentMicPeakRawRMS(within seconds: CFTimeInterval) -> Float {
        playbackStateLock.lock()
        let peak = lastSentMicPeakRawRMS
        let at = lastSentMicPeakAt
        playbackStateLock.unlock()
        guard at > 0, (CACurrentMediaTime() - at) <= seconds else { return 0 }
        return peak
    }

    private func recordSentMicPeakRawRMS(_ rms: Float) {
        let now = CACurrentMediaTime()
        playbackStateLock.lock()
        if (now - lastSentMicPeakAt) > 1.8 || rms >= lastSentMicPeakRawRMS {
            lastSentMicPeakRawRMS = rms
        }
        lastSentMicPeakAt = now
        playbackStateLock.unlock()
    }

    private func resetMusicEchoGateLocked(releaseDuck: Bool) {
        musicGateState = .idle
        musicGatePreRoll.removeAll(keepingCapacity: true)
        musicGateProbeFrames = 0
        musicGateProbePostDuckHits = 0
        musicGateProbePeakRMS = 0
        musicGateSilenceFrames = 0
        if releaseDuck && bgMusicProbeDuckActive {
            bgMusicProbeDuckActive = false
            let cb = onMusicEchoProbeDuck
            DispatchQueue.main.async { cb?(false) }
        }
    }

    func updateSampleRate(_ sampleRate: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            let clamped = Double(max(8000, min(48000, sampleRate)))
            guard abs(self.targetSampleRate - clamped) > 1.0 else { return }
            self.targetSampleRate = clamped
            self.chunkByteThreshold = max(960, Int(clamped * 0.03) * 2)
            let prebufFrames = max(480, Int(clamped * 0.04))
            self.playbackQueue.sync {
                self.prebufferThresholdFrames = prebufFrames
            }
            if self.isRunning {
                self.scheduleCoalescedRestartLocked(after: 0.05)
            }
        }
    }

    func setPreferSpeaker(_ speaker: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetSpeaker = self.hasEarpiece ? speaker : true
            let prefChanged = (self.preferSpeaker != targetSpeaker)
            self.preferSpeaker = targetSpeaker
            // 仅当用户在设置页真实修改了默认外放偏好时才切路由；避免调整 VAD/字幕等其他配置时把正在用的蓝牙/耳机抢回扬声器
            guard prefChanged else { return }
            let newTarget: PreferredRouteTarget = targetSpeaker ? .speaker : .receiver
            let changed = (self.routeTarget != newTarget)
            self.routeTarget = newTarget
            self.suppressA2DPForReceiver = false
            if self.isRunning && changed {
                self.scheduleCoalescedRestartLocked(after: 0.03)
            } else if self.isRunning {
                self.emitRouteSnapshotLocked(session: AVAudioSession.sharedInstance())
            }
        }
    }

    func selectRoute(_ option: LiveAudioRouteOption) {
        queue.async { [weak self] in
            guard let self else { return }
            let newTarget: PreferredRouteTarget
            switch option.kind {
            case .speaker:
                self.preferSpeaker = true
                newTarget = .speaker
            case .receiver:
                guard self.hasEarpiece else { return }
                self.preferSpeaker = false
                newTarget = .receiver
            case .bluetooth, .headphones, .usb, .carAudio, .airPlay:
                let preferA2DP = option.isOutputOnlyExternal
                    || option.kind == .carAudio
                    || option.kind == .airPlay
                    || Self.isCarLikeBluetoothName(option.name)
                newTarget = .external(
                    uid: option.inputPortUID,
                    kind: option.kind,
                    name: option.name,
                    preferA2DP: preferA2DP
                )
            }
            self.routeTarget = newTarget
            self.suppressA2DPForReceiver = false
            self.isSystemRoutePickerOpen = false
            if self.isRunning {
                // 统一走合并重启：同步切换 .default(A2DP)/.voiceChat/.videoChat、采样率、VPIO 与目标端口，保证切设备不断声
                self.scheduleCoalescedRestartLocked(after: 0.03)
            } else {
                self.emitRouteSnapshotLocked(session: AVAudioSession.sharedInstance())
            }
        }
    }

    /// 打开系统 AVRoutePickerView 前解除 VPIO / .videoChat 对 A2DP 与 AirPlay 的封锁，确保车载蓝牙立即可发现且可切入
    func prepareForSystemRoutePicker() {
        queue.async { [weak self] in
            guard let self else { return }
            self.suppressA2DPForReceiver = false
            self.isSystemRoutePickerOpen = true
            let session = AVAudioSession.sharedInstance()
            if self.isRunning {
                if self.isCurrentRunVPIOActive || !self.isCurrentRunA2DPMediaRoute {
                    self.scheduleCoalescedRestartLocked(after: 0.01)
                } else {
                    try? self.applyAudioSessionCategoryLocked(session: session, profile: .pickerDiscovery)
                    try? session.overrideOutputAudioPort(.none)
                    try? session.setPreferredInput(nil)
                    self.emitRouteSnapshotLocked(session: session)
                }
            } else {
                self.emitRouteSnapshotLocked(session: session)
            }
        }
    }

    /// 系统 AVRoutePickerView 关闭后固化用户刚选的设备（若是车载蓝牙 A2DP / AirPlay 则保持无 VPIO 媒体模式绝不弹回扬声器）
    func didDismissSystemRoutePicker() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isSystemRoutePickerOpen = false
            let session = AVAudioSession.sharedInstance()
            let snapshot = self.buildRouteSnapshotLocked(session: session)
            let active = snapshot.activeRoute
            if active.isExternal {
                let isA2DPOut = session.currentRoute.outputs.contains {
                    Self.isA2DPMediaOutputPort($0.portType)
                }
                self.routeTarget = .external(
                    uid: isA2DPOut ? nil : active.inputPortUID,
                    kind: active.kind,
                    name: active.name,
                    preferA2DP: isA2DPOut
                )
            } else if active.kind == .speaker {
                self.routeTarget = .speaker
                self.preferSpeaker = true
            } else if active.kind == .receiver {
                self.routeTarget = .receiver
                self.preferSpeaker = false
            }
            self.emitRouteSnapshotLocked(session: session)
            if self.isRunning {
                let wantA2DP: Bool
                if case .external(_, _, _, let preferA2DP) = self.routeTarget {
                    wantA2DP = preferA2DP
                } else {
                    wantA2DP = false
                }
                if wantA2DP != self.isCurrentRunA2DPMediaRoute || (!active.isExternal && !self.isCurrentRunVPIOActive && self.useVoiceProcessing) {
                    self.scheduleCoalescedRestartLocked(after: 0.12)
                }
            }
        }
    }

    func refreshRouteSnapshot(hasEarpiece: Bool? = nil, completion: ((LiveAudioRouteSnapshot) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if let hasEarpiece {
                self.hasEarpiece = hasEarpiece
            }
            let session = AVAudioSession.sharedInstance()
            let snapshot = self.buildRouteSnapshotLocked(session: session)
            if self.isRunning {
                let speakerHandsFree = snapshot.isBuiltInSpeaker
                self.isUsingBuiltInSpeaker = speakerHandsFree
                self.playbackQueue.async { [weak self] in
                    self?.playbackIsBuiltInSpeaker = speakerHandsFree
                    self?.playbackCurrentGain = speakerHandsFree ? 2.4 : 1.35
                }
                self.onRouteStateChanged?(snapshot)
            }
            completion?(snapshot)
        }
    }

    private func resetAssistantPlaybackGuard() {
        playbackStateLock.lock()
        assistantPlaybackActive = false
        assistantPlaybackEndedAt = 0
        assistantPlaybackTailDuration = 0.45
        assistantPlaybackRawRMS = 0
        playbackAcceptingInput = false
        lastSentMicPeakRawRMS = 0
        lastSentMicPeakAt = 0
        playbackStateLock.unlock()
    }

    private func setPlaybackAcceptingInput(_ accepting: Bool) {
        playbackStateLock.lock()
        playbackAcceptingInput = accepting
        playbackStateLock.unlock()
    }

    private func isPlaybackAcceptingInput() -> Bool {
        playbackStateLock.lock()
        let ok = playbackAcceptingInput
        playbackStateLock.unlock()
        return ok
    }

    @discardableResult
    private func setAssistantPlaybackActive(_ active: Bool, tailDuration: CFTimeInterval = 0.45) -> Bool {
        playbackStateLock.lock()
        let wasActive = assistantPlaybackActive
        if active {
            assistantPlaybackActive = true
            assistantPlaybackTailDuration = 0.45
        } else if assistantPlaybackActive {
            assistantPlaybackActive = false
            assistantPlaybackEndedAt = CACurrentMediaTime()
            assistantPlaybackTailDuration = tailDuration
            assistantPlaybackRawRMS = 0
        }
        playbackStateLock.unlock()
        return wasActive
    }

    private func updateAssistantPlaybackRawRMS(_ rms: Float) {
        playbackStateLock.lock()
        assistantPlaybackRawRMS = max(0, min(1.0, rms))
        playbackStateLock.unlock()
    }

    private func playbackEchoState() -> (inWindow: Bool, playbackRMS: Float) {
        playbackStateLock.lock()
        let active = assistantPlaybackActive
        let endedAt = assistantPlaybackEndedAt
        let tail = assistantPlaybackTailDuration
        let rms = assistantPlaybackRawRMS
        playbackStateLock.unlock()
        if active { return (true, rms) }
        let inTail = endedAt > 0 && (CACurrentMediaTime() - endedAt) < tail
        return (inTail, inTail ? rms * 0.5 : 0)
    }

    private func isWithinAssistantPlaybackOrTail() -> Bool {
        playbackEchoState().inWindow
    }

    /// 新回复开始时复位播报流预缓冲状态，并立即关闭上轮声纹放行窗防止 AI 自激回声
    func beginAssistantAudioTurn() {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.playbackSpeakerGate?.closeTurnForAssistantReply()
            self.turnAudioStreamDone = false
            self.pcmCarryByte = nil
            if self.scheduledBuffers == 0 {
                self.hasStartedTurnPlayback = false
                self.playbackCurrentGain = self.playbackIsBuiltInSpeaker ? 2.4 : 1.35
                self.prebufferQueue.removeAll(keepingCapacity: true)
                self.prebufferedFrames = 0
            }
        }
    }

    /// 服务端通知 response.output_audio.done：立即把剩余不足 80ms 的尾包全部排入播放
    func markAssistantAudioStreamDone() {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.turnAudioStreamDone = true
            self.pcmCarryByte = nil
            if !self.prebufferQueue.isEmpty {
                self.flushPrebufferLocked()
            } else if self.scheduledBuffers == 0 {
                self.setAssistantPlaybackActive(false)
                self.playbackSpeakerGate?.setAssistantSpeaking(false)
                self.onPlaybackLevel?(0)
                self.onPlaybackFinished?(false)
            }
        }
    }

    @discardableResult
    func enqueuePCM16Output(_ incoming: Data) -> Bool {
        guard !incoming.isEmpty, isPlaybackAcceptingInput() else { return false }
        playbackQueue.async { [weak self] in
            guard let self, self.playbackRunning,
                  let playFmt = self.playbackFloatFormat else { return }

            // 奇数字节跨包拼接 + 非对齐安全读取，杜绝 bindMemory Fatal Trap 与相位错位白噪
            var pcmData: Data
            if let carry = self.pcmCarryByte {
                pcmData = Data(capacity: incoming.count + 1)
                pcmData.append(carry)
                pcmData.append(incoming)
                self.pcmCarryByte = nil
            } else {
                pcmData = incoming
            }
            if pcmData.count % 2 == 1 {
                self.pcmCarryByte = pcmData.removeLast()
            }
            let frameCount = pcmData.count / 2
            guard frameCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: playFmt, frameCapacity: AVAudioFrameCount(frameCount)),
                  let floatChannel = buffer.floatChannelData?[0] else {
                return
            }
            buffer.frameLength = AVAudioFrameCount(frameCount)
            var rawSumSq: Float = 0
            pcmData.withUnsafeBytes { rawBuf in
                for i in 0..<frameCount {
                    let rawSample = rawBuf.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    let v = Float(Int16(littleEndian: rawSample)) / 32768.0
                    floatChannel[i] = v
                    rawSumSq += v * v
                }
            }
            let rawRms = sqrtf(rawSumSq / Float(max(1, frameCount)))

            // 自适应下行响度补偿 + 平滑斜坡 + tanhf 软限幅：
            // 补偿 iOS VPIO 通话通道自带的 -10~-15 dB 硬件压幅与单声道进混音器 -3 dB 衰减，
            // 且在进入 AVAudioPlayerNode 前完成处理，使 VPIO 硬件 AEC 仍拿到线性无削波参考流
            let targetGain: Float
            if self.playbackIsBuiltInSpeaker {
                if rawRms > 0.003 {
                    targetGain = max(1.5, min(3.6, 0.24 / rawRms))
                } else {
                    targetGain = min(self.playbackCurrentGain, 2.2)
                }
            } else {
                if rawRms > 0.003 {
                    targetGain = max(1.0, min(2.0, 0.16 / rawRms))
                } else {
                    targetGain = min(self.playbackCurrentGain, 1.35)
                }
            }
            let prevGain = self.playbackCurrentGain
            let gainAlpha: Float = (targetGain < prevGain) ? 0.45 : 0.20
            let nextGain = prevGain + (targetGain - prevGain) * gainAlpha
            self.playbackCurrentGain = nextGain

            let step = (nextGain - prevGain) / Float(max(1, frameCount))
            var boostedSumSq: Float = 0
            for i in 0..<frameCount {
                let g = prevGain + step * Float(i)
                let v = floatChannel[i] * g
                let out: Float
                if v > 0.78 {
                    out = 0.78 + 0.16 * tanhf((v - 0.78) / 0.16)
                } else if v < -0.78 {
                    out = -0.78 + 0.16 * tanhf((v + 0.78) / 0.16)
                } else {
                    out = v
                }
                floatChannel[i] = out
                boostedSumSq += out * out
            }
            let rms = sqrtf(boostedSumSq / Float(max(1, frameCount)))
            let normLevel = min(1.0, max(0.0, rms * 3.8))
            // 首包一入队即激活回声保护窗（消除 40ms 预缓冲缝隙导致首字回声泄漏）；真正播报期间由 scheduleOneBufferLocked 按实时播音进度刷新 RMS
            self.setAssistantPlaybackActive(true)
            if !self.hasStartedTurnPlayback {
                self.updateAssistantPlaybackRawRMS(rms)
            }

            // 首包 40ms 抖动预缓冲，消除弱网开声噼啪与状态闪烁
            if !self.hasStartedTurnPlayback {
                self.prebufferQueue.append((buffer, normLevel))
                self.prebufferedFrames += frameCount
                if self.prebufferedFrames >= self.prebufferThresholdFrames || self.turnAudioStreamDone {
                    self.flushPrebufferLocked()
                }
            } else {
                self.scheduleOneBufferLocked(buffer, rms: normLevel)
            }
        }
        return true
    }

    func interruptPlayback() {
        // 用户主动打断时采用 150ms 短尾窗，立即释放麦克风供用户继续说话
        setAssistantPlaybackActive(false, tailDuration: 0.15)
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.playbackGeneration &+= 1
            self.scheduledBuffers = 0
            self.pcmCarryByte = nil
            self.prebufferQueue.removeAll(keepingCapacity: true)
            self.prebufferedFrames = 0
            self.hasStartedTurnPlayback = false
            self.turnAudioStreamDone = false
            if let player = self.playbackPlayerNode {
                player.stop()
                player.reset()
                if self.playbackRunning && (self.playbackEngine?.isRunning == true) {
                    player.play()
                }
            }
            self.playbackSpeakerGate?.setAssistantSpeaking(false)
            self.onPlaybackLevel?(0)
        }
    }

    func stop(deactivateSession: Bool = true, completion: (() -> Void)? = nil) {
        setPlaybackAcceptingInput(false)
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.cancelScheduledRestartsLocked()
            self.startGeneration &+= 1
            self.isInterrupted = false
            self.removeAllObservers()
            self.stopEngineLocked(deactivateSession: deactivateSession)
            self.speakerGate?.onAsyncWakeup = nil
            self.speakerGate?.resetSession()
            self.speakerGate = nil
            self.onMicChunk = nil
            self.onMicLevel = nil
            self.onRouteStateChanged = nil
            self.onAudioError = nil
            self.resetMusicEchoGateLocked(releaseDuck: true)
            self.onMusicEchoProbeDuck = nil
            self.bgMusicPlaying = false
            self.bgMusicEffectiveVolume = 0
            self.bgMusicOnOpenAir = false
            self.bgMusicLeakRMSWindow.removeAll(keepingCapacity: false)
            self.bgMusicLeakFloorRMS = 0.008
            self.routeTarget = .auto
            self.suppressA2DPForReceiver = false
            self.isExternalSpeakerPlayback = false
            self.isCurrentRunA2DPMediaRoute = false
            self.isCurrentRunVPIOActive = false
            self.isSystemRoutePickerOpen = false
            self.lastConfiguredHardwareSampleRate = 0
            self.playbackQueue.sync {
                self.playbackSpeakerGate = nil
                self.onPlaybackLevel = nil
                self.onPlaybackFinished = nil
            }
            completion?()
        }
    }

    func waitForIdle() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                cont.resume()
            }
        }
    }

    private func cancelScheduledRestartsLocked() {
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        vpioWatchdogWorkItem?.cancel()
        vpioWatchdogWorkItem = nil
        speakerRouteVerifyWorkItem?.cancel()
        speakerRouteVerifyWorkItem = nil
    }

    private func scheduleCoalescedRestartLocked(after delay: TimeInterval) {
        pendingRestartWorkItem?.cancel()
        startGeneration &+= 1
        let targetGen = startGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isInterrupted else { return }
            self.pendingRestartWorkItem = nil
            self.startEngineLocked(gen: targetGen)
        }
        pendingRestartWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func flushPrebufferLocked() {
        guard !prebufferQueue.isEmpty else { return }
        guard playbackRunning else {
            prebufferQueue.removeAll(keepingCapacity: true)
            prebufferedFrames = 0
            hasStartedTurnPlayback = false
            setAssistantPlaybackActive(false)
            playbackSpeakerGate?.setAssistantSpeaking(false)
            onPlaybackLevel?(0)
            onPlaybackFinished?(true)
            return
        }
        hasStartedTurnPlayback = true
        let items = prebufferQueue
        prebufferQueue.removeAll(keepingCapacity: true)
        prebufferedFrames = 0
        for item in items {
            scheduleOneBufferLocked(item.buffer, rms: item.rms)
        }
        if turnAudioStreamDone && scheduledBuffers == 0 {
            hasStartedTurnPlayback = false
            setAssistantPlaybackActive(false)
            playbackSpeakerGate?.setAssistantSpeaking(false)
            onPlaybackLevel?(0)
            onPlaybackFinished?(false)
        }
    }

    private func scheduleOneBufferLocked(_ buffer: AVAudioPCMBuffer, rms: Float) {
        guard playbackRunning, let eng = playbackEngine, let player = playbackPlayerNode else { return }
        if !eng.isRunning {
            do {
                try eng.start()
            } catch {
                return
            }
        }
        guard eng.isRunning else { return }
        if !player.isPlaying {
            player.play()
        }

        let gen = playbackGeneration
        let playRawRMS = rms / 3.8
        if scheduledBuffers == 0 {
            updateAssistantPlaybackRawRMS(playRawRMS)
            emitPlaybackLevelThrottled(rms)
        }
        scheduledBuffers += 1
        // 同步向声纹门禁反馈当前扬声器电平并标记播报中（音频线程直接同步，零 MainActor 延迟）
        setAssistantPlaybackActive(true)
        playbackSpeakerGate?.setAssistantSpeaking(true)
        playbackSpeakerGate?.setPlaybackLevel(rms)
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.playbackQueue.async {
                guard self.playbackGeneration == gen else { return }
                self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                if self.scheduledBuffers == 0 {
                    if self.turnAudioStreamDone && self.prebufferQueue.isEmpty {
                        self.hasStartedTurnPlayback = false
                        self.setAssistantPlaybackActive(false)
                        self.playbackSpeakerGate?.setAssistantSpeaking(false)
                        self.onPlaybackLevel?(0)
                        self.onPlaybackFinished?(false)
                    } else if !self.prebufferQueue.isEmpty {
                        self.flushPrebufferLocked()
                    } else {
                        self.updateAssistantPlaybackRawRMS(0.02)
                        self.playbackSpeakerGate?.setPlaybackLevel(0.04)
                        self.onPlaybackLevel?(0.06)
                    }
                } else {
                    self.updateAssistantPlaybackRawRMS(playRawRMS)
                    self.playbackSpeakerGate?.setPlaybackLevel(rms)
                    self.emitPlaybackLevelThrottled(rms)
                }
            }
        }
    }

    private func emitPlaybackLevelThrottled(_ rms: Float) {
        let now = CACurrentMediaTime()
        if now - lastLevelEmitTime >= 0.04 {
            lastLevelEmitTime = now
            onPlaybackLevel?(rms)
        }
    }

    private static func isExternalPortType(_ portType: AVAudioSession.Port) -> Bool {
        switch portType {
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones, .headsetMic, .usbAudio, .carAudio, .airPlay:
            return true
        default:
            return false
        }
    }

    private static func isA2DPMediaOutputPort(_ portType: AVAudioSession.Port) -> Bool {
        portType == .bluetoothA2DP || portType == .carAudio || portType == .airPlay
    }

    private static func isCarLikeBluetoothName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let hints = [
            "car", "carplay", "handsfree", "hands-free", "mycar", "bt-audio", "btaudio", "multimedia", "sync", "mylink", "uconnect", "idrive", "mbux", "mmi",
            "bmw", "tesla", "byd", "audi", "benz", "mercedes", "honda", "toyota", "vw", "volkswagen", "nio", "xpeng", "lixiang", "geely", "zeekr", "aito", "chery", "changan", "haval", "ford", "mazda", "nissan", "hyundai", "kia", "volvo", "lexus", "buick", "cadillac", "xiaomi", "su7", "deepal", "avatr", "voyah", "leapmotor", "hongqi",
            "车载", "汽车", "车机", "中控", "比亚迪", "蔚来", "小鹏", "理想", "问界", "智界", "享界", "吉利", "极氪", "领克", "大众", "奔驰", "宝马", "奥迪", "本田", "丰田", "长安", "奇瑞", "哈弗", "深蓝", "阿维塔", "零跑", "红旗", "别克", "小米汽车"
        ]
        return hints.contains { lower.contains($0) }
    }

    private static func classifyExternalPort(_ portType: AVAudioSession.Port, name: String) -> (kind: LiveAudioOutputKind, displayName: String, subtitle: String, icon: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch portType {
        case .bluetoothHFP, .bluetoothLE:
            let display = trimmed.isEmpty ? "蓝牙耳机" : trimmed
            let car = isCarLikeBluetoothName(display)
            return (.bluetooth, display, car ? "车载蓝牙通话" : "蓝牙通话", car ? "car.fill" : "airpodspro")
        case .bluetoothA2DP:
            let display = trimmed.isEmpty ? "蓝牙音频" : trimmed
            let car = isCarLikeBluetoothName(display)
            return (.bluetooth, display, car ? "车载蓝牙音频" : "蓝牙音频输出", car ? "car.fill" : "hifispeaker.fill")
        case .carAudio:
            let display = trimmed.isEmpty ? "车载音频" : trimmed
            return (.carAudio, display, "车载音频", "car.fill")
        case .headphones, .headsetMic:
            let display = trimmed.isEmpty ? "有线耳机" : trimmed
            return (.headphones, display, "有线耳机", "headphones")
        case .usbAudio:
            let display = trimmed.isEmpty ? "USB 音频" : trimmed
            return (.usb, display, "USB 外接音频", "cable.connector")
        case .airPlay:
            let display = trimmed.isEmpty ? "AirPlay" : trimmed
            return (.airPlay, display, "隔空播放输出", "airplayaudio")
        default:
            let display = trimmed.isEmpty ? "外接音频" : trimmed
            return (.bluetooth, display, "外接音频", "headphones")
        }
    }

    private func externalInputsLocked(session: AVAudioSession) -> [AVAudioSessionPortDescription] {
        (session.availableInputs ?? []).filter { Self.isExternalPortType($0.portType) }
    }

    private func primaryExternalOutputLocked(session: AVAudioSession) -> AVAudioSessionPortDescription? {
        session.currentRoute.outputs.first(where: { Self.isExternalPortType($0.portType) })
    }

    private func buildRouteSnapshotLocked(session: AVAudioSession) -> LiveAudioRouteSnapshot {
        let extInputs = externalInputsLocked(session: session)
        let currentOutputs = session.currentRoute.outputs
        var options: [LiveAudioRouteOption] = []
        var seenUIDs = Set<String>()
        var seenNames = Set<String>()

        // 1. 优先列出所有支持双向/输入的外接设备（蓝牙耳机 HFP / 车载蓝牙 / 有线麦 / USB）
        for inp in extInputs {
            guard !seenUIDs.contains(inp.uid) else { continue }
            seenUIDs.insert(inp.uid)
            let info = Self.classifyExternalPort(inp.portType, name: inp.portName)
            let normName = info.displayName.lowercased()
            seenNames.insert(normName)
            options.append(LiveAudioRouteOption(
                id: inp.uid,
                kind: info.kind,
                name: info.displayName,
                subtitle: info.subtitle,
                systemImage: info.icon,
                inputPortUID: inp.uid,
                isOutputOnlyExternal: false
            ))
        }

        // 2. 补充当前输出路由中的纯输出外设（A2DP 音箱 / AirPlay / 无麦有线耳机等），去重避免同一蓝牙设备重复显示
        for out in currentOutputs where Self.isExternalPortType(out.portType) {
            let info = Self.classifyExternalPort(out.portType, name: out.portName)
            let normName = info.displayName.lowercased()
            let alreadyMatchedByInput = seenUIDs.contains(out.uid)
                || seenNames.contains(normName)
                || (out.portType == .headphones && extInputs.contains(where: { $0.portType == .headsetMic }))
                || ((out.portType == .bluetoothHFP || out.portType == .bluetoothA2DP || out.portType == .bluetoothLE)
                    && extInputs.contains(where: {
                        ($0.portType == .bluetoothHFP || $0.portType == .bluetoothLE)
                        && $0.portName.caseInsensitiveCompare(out.portName) == .orderedSame
                    }))
            if !alreadyMatchedByInput {
                let optID = "output:\(out.portType.rawValue):\(out.uid)"
                options.append(LiveAudioRouteOption(
                    id: optID,
                    kind: info.kind,
                    name: info.displayName,
                    subtitle: info.subtitle,
                    systemImage: info.icon,
                    inputPortUID: nil,
                    isOutputOnlyExternal: true
                ))
            }
        }

        // 2.5 若存在蓝牙 HFP 设备但当前尚未走 A2DP 立体声，补充一键「车载 / 蓝牙立体声 (A2DP)」入口，解决车机在蓝牙音乐模式拒接 HFP 的问题
        let hasBluetoothInput = extInputs.contains { $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE }
        let hasA2DPOption = options.contains { $0.isOutputOnlyExternal && ($0.kind == .bluetooth || $0.kind == .carAudio) }
        if hasBluetoothInput && !hasA2DPOption {
            options.append(LiveAudioRouteOption(
                id: "a2dp:car-stereo",
                kind: .carAudio,
                name: "蓝牙 / 车载立体声 (A2DP)",
                subtitle: "车机音响播放 · 手机麦克风收音",
                systemImage: "car.fill",
                inputPortUID: nil,
                isOutputOnlyExternal: true
            ))
        }

        // 3. 始终提供内置扬声器，iPhone 额外提供本机听筒
        options.append(.builtInSpeaker)
        if hasEarpiece {
            options.append(.builtInReceiver)
        }

        // 4. 按真实 currentRoute.outputs 判定当前激活设备
        let activeRoute: LiveAudioRouteOption = {
            if let extOut = primaryExternalOutputLocked(session: session) {
                if let matched = options.first(where: {
                    $0.isExternal && (
                        $0.inputPortUID == extOut.uid
                        || $0.id == "output:\(extOut.portType.rawValue):\(extOut.uid)"
                        || (!extOut.portName.isEmpty && $0.name.caseInsensitiveCompare(extOut.portName) == .orderedSame)
                        || (extOut.portType == .headphones && $0.kind == .headphones)
                    )
                }) {
                    return matched
                }
                let info = Self.classifyExternalPort(extOut.portType, name: extOut.portName)
                return LiveAudioRouteOption(
                    id: "output:\(extOut.portType.rawValue):\(extOut.uid)",
                    kind: info.kind,
                    name: info.displayName,
                    subtitle: info.subtitle,
                    systemImage: info.icon,
                    inputPortUID: nil,
                    isOutputOnlyExternal: true
                )
            }
            if let firstOut = currentOutputs.first {
                if firstOut.portType == .builtInSpeaker {
                    return .builtInSpeaker
                }
                if firstOut.portType == .builtInReceiver && hasEarpiece {
                    return .builtInReceiver
                }
            }
            return (preferSpeaker || !hasEarpiece) ? .builtInSpeaker : .builtInReceiver
        }()

        let isOpenAir = activeRoute.kind == .speaker
            || activeRoute.kind == .carAudio
            || activeRoute.kind == .airPlay
            || activeRoute.isOutputOnlyExternal
            || currentOutputs.contains { Self.isA2DPMediaOutputPort($0.portType) }
        return LiveAudioRouteSnapshot(
            activeRoute: activeRoute,
            availableRoutes: options,
            externalRouteName: activeRoute.isExternal ? activeRoute.name : nil,
            isBuiltInSpeaker: activeRoute.kind == .speaker,
            isOpenAirPlayback: isOpenAir
        )
    }

    private func emitRouteSnapshotLocked(session: AVAudioSession) {
        let snapshot = buildRouteSnapshotLocked(session: session)
        let speakerHandsFree = snapshot.isBuiltInSpeaker
        let extA2DPOutput = session.currentRoute.outputs.contains { Self.isA2DPMediaOutputPort($0.portType) }
        isUsingBuiltInSpeaker = speakerHandsFree
        isExternalSpeakerPlayback = extA2DPOutput
        playbackQueue.async { [weak self] in
            self?.playbackIsBuiltInSpeaker = speakerHandsFree
            self?.playbackCurrentGain = speakerHandsFree ? 2.4 : (extA2DPOutput ? 1.15 : 1.35)
        }
        onRouteStateChanged?(snapshot)
    }

    /// 按路由角色应用兼容的 AVAudioSession 类别与模式：
    /// - `.a2dpMedia`：必须使用 `mode: .default` + `.allowBluetoothA2DP`（不含 `.allowBluetooth` HFP），否则 iOS 在 `.voiceChat`/`.videoChat` 下会禁用 A2DP 并将车载蓝牙退回手机扬声器
    /// - `.pickerDiscovery`：使用 `mode: .default` 同时开放 A2DP + AirPlay + HFP，用于启动探测及系统路由选择器
    private func applyAudioSessionCategoryLocked(
        session: AVAudioSession,
        profile: SessionRouteProfile
    ) throws {
        let mode: AVAudioSession.Mode
        let candidates: [AVAudioSession.CategoryOptions]

        switch profile {
        case .a2dpMedia:
            // 车载蓝牙 A2DP 无硬件 VPIO AEC：不传 .mixWithOthers，获取独占音频焦点暂避外部音乐 App 外放（挂断后自动恢复）；
            // 同进程内置 MusicPlayerManager 共用同一 AVAudioSession，不受影响且受端侧回声门控保护。
            mode = .default
            candidates = [
                [.allowBluetoothA2DP, .allowAirPlay],
                [.allowBluetoothA2DP]
            ]
        case .pickerDiscovery:
            mode = .default
            candidates = [
                [.allowBluetoothA2DP, .allowAirPlay, .allowBluetooth, .defaultToSpeaker],
                [.allowBluetoothA2DP, .allowBluetooth, .defaultToSpeaker]
            ]
        case .hfpVoice:
            // 耳机/蓝牙双向麦无扬声器串麦：允许与外部音乐混音并适度压低
            mode = .voiceChat
            candidates = [
                [.allowBluetooth, .mixWithOthers, .duckOthers],
                [.allowBluetooth]
            ]
        case .builtInSpeaker:
            // 内置扬声器公放：不传 .mixWithOthers，获取独占音频焦点暂避外部音乐 App 扬声器外放（杜绝无 AEC 参考流的外部公放音乐回流麦克风）；
            // 同进程内置 MusicPlayerManager 仍可按需低音量共存，并配合 VPIO AEC + 端侧音乐回声门控消除回声。
            mode = .videoChat
            candidates = [
                [.allowBluetooth, .defaultToSpeaker],
                [.defaultToSpeaker]
            ]
        case .builtInReceiver:
            // 听筒贴耳通话无扬声器外放串麦
            mode = .voiceChat
            candidates = [
                [.allowBluetooth, .mixWithOthers, .duckOthers],
                [.allowBluetooth]
            ]
        }

        var lastError: Error?
        for opts in candidates {
            do {
                try session.setCategory(.playAndRecord, mode: mode, options: opts)
                return
            } catch {
                lastError = error
            }
        }
        if let lastError {
            throw lastError
        }
    }

    /// 配置内置麦克风指向性（外放免提优先前置心形远场麦，听筒优先底部近场全向麦）：
    /// - 仅当存在外接输入设备且用户显式切回本机扬声器/听筒时，才 pin `setPreferredInput(builtInMic)` 摆脱蓝牙 HFP 占线；
    /// - 未连接外接输入时保持 `setPreferredInput(nil)`，避免阻挡后续蓝牙耳机自动接入或系统控制中心切换。
    private func configureBuiltInMicDataSourceLocked(session: AVAudioSession, isHandsFree: Bool, pinBuiltInInput: Bool) {
        if session.maximumInputNumberOfChannels >= 1 {
            try? session.setPreferredInputNumberOfChannels(1)
        }
        guard let builtInMic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else {
            if !pinBuiltInInput {
                try? session.setPreferredInput(nil)
            }
            return
        }
        if pinBuiltInInput {
            try? session.setPreferredInput(builtInMic)
        } else {
            try? session.setPreferredInput(nil)
        }
        guard let sources = builtInMic.dataSources, !sources.isEmpty else { return }
        let preferredOrientation: AVAudioSession.Orientation = isHandsFree ? .front : .bottom
        let fallbackOrientation: AVAudioSession.Orientation = isHandsFree ? .bottom : .front
        let chosen = sources.first(where: { $0.orientation == preferredOrientation })
            ?? sources.first(where: { $0.orientation == fallbackOrientation })
            ?? sources.first
        if let chosen {
            if let patterns = chosen.supportedPolarPatterns {
                if isHandsFree, patterns.contains(.cardioid) {
                    try? chosen.setPreferredPolarPattern(.cardioid)
                } else if !isHandsFree, patterns.contains(.omnidirectional) {
                    try? chosen.setPreferredPolarPattern(.omnidirectional)
                }
            }
            try? builtInMic.setPreferredDataSource(chosen)
        }
    }

    private func resolveEffectiveTargetLocked(session: AVAudioSession) -> PreferredRouteTarget {
        switch routeTarget {
        case .speaker:
            return .speaker
        case .receiver:
            return hasEarpiece ? .receiver : .speaker
        case .external(let uid, let kind, let name, let preferA2DP):
            let extInputs = externalInputsLocked(session: session)
            let extOut = primaryExternalOutputLocked(session: session)
            let uidAlive = uid.map { u in extInputs.contains(where: { $0.uid == u }) } ?? false
            let outputAlive = (extOut != nil)
            if preferA2DP || uidAlive || outputAlive || !extInputs.isEmpty {
                return .external(
                    uid: uidAlive ? uid : extInputs.first?.uid,
                    kind: kind,
                    name: name,
                    preferA2DP: preferA2DP
                )
            }
            // 目标外设已物理断开，安全回落至自动策略
            routeTarget = .auto
            return (preferSpeaker || !hasEarpiece) ? .speaker : .receiver
        case .auto:
            if let extOut = primaryExternalOutputLocked(session: session) {
                let info = Self.classifyExternalPort(extOut.portType, name: extOut.portName)
                let isA2DP = Self.isA2DPMediaOutputPort(extOut.portType)
                let matchedInput = externalInputsLocked(session: session).first(where: {
                    $0.uid == extOut.uid || (!extOut.portName.isEmpty && $0.portName.caseInsensitiveCompare(extOut.portName) == .orderedSame)
                })
                return .external(
                    uid: isA2DP ? nil : matchedInput?.uid,
                    kind: info.kind,
                    name: info.displayName,
                    preferA2DP: isA2DP || Self.isCarLikeBluetoothName(info.displayName)
                )
            }
            if let extIn = externalInputsLocked(session: session).first {
                let info = Self.classifyExternalPort(extIn.portType, name: extIn.portName)
                return .external(
                    uid: extIn.uid,
                    kind: info.kind,
                    name: info.displayName,
                    preferA2DP: Self.isCarLikeBluetoothName(info.displayName)
                )
            }
            return (preferSpeaker || !hasEarpiece) ? .speaker : .receiver
        }
    }

    private func startEngineLocked(gen: Int) {
        guard gen == startGeneration, !isInterrupted else { return }
        isConfiguringEngine = true
        defer { isConfiguringEngine = false }

        stopEngineLocked(deactivateSession: false)
        do {
            let session = AVAudioSession.sharedInstance()
            let preExistingOut = primaryExternalOutputLocked(session: session)
            let preExistingWasA2DP = preExistingOut.map { Self.isA2DPMediaOutputPort($0.portType) } ?? false

            var usingA2DPMedia = false
            var finalIsExternal = false
            var finalSpeakerHandsFree = false

            if isSystemRoutePickerOpen {
                // 系统路由选择器打开期间：切至 .default + A2DP/AirPlay/HFP 全开放且关闭 VPIO，确保车载蓝牙可顺畅切入
                try applyAudioSessionCategoryLocked(session: session, profile: .pickerDiscovery)
                try? session.setPreferredSampleRate(48000)
                try? session.setPreferredIOBufferDuration(0.02)
                try session.setActive(true, options: .notifyOthersOnDeactivation)
                try? session.overrideOutputAudioPort(.none)
                try? session.setPreferredInput(nil)
                usingA2DPMedia = true
                finalIsExternal = (primaryExternalOutputLocked(session: session) != nil)
                finalSpeakerHandsFree = !finalIsExternal && (preferSpeaker || !hasEarpiece)
            } else {
                switch routeTarget {
                case .auto:
                    // 第一步：以 .default + A2DP/AirPlay/HFP 全开放模式激活会话并探测真实已连接外设（绝不先用 .videoChat 屏蔽车载 A2DP）
                    try applyAudioSessionCategoryLocked(session: session, profile: .pickerDiscovery)
                    try? session.setPreferredSampleRate(48000)
                    try? session.setPreferredIOBufferDuration(0.02)
                    try session.setActive(true, options: .notifyOthersOnDeactivation)
                    try? session.overrideOutputAudioPort(.none)
                    try? session.setPreferredInput(nil)

                    let probedOut = primaryExternalOutputLocked(session: session)
                    if let out = probedOut, Self.isA2DPMediaOutputPort(out.portType) {
                        // 已连接车载蓝牙 / 蓝牙音箱 A2DP / CarAudio / AirPlay：切纯净 A2DP 媒体模式（去 .allowBluetooth），锁死立体声车载输出 + 手机麦
                        try? applyAudioSessionCategoryLocked(session: session, profile: .a2dpMedia)
                        try? session.overrideOutputAudioPort(.none)
                        try? session.setPreferredInput(nil)
                        usingA2DPMedia = true
                        finalIsExternal = true
                    } else if let out = probedOut, (out.portType == .bluetoothHFP || out.portType == .bluetoothLE) {
                        let wantsCarA2DP = preExistingWasA2DP || Self.isCarLikeBluetoothName(out.portName)
                        if wantsCarA2DP {
                            // 车载蓝牙优先试探 A2DP 立体声（车机常规停留在蓝牙音乐模式，不会切黑屏通话界面，也不会静音）
                            try? applyAudioSessionCategoryLocked(session: session, profile: .a2dpMedia)
                            try? session.overrideOutputAudioPort(.none)
                            try? session.setPreferredInput(nil)
                            if let a2dpOut = primaryExternalOutputLocked(session: session), Self.isA2DPMediaOutputPort(a2dpOut.portType) {
                                usingA2DPMedia = true
                                finalIsExternal = true
                            } else {
                                try? applyAudioSessionCategoryLocked(session: session, profile: .hfpVoice)
                                try? session.overrideOutputAudioPort(.none)
                                try? session.setPreferredInput(nil)
                                finalIsExternal = (primaryExternalOutputLocked(session: session) != nil)
                            }
                        } else {
                            // 普通蓝牙耳机（如 AirPods）：走标准 HFP 双向麦，若 HFP 激活失败则自动降级 A2DP
                            try? applyAudioSessionCategoryLocked(session: session, profile: .hfpVoice)
                            try? session.overrideOutputAudioPort(.none)
                            try? session.setPreferredInput(nil)
                            if primaryExternalOutputLocked(session: session) != nil {
                                finalIsExternal = true
                            } else {
                                try? applyAudioSessionCategoryLocked(session: session, profile: .a2dpMedia)
                                try? session.overrideOutputAudioPort(.none)
                                try? session.setPreferredInput(nil)
                                if primaryExternalOutputLocked(session: session) != nil {
                                    usingA2DPMedia = true
                                    finalIsExternal = true
                                }
                            }
                        }
                    } else if probedOut != nil {
                        // 有线耳机 / USB 音频
                        try? applyAudioSessionCategoryLocked(session: session, profile: .hfpVoice)
                        try? session.overrideOutputAudioPort(.none)
                        try? session.setPreferredInput(nil)
                        finalIsExternal = true
                    } else {
                        // 关键兜底：当同时带 .allowBluetooth 与 .defaultToSpeaker 时，部分双模车机拒接 HFP 会直接落到扬声器而跳过 A2DP；
                        // 去掉 .allowBluetooth 与 .defaultToSpeaker 再试探一次纯 A2DP 路由
                        try? applyAudioSessionCategoryLocked(session: session, profile: .a2dpMedia)
                        try? session.overrideOutputAudioPort(.none)
                        try? session.setPreferredInput(nil)
                        if primaryExternalOutputLocked(session: session) != nil {
                            usingA2DPMedia = true
                            finalIsExternal = true
                        } else {
                            // 确实未连接任何外接音频，落回本机扬声器 / 听筒
                            let wantSpeaker = preferSpeaker || !hasEarpiece
                            let hasExtIn = !externalInputsLocked(session: session).isEmpty
                            try? applyAudioSessionCategoryLocked(session: session, profile: wantSpeaker ? .builtInSpeaker : .builtInReceiver)
                            if wantSpeaker {
                                try? session.overrideOutputAudioPort(.speaker)
                                configureBuiltInMicDataSourceLocked(session: session, isHandsFree: true, pinBuiltInInput: hasExtIn)
                                finalSpeakerHandsFree = true
                            } else {
                                try? session.overrideOutputAudioPort(.none)
                                configureBuiltInMicDataSourceLocked(session: session, isHandsFree: false, pinBuiltInInput: hasExtIn)
                            }
                        }
                    }

                case .external(let uid, let kind, _, let preferA2DP):
                    let tryA2DPFirst = preferA2DP || uid == nil || kind == .carAudio || kind == .airPlay
                    if tryA2DPFirst {
                        try applyAudioSessionCategoryLocked(session: session, profile: .a2dpMedia)
                        try? session.setPreferredSampleRate(48000)
                        try? session.setPreferredIOBufferDuration(0.02)
                        try session.setActive(true, options: .notifyOthersOnDeactivation)
                        try? session.overrideOutputAudioPort(.none)
                        try? session.setPreferredInput(nil)
                        if primaryExternalOutputLocked(session: session) != nil {
                            usingA2DPMedia = true
                            finalIsExternal = true
                        } else if let targetPort = uid.flatMap({ u in session.availableInputs?.first(where: { $0.uid == u }) })
                                    ?? externalInputsLocked(session: session).first {
                            // 设备不支持 A2DP 时平滑回退 HFP
                            try? applyAudioSessionCategoryLocked(session: session, profile: .hfpVoice)
                            try? session.overrideOutputAudioPort(.none)
                            try? session.setPreferredInput(targetPort)
                            finalIsExternal = (primaryExternalOutputLocked(session: session) != nil)
                        }
                    } else {
                        try applyAudioSessionCategoryLocked(session: session, profile: .hfpVoice)
                        try? session.setPreferredSampleRate(targetSampleRate)
                        try? session.setPreferredIOBufferDuration(0.02)
                        try session.setActive(true, options: .notifyOthersOnDeactivation)
                        try? session.overrideOutputAudioPort(.none)
                        if let uid, let targetPort = session.availableInputs?.first(where: { $0.uid == uid }) {
                            try? session.setPreferredInput(targetPort)
                        } else {
                            try? session.setPreferredInput(nil)
                        }
                        if primaryExternalOutputLocked(session: session) != nil {
                            finalIsExternal = true
                        } else {
                            // HFP 未能成功挂载到车机/蓝牙输出：立即自动切到 A2DP 媒体模式，杜绝退回手机扬声器
                            try? applyAudioSessionCategoryLocked(session: session, profile: .a2dpMedia)
                            try? session.overrideOutputAudioPort(.none)
                            try? session.setPreferredInput(nil)
                            if primaryExternalOutputLocked(session: session) != nil {
                                usingA2DPMedia = true
                                finalIsExternal = true
                            }
                        }
                    }

                    if !finalIsExternal {
                        // 目标外设已彻底断开：自动回落本机扬声器 / 听筒
                        routeTarget = .auto
                        let wantSpeaker = preferSpeaker || !hasEarpiece
                        let hasExtIn = !externalInputsLocked(session: session).isEmpty
                        try? applyAudioSessionCategoryLocked(session: session, profile: wantSpeaker ? .builtInSpeaker : .builtInReceiver)
                        if wantSpeaker {
                            try? session.overrideOutputAudioPort(.speaker)
                            configureBuiltInMicDataSourceLocked(session: session, isHandsFree: true, pinBuiltInInput: hasExtIn)
                            finalSpeakerHandsFree = true
                        } else {
                            try? session.overrideOutputAudioPort(.none)
                            configureBuiltInMicDataSourceLocked(session: session, isHandsFree: false, pinBuiltInInput: hasExtIn)
                        }
                    }

                case .speaker:
                    try applyAudioSessionCategoryLocked(session: session, profile: .builtInSpeaker)
                    try? session.setPreferredSampleRate(48000)
                    try? session.setPreferredIOBufferDuration(0.02)
                    try session.setActive(true, options: .notifyOthersOnDeactivation)
                    let hasExtIn = !externalInputsLocked(session: session).isEmpty
                    try? session.overrideOutputAudioPort(.speaker)
                    configureBuiltInMicDataSourceLocked(session: session, isHandsFree: true, pinBuiltInInput: hasExtIn)
                    finalSpeakerHandsFree = true

                case .receiver:
                    let targetProfile: SessionRouteProfile = hasEarpiece ? .builtInReceiver : .builtInSpeaker
                    try applyAudioSessionCategoryLocked(session: session, profile: targetProfile)
                    try? session.setPreferredSampleRate(48000)
                    try? session.setPreferredIOBufferDuration(0.02)
                    try session.setActive(true, options: .notifyOthersOnDeactivation)
                    let hasExtIn = !externalInputsLocked(session: session).isEmpty
                    if hasEarpiece {
                        try? session.overrideOutputAudioPort(.none)
                        configureBuiltInMicDataSourceLocked(session: session, isHandsFree: false, pinBuiltInInput: hasExtIn)
                    } else {
                        try? session.overrideOutputAudioPort(.speaker)
                        configureBuiltInMicDataSourceLocked(session: session, isHandsFree: true, pinBuiltInInput: hasExtIn)
                        finalSpeakerHandsFree = true
                    }
                }
            }

            if usingA2DPMedia {
                try? session.setPreferredSampleRate(48000)
            } else if finalIsExternal {
                try? session.setPreferredSampleRate(targetSampleRate)
            } else {
                try? session.setPreferredSampleRate(48000)
            }
            try? session.setPreferredIOBufferDuration(0.02)

            Task { @MainActor in
                MusicPlayerManager.shared.notifyVoiceAudioSessionActivated(.realtimeVoice)
            }

            if session.isInputGainSettable {
                try? session.setInputGain(1.0)
            }
            isCurrentRunA2DPMediaRoute = usingA2DPMedia
            emitRouteSnapshotLocked(session: session)
            let hasAnyExternalInput = !externalInputsLocked(session: session).isEmpty
            let actualSpeakerHandsFree = isUsingBuiltInSpeaker && finalSpeakerHandsFree && !usingA2DPMedia && !isSystemRoutePickerOpen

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

            // 每次启动新建干净的 AVAudioEngine，同时在 inputNode 与 outputNode 开启 VPIO 并显式串联 mainMixer -> outputNode，
            // 确保 Apple VoiceProcessingIO 拿到精确的下行扬声器参考流完成硬件回声消除（AEC）
            let eng = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let inputNode = eng.inputNode
            let outputNode = eng.outputNode
            let mainMixer = eng.mainMixerNode
            // 关键：A2DP 车载蓝牙 / AirPlay 媒体模式与系统路由选择器期间禁止开启 VPIO，否则 CoreAudio 会强制把 A2DP 踢回手机扬声器
            let shouldEnableVPIO = useVoiceProcessing && !usingA2DPMedia && !isSystemRoutePickerOpen
            var vpioEnabledThisRun = false
            if shouldEnableVPIO {
                do {
                    try inputNode.setVoiceProcessingEnabled(true)
                    try outputNode.setVoiceProcessingEnabled(true)
                    inputNode.isVoiceProcessingBypassed = false
                    inputNode.isVoiceProcessingAGCEnabled = true
                    if #available(iOS 17.0, *) {
                        // 外放扬声器开启 VPIO 高级其他音频压低（.max），避免系统内其他音轨高声串入麦克风；耳机/听筒保持柔和 .min
                        inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                            enableAdvancedDucking: ObjCBool(actualSpeakerHandsFree),
                            duckingLevel: actualSpeakerHandsFree ? .max : .min
                        )
                    }
                    vpioEnabledThisRun = true
                } catch {
                    useVoiceProcessing = false
                }
            }
            isCurrentRunVPIOActive = vpioEnabledThisRun

            eng.attach(player)
            player.volume = 1.0
            mainMixer.outputVolume = 1.0
            eng.connect(player, to: mainMixer, format: floatFmt)
            eng.connect(mainMixer, to: outputNode, format: nil)

            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                if formatRetryCount < 3 {
                    formatRetryCount += 1
                    scheduleCoalescedRestartLocked(after: 0.25)
                    return
                }
                onAudioError?("麦克风输入格式暂不可用，请检查蓝牙或耳机连接")
                return
            }
            formatRetryCount = 0
            converter = nil
            voiceprint16kFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16000,
                channels: 1,
                interleaved: false
            )
            voiceprintConverter = nil
            micBuffer.removeAll(keepingCapacity: true)
            micRaw16kSamples.removeAll(keepingCapacity: true)
            micRawSumSq = 0
            micRawFrameCount = 0
            tapCallbacksInCurrentRun = 0
            agcNoiseFloorRMS = 0.002
            agcCurrentGain = 1.0
            agcRecentRMSWindow.removeAll(keepingCapacity: true)
            agcWarmupFrames = 0
            agcSpeechHangoverFrames = 0
            hpPrevX = 0
            hpPrevY = 0
            echoGatePreRollChunks.removeAll(keepingCapacity: true)
            echoGateBargeInStreak = 0
            echoGateBargeInUnlocked = false
            resetMusicEchoGateLocked(releaseDuck: true)
            bgMusicLeakRMSWindow.removeAll(keepingCapacity: true)
            bgMusicLeakFloorRMS = 0.008
            musicGateRejectCooldownUntil = 0

            // 使用 format: nil 承接节点真实运行格式，杜绝 VPIO prepare 后通道数/采样率变化导致静音或丢帧
            let tapFrames: AVAudioFrameCount = max(512, AVAudioFrameCount(hwFormat.sampleRate * 0.02))
            inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: nil) { [weak self] buffer, _ in
                guard let monoCopy = Self.extractMonoFloatBuffer(from: buffer) else { return }
                self?.processOwnedCapturedBuffer(monoCopy, gen: gen)
            }

            eng.prepare()
            try eng.start()
            guard eng.isRunning else {
                onAudioError?("音频引擎未能进入运行态")
                return
            }
            // 关键修复：iOS 17/18 上开启双节点 VPIO 并 start() 后，系统可能同步或延迟 100~350ms 将外放输出滑回听筒；
            // 仅当目标确实为扬声器且当前滑落到内置听筒时复检恢复（绝不劫持用户已切走的外接蓝牙/AirPlay/显式听筒路由）
            if actualSpeakerHandsFree {
                let currentOut = session.currentRoute.outputs.first?.portType
                if currentOut == .builtInReceiver {
                    try? session.overrideOutputAudioPort(.speaker)
                    configureBuiltInMicDataSourceLocked(session: session, isHandsFree: true, pinBuiltInInput: hasAnyExternalInput)
                }
            }
            if session.isInputGainSettable {
                try? session.setInputGain(1.0)
            }
            speakerRouteVerifyWorkItem?.cancel()
            if actualSpeakerHandsFree {
                let routeCheck = DispatchWorkItem { [weak self] in
                    guard let self, self.startGeneration == gen, self.isRunning, !self.isInterrupted,
                          self.isUsingBuiltInSpeaker else { return }
                    let s = AVAudioSession.sharedInstance()
                    let stillWantsSpeaker = (self.routeTarget == .speaker)
                        || (self.routeTarget == .auto && self.preferSpeaker && self.primaryExternalOutputLocked(session: s) == nil)
                    guard stillWantsSpeaker else { return }
                    if s.currentRoute.outputs.first?.portType == .builtInReceiver {
                        try? s.overrideOutputAudioPort(.speaker)
                        let hasExtIn = !self.externalInputsLocked(session: s).isEmpty
                        self.configureBuiltInMicDataSourceLocked(session: s, isHandsFree: true, pinBuiltInInput: hasExtIn)
                    }
                    if s.isInputGainSettable {
                        try? s.setInputGain(1.0)
                    }
                    self.emitRouteSnapshotLocked(session: s)
                }
                speakerRouteVerifyWorkItem = routeCheck
                queue.asyncAfter(deadline: .now() + 0.35, execute: routeCheck)
            }
            player.play()
            engine = eng
            playerNode = player
            isRunning = true
            lastConfiguredHardwareSampleRate = hwFormat.sampleRate
            playbackQueue.sync {
                self.playbackEngine = eng
                self.playbackPlayerNode = player
                self.playbackFloatFormat = floatFmt
                self.playbackIsBuiltInSpeaker = actualSpeakerHandsFree
                self.playbackCurrentGain = actualSpeakerHandsFree ? 2.4 : (self.isExternalSpeakerPlayback ? 1.15 : 1.35)
                self.playbackRunning = true
            }
            setPlaybackAcceptingInput(true)
            lastEngineStartTime = CACurrentMediaTime()
            installEngineConfigObserver(for: eng)
            emitRouteSnapshotLocked(session: session)

            // 自愈看门狗：若开启 VoiceProcessingIO 后 2.5s 内零麦克风回调，再平滑降级，避免冷启动略慢误关硬件 AEC
            vpioWatchdogWorkItem?.cancel()
            if vpioEnabledThisRun {
                let watchdog = DispatchWorkItem { [weak self] in
                    guard let self, self.startGeneration == gen, self.isRunning, !self.isInterrupted else { return }
                    if self.tapCallbacksInCurrentRun == 0 && self.isCurrentRunVPIOActive {
                        self.useVoiceProcessing = false
                        self.scheduleCoalescedRestartLocked(after: 0.05)
                    }
                }
                vpioWatchdogWorkItem = watchdog
                queue.asyncAfter(deadline: .now() + 2.5, execute: watchdog)
            }
        } catch {
            if isCurrentRunVPIOActive && useVoiceProcessing {
                // VPIO 启动失败时自动回退至标准音频图
                useVoiceProcessing = false
                scheduleCoalescedRestartLocked(after: 0.1)
                return
            }
            isRunning = false
            onAudioError?("音频引擎启动失败：\(error.localizedDescription)")
        }
    }

    /// 同步从任意通道数 / Float32 或 Int16 采集帧提取干净的 1 声道 Float32 独立拷贝（零竞态、兼容 1/2/4/9 声道 VPIO）
    private static func extractMonoFloatBuffer(from src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(src.frameLength)
        let sr = src.format.sampleRate
        guard frames > 0, sr > 0,
              let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false),
              let dst = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: AVAudioFrameCount(frames)),
              let dstPtr = dst.floatChannelData?[0] else {
            return nil
        }
        dst.frameLength = AVAudioFrameCount(frames)

        let chCount = max(1, Int(src.format.channelCount))
        if let floatChannels = src.floatChannelData {
            if src.format.isInterleaved && chCount > 1 {
                let srcPtr = floatChannels[0]
                for i in 0..<frames {
                    dstPtr[i] = srcPtr[i * chCount]
                }
            } else {
                memcpy(dstPtr, floatChannels[0], frames * MemoryLayout<Float>.size)
            }
            return dst
        }
        if let int16Channels = src.int16ChannelData {
            let srcPtr = int16Channels[0]
            let stride = (src.format.isInterleaved && chCount > 1) ? chCount : 1
            for i in 0..<frames {
                dstPtr[i] = Float(srcPtr[i * stride]) / 32768.0
            }
            return dst
        }
        if let int32Channels = src.int32ChannelData {
            let srcPtr = int32Channels[0]
            let stride = (src.format.isInterleaved && chCount > 1) ? chCount : 1
            let denom: Float = 2147483648.0
            for i in 0..<frames {
                dstPtr[i] = Float(srcPtr[i * stride]) / denom
            }
            return dst
        }
        return nil
    }

    /// 将未施加软件 AGC / 软限幅的干净单声道 Float32 麦克风帧抗混叠降采样至 16kHz，供声纹模型提取特征（与注册信道一致）
    private func appendCleanVoiceprint16kLocked(_ inputBuffer: AVAudioPCMBuffer) {
        let inFrames = Int(inputBuffer.frameLength)
        let sr = inputBuffer.format.sampleRate
        guard inFrames > 0, sr > 0, let inPtr = inputBuffer.floatChannelData?[0] else { return }
        if abs(sr - 16000.0) < 1.0 {
            micRaw16kSamples.append(contentsOf: UnsafeBufferPointer(start: inPtr, count: inFrames))
            return
        }
        guard let vpFmt = voiceprint16kFormat else { return }
        if voiceprintConverter == nil || abs(voiceprintConverter!.inputFormat.sampleRate - sr) > 1.0 {
            voiceprintConverter = AVAudioConverter(from: inputBuffer.format, to: vpFmt)
        }
        guard let conv = voiceprintConverter else { return }
        let outCap = AVAudioFrameCount(ceil(Double(inFrames) * (16000.0 / sr))) + 32
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: vpFmt, frameCapacity: outCap) else { return }
        var consumed = false
        var vpErr: NSError?
        let status = conv.convert(to: outBuf, error: &vpErr) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if status != .error, vpErr == nil, outBuf.frameLength > 0, let outPtr = outBuf.floatChannelData?[0] {
            micRaw16kSamples.append(contentsOf: UnsafeBufferPointer(start: outPtr, count: Int(outBuf.frameLength)))
            if micRaw16kSamples.count > 8000 {
                micRaw16kSamples.removeFirst(micRaw16kSamples.count - 8000)
            }
        }
    }

    private func processOwnedCapturedBuffer(_ inputBuffer: AVAudioPCMBuffer, gen: Int) {
        queue.async { [weak self] in
            guard let self, self.startGeneration == gen, self.isRunning, !self.isInterrupted else { return }
            self.tapCallbacksInCurrentRun &+= 1
            guard !self.isMuted, let targetFmt = self.pcm16Format else { return }

            let inFrames = Int(inputBuffer.frameLength)
            if let inPtr = inputBuffer.floatChannelData?[0], inFrames > 0 {
                // 0) 65Hz 一阶高通/去直流滤波：滤除直流偏置、50/60Hz 电流嗡声、手持低频隆隆声与喷麦风噪，保留完整人声基频
                let sr = Float(max(8000.0, inputBuffer.format.sampleRate))
                let hpCoeff = expf(-2.0 * Float.pi * 65.0 / sr)
                var prevX = self.hpPrevX
                var prevY = self.hpPrevY
                for i in 0..<inFrames {
                    let x = inPtr[i].isFinite ? inPtr[i] : 0
                    let y = x - prevX + hpCoeff * prevY
                    prevX = x
                    prevY = y
                    inPtr[i] = y
                }
                self.hpPrevX = prevX
                self.hpPrevY = prevY
            }

            let voiceprintActiveForFrame = (self.speakerGate?.isEffectivelyEnabled == true)
            let isOpenAirRoute = self.isUsingBuiltInSpeaker || self.isExternalSpeakerPlayback
            let openAirMusicActive = isOpenAirRoute && (self.bgMusicPlaying || AVAudioSession.sharedInstance().isOtherAudioPlaying)
            if voiceprintActiveForFrame || openAirMusicActive {
                // 在高通去低频噪声之后、软件 AGC / tanhf 软限幅之前提取干净抗混叠 16kHz 音频，供声纹识别与背景音乐人声特征初筛共用
                self.appendCleanVoiceprint16kLocked(inputBuffer)
            }

            // 远场自适应软件语音增益 + 轻度底噪扩展降噪 + 语音保持窗 + 逐采样斜坡平滑 + 软限幅：
            if let inPtr = inputBuffer.floatChannelData?[0], inFrames > 0 {
                var rawRMS: Float = 0
                vDSP_rmsqv(inPtr, 1, &rawRMS, vDSP_Length(inFrames))

                self.micRawSumSq += rawRMS * rawRMS * Float(inFrames)
                self.micRawFrameCount += inFrames

                let prevGain = self.agcCurrentGain
                if self.isWithinAssistantPlaybackOrTail() {
                    self.agcRecentRMSWindow.removeAll(keepingCapacity: true)
                    self.agcSpeechHangoverFrames = 0
                    self.agcCurrentGain = self.agcCurrentGain * 0.4 + 1.0 * 0.6
                } else if openAirMusicActive && !voiceprintActiveForFrame && self.musicGateState != .open {
                    // 关键修复：公放背景音乐期间且尚未确认真人开口时，禁止软件 AGC 把硬件 AEC 残留的微弱背景乐放大 8x (+18 dB) 导致云端误识别“嗯”
                    self.agcRecentRMSWindow.removeAll(keepingCapacity: true)
                    self.agcSpeechHangoverFrames = 0
                    self.agcCurrentGain = self.agcCurrentGain * 0.4 + 1.0 * 0.6
                } else if self.agcWarmupFrames == 0 && rawRMS < 1e-5 {
                    // 忽略 VPIO 硬件启振初期的数字全零静音帧，避免底噪估计被钉死在 0.0003 导致开局冲刷放大
                    self.agcCurrentGain = self.agcCurrentGain * 0.5 + 1.0 * 0.5
                } else {
                    self.agcWarmupFrames += 1
                    self.agcRecentRMSWindow.append(rawRMS)
                    if self.agcRecentRMSWindow.count > self.agcRMSWindowCapacity {
                        self.agcRecentRMSWindow.removeFirst(self.agcRecentRMSWindow.count - self.agcRMSWindowCapacity)
                    }

                    var isStationaryNoise = false
                    if self.agcWarmupFrames <= 4 {
                        let sortedWarmup = self.agcRecentRMSWindow.sorted()
                        let p25 = sortedWarmup[max(0, (sortedWarmup.count * 25) / 100)]
                        self.agcNoiseFloorRMS = max(0.0003, min(0.015, p25))
                    } else if rawRMS < self.agcNoiseFloorRMS {
                        self.agcNoiseFloorRMS = self.agcNoiseFloorRMS * 0.85 + rawRMS * 0.15
                    } else if rawRMS < self.agcNoiseFloorRMS * 1.60 {
                        self.agcNoiseFloorRMS = self.agcNoiseFloorRMS * 0.99 + rawRMS * 0.01
                    }

                    if self.agcRecentRMSWindow.count >= 32 {
                        let sorted = self.agcRecentRMSWindow.sorted()
                        let p15 = sorted[max(0, (sorted.count * 15) / 100)]
                        let p25 = sorted[max(0, (sorted.count * 25) / 100)]
                        let p85 = sorted[min(sorted.count - 1, (sorted.count * 85) / 100)]
                        // 仅严格平坦的环境稳态底噪才触发底噪追踪，绝不把柔和/远场人声误判为底噪而关闭增益
                        if p85 <= (p15 * 1.25 + 0.0008) && p25 < 0.015 {
                            isStationaryNoise = true
                            if p25 > self.agcNoiseFloorRMS {
                                self.agcNoiseFloorRMS = self.agcNoiseFloorRMS * 0.85 + p25 * 0.15
                            }
                        }
                    }
                    self.agcNoiseFloorRMS = max(0.0003, min(0.015, self.agcNoiseFloorRMS))

                    let baseTriggerRMS = max(0.0010, self.agcNoiseFloorRMS * 1.40 + 0.0003)
                    let speechTriggerRMS = openAirMusicActive
                        ? max(0.018, self.bgMusicLeakFloorRMS * 1.75, baseTriggerRMS)
                        : baseTriggerRMS
                    let targetGain: Float
                    if self.agcWarmupFrames <= 4 {
                        targetGain = 1.0
                    } else if !isStationaryNoise && rawRMS >= speechTriggerRMS {
                        // 命中有效人声：公放音乐共存时温和限幅（<=2.5x）防抽吸放大音乐残留；常规环境最大 8.0x (+18 dB)
                        self.agcSpeechHangoverFrames = openAirMusicActive ? 5 : 9
                        let maxCap: Float = openAirMusicActive ? 2.5 : 8.0
                        let maxAllowedGain = max(1.5, min(maxCap, 0.10 / max(self.agcNoiseFloorRMS, 0.0015)))
                        let desired = 0.16 / max(rawRMS, 0.0012)
                        targetGain = max(1.0, min(maxAllowedGain, desired))
                    } else if self.agcSpeechHangoverFrames > 0 {
                        // 词间短停顿保持窗：平滑保持增益，避免吞掉辅音尾音与频繁起伏
                        self.agcSpeechHangoverFrames -= 1
                        targetGain = max(1.0, self.agcCurrentGain * 0.92)
                    } else if rawRMS < self.agcNoiseFloorRMS * 1.25 || isStationaryNoise {
                        // 纯静默环境底噪段：温和扩展降噪至 0.40x（-8 dB），提升人声信噪比并减少误唤醒
                        targetGain = 0.40
                    } else {
                        targetGain = 1.0
                    }
                    // 快攻慢放（Attack 0.70 / Release 0.14）：开口首音节 20~35ms 内即拉升至目标响度
                    let alpha: Float = (targetGain > self.agcCurrentGain) ? 0.70 : 0.14
                    self.agcCurrentGain += (targetGain - self.agcCurrentGain) * alpha
                }

                let nextGain = self.agcCurrentGain
                if abs(prevGain - 1.0) > 0.005 || abs(nextGain - 1.0) > 0.005 {
                    let step = (nextGain - prevGain) / Float(max(1, inFrames))
                    for i in 0..<inFrames {
                        let g = prevGain + step * Float(i)
                        let v = inPtr[i] * g
                        if v > 0.84 {
                            inPtr[i] = 0.84 + 0.14 * tanhf((v - 0.84) / 0.14)
                        } else if v < -0.84 {
                            inPtr[i] = -0.84 + 0.14 * tanhf((v + 0.84) / 0.14)
                        } else {
                            inPtr[i] = v
                        }
                    }
                }
            }

            // 按实时采集帧的真实采样率按需构建/更新转换器，绝不静默丢帧
            if self.converter == nil || abs(self.converter!.inputFormat.sampleRate - inputBuffer.format.sampleRate) > 1.0 {
                self.converter = AVAudioConverter(from: inputBuffer.format, to: targetFmt)
            }
            guard let conv = self.converter else { return }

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
                let clean16kChunk = self.micRaw16kSamples
                self.micRaw16kSamples.removeAll(keepingCapacity: true)
                let rawChunkRMS: Float? = self.micRawFrameCount > 0
                    ? sqrtf(self.micRawSumSq / Float(self.micRawFrameCount))
                    : nil
                self.micRawSumSq = 0
                self.micRawFrameCount = 0

                let echoState = self.playbackEchoState()
                let voiceprintOn = (self.speakerGate?.isEffectivelyEnabled == true)
                let curRaw = rawChunkRMS ?? rms
                if (self.isUsingBuiltInSpeaker || self.isExternalSpeakerPlayback) && echoState.inWindow {
                    if self.musicGateState != .idle {
                        self.resetMusicEchoGateLocked(releaseDuck: true)
                    }
                    if !self.isCurrentRunVPIOActive && !self.isExternalSpeakerPlayback {
                        // 内置扬声器硬件 VPIO 降级不可用时，外放播报 + 450ms 尾窗期间严格静默上行，杜绝无 AEC 自激复读
                        self.echoGatePreRollChunks.removeAll(keepingCapacity: true)
                        self.echoGateBargeInStreak = 0
                        self.echoGateBargeInUnlocked = false
                        return
                    }
                    if !voiceprintOn {
                        // 关闭声纹门禁时的外放 / 车载音响回声门控：
                        // 播报及 450ms 房间/车厢余音期间屏蔽残余扬声器回声，保留自然开口打断（>=150ms）
                        let bargeInThresh = self.isExternalSpeakerPlayback
                            ? max(0.08, echoState.playbackRMS * 0.72)
                            : max(0.065, echoState.playbackRMS * 0.60)
                        let requiredStreak = self.isExternalSpeakerPlayback ? 6 : 5
                        if !self.echoGateBargeInUnlocked {
                            if curRaw >= bargeInThresh {
                                self.echoGateBargeInStreak += 1
                                self.echoGatePreRollChunks.append(chunk)
                                if self.echoGatePreRollChunks.count > 6 {
                                    self.echoGatePreRollChunks.removeFirst(self.echoGatePreRollChunks.count - 6)
                                }
                                if self.echoGateBargeInStreak >= requiredStreak {
                                    self.echoGateBargeInUnlocked = true
                                    self.recordSentMicPeakRawRMS(curRaw)
                                    let burst = self.echoGatePreRollChunks
                                    self.echoGatePreRollChunks.removeAll(keepingCapacity: true)
                                    for outChunk in burst {
                                        self.onMicChunk?(outChunk, normLevel)
                                    }
                                }
                                return
                            } else {
                                self.echoGateBargeInStreak = 0
                                self.echoGatePreRollChunks.append(chunk)
                                if self.echoGatePreRollChunks.count > 4 {
                                    self.echoGatePreRollChunks.removeFirst(self.echoGatePreRollChunks.count - 4)
                                }
                                return
                            }
                        }
                    }
                } else {
                    if !self.echoGatePreRollChunks.isEmpty {
                        self.echoGatePreRollChunks.removeAll(keepingCapacity: true)
                    }
                    self.echoGateBargeInStreak = 0
                    self.echoGateBargeInUnlocked = false
                }

                // 声纹门禁开启且处于公放音乐环境时，同步维护背景音乐 75 分位漏音基线供软件 AGC 门槛参考
                if openAirMusicActive && voiceprintOn && !echoState.inWindow && curRaw > 1e-4 {
                    self.bgMusicLeakRMSWindow.append(curRaw)
                    if self.bgMusicLeakRMSWindow.count > self.bgMusicLeakWindowCapacity {
                        self.bgMusicLeakRMSWindow.removeFirst(self.bgMusicLeakRMSWindow.count - self.bgMusicLeakWindowCapacity)
                    }
                    if self.bgMusicLeakRMSWindow.count >= 12 {
                        let sorted = self.bgMusicLeakRMSWindow.sorted()
                        let p75 = sorted[min(sorted.count - 1, (sorted.count * 75) / 100)]
                        let clampedFloor = max(0.004, min(0.12, p75))
                        let alpha: Float = clampedFloor > self.bgMusicLeakFloorRMS ? 0.22 : 0.10
                        self.bgMusicLeakFloorRMS = self.bgMusicLeakFloorRMS * (1.0 - alpha) + clampedFloor * alpha
                    }
                }

                // 公放背景音乐回声抑制门控 + Duck-Probe 压音证伪（未开声纹门禁时独立拦阻扬声器音乐回声，杜绝识别成“嗯”）：
                if openAirMusicActive && !voiceprintOn && !echoState.inWindow {
                    let now = CACurrentMediaTime()
                    let isSpeechLike = clean16kChunk.isEmpty || KaldiFbankExtractor.isSpeechLike16k(clean16kChunk)
                    switch self.musicGateState {
                    case .idle:
                        // 在空闲监听态持续用 75 分位追踪扬声器音乐漏音基线
                        if curRaw > 1e-4 {
                            self.bgMusicLeakRMSWindow.append(curRaw)
                            if self.bgMusicLeakRMSWindow.count > self.bgMusicLeakWindowCapacity {
                                self.bgMusicLeakRMSWindow.removeFirst(self.bgMusicLeakRMSWindow.count - self.bgMusicLeakWindowCapacity)
                            }
                            if self.bgMusicLeakRMSWindow.count >= 12 {
                                let sorted = self.bgMusicLeakRMSWindow.sorted()
                                let p75 = sorted[min(sorted.count - 1, (sorted.count * 75) / 100)]
                                let clampedFloor = max(0.004, min(0.12, p75))
                                let alpha: Float = clampedFloor > self.bgMusicLeakFloorRMS ? 0.22 : 0.10
                                self.bgMusicLeakFloorRMS = self.bgMusicLeakFloorRMS * (1.0 - alpha) + clampedFloor * alpha
                            }
                        }

                        let leakMult: Float = self.isCurrentRunVPIOActive ? 1.85 : 2.30
                        let volFloor: Float = self.bgMusicEffectiveVolume * (self.isCurrentRunVPIOActive ? 0.14 : 0.28)
                        let cooldownMult: Float = (now < self.musicGateRejectCooldownUntil) ? 1.35 : 1.0
                        let onsetThresh = max(
                            self.isCurrentRunVPIOActive ? 0.024 : 0.045,
                            self.bgMusicLeakFloorRMS * leakMult + 0.006,
                            volFloor
                        ) * cooldownMult

                        if curRaw >= onsetThresh && isSpeechLike {
                            self.musicGateState = .probing
                            self.musicGateProbeFrames = 1
                            self.musicGateProbePostDuckHits = 0
                            self.musicGateProbePeakRMS = curRaw
                            self.musicGateSilenceFrames = 0
                            self.musicGatePreRoll.append(chunk)
                            if self.musicGatePreRoll.count > 10 {
                                self.musicGatePreRoll.removeFirst(self.musicGatePreRoll.count - 10)
                            }
                            if !self.bgMusicProbeDuckActive {
                                self.bgMusicProbeDuckActive = true
                                let cb = self.onMusicEchoProbeDuck
                                DispatchQueue.main.async { cb?(true) }
                            }
                            self.onMicLevel?(normLevel * 0.35)
                        } else {
                            self.musicGatePreRoll.append(chunk)
                            if self.musicGatePreRoll.count > 6 {
                                self.musicGatePreRoll.removeFirst(self.musicGatePreRoll.count - 6)
                            }
                            self.onMicLevel?(0)
                        }
                        return

                    case .probing:
                        // Duck-Probe 证伪窗口（~150ms）：音乐在第 1 帧已压低至 0.005（-46 dB）；
                        // 第 3~5 帧（越过扬声器~60ms 声学延迟后）若声音骤降即证明是音乐回声，零字节上传；若能量坚挺即确认真人开口并补发 pre-roll！
                        self.musicGateProbeFrames += 1
                        if curRaw > self.musicGateProbePeakRMS {
                            self.musicGateProbePeakRMS = curRaw
                        }
                        self.musicGatePreRoll.append(chunk)
                        if self.musicGatePreRoll.count > 10 {
                            self.musicGatePreRoll.removeFirst(self.musicGatePreRoll.count - 10)
                        }
                        // 内置播放器可控压音（Duck-Probe）：压音后音乐归零，人声只需高于安静态门槛即可确认；
                        // 若为外部音乐 App（不可控音量），则要求持续高于公放漏音基线的显著倍率
                        let postDuckConfirmThresh: Float = self.bgMusicPlaying
                            ? (self.isCurrentRunVPIOActive ? 0.015 : 0.026)
                            : max(self.isCurrentRunVPIOActive ? 0.028 : 0.050, self.bgMusicLeakFloorRMS * 2.0 + 0.006)
                        if self.musicGateProbeFrames >= 3 && curRaw >= postDuckConfirmThresh && isSpeechLike {
                            self.musicGateProbePostDuckHits += 1
                        }
                        if self.musicGateProbePostDuckHits >= 2 {
                            self.musicGateState = .open
                            self.musicGateSilenceFrames = 0
                            self.recordSentMicPeakRawRMS(max(curRaw, self.musicGateProbePeakRMS))
                            let burst = self.musicGatePreRoll
                            self.musicGatePreRoll.removeAll(keepingCapacity: true)
                            self.onMicLevel?(normLevel)
                            for outChunk in burst {
                                self.onMicChunk?(outChunk, normLevel)
                            }
                            return
                        }
                        if self.musicGateProbeFrames >= 5 {
                            // 证伪为扬声器音乐回声：抬高漏音基线与 1.5s 冷却门槛，彻底丢弃缓冲不发给云端
                            self.bgMusicLeakFloorRMS = min(0.12, max(self.bgMusicLeakFloorRMS, self.musicGateProbePeakRMS * 0.85))
                            self.musicGateRejectCooldownUntil = now + 1.5
                            self.resetMusicEchoGateLocked(releaseDuck: true)
                            self.onMicLevel?(0)
                        }
                        return

                    case .open:
                        // 用户已确认开口（音乐维持 0.005 深压）：持续透传，尾静音满 450ms（15 帧）后关闭门控并恢复音乐
                        let sustainThresh: Float = self.isCurrentRunVPIOActive ? 0.009 : 0.016
                        if curRaw >= sustainThresh {
                            self.musicGateSilenceFrames = 0
                            self.recordSentMicPeakRawRMS(curRaw)
                        } else {
                            self.musicGateSilenceFrames += 1
                        }
                        self.onMicLevel?(normLevel)
                        self.onMicChunk?(chunk, normLevel)
                        if self.musicGateSilenceFrames >= 15 {
                            self.resetMusicEchoGateLocked(releaseDuck: true)
                        }
                        return
                    }
                } else if !openAirMusicActive && (self.musicGateState != .idle || self.bgMusicProbeDuckActive) {
                    self.resetMusicEchoGateLocked(releaseDuck: true)
                }

                // 声纹待验期间同样实时反馈麦克风能量给语音球 UI，避免用户开口时界面无动静误以为未收到声音
                self.onMicLevel?(normLevel)

                if let gate = self.speakerGate {
                    // 端侧声纹门禁：能量门控使用未施加软件 AGC 的 rawChunkRMS，特征提取使用前置抗混叠干净 16kHz 音频
                    let passedChunks = gate.processChunk(
                        chunk,
                        sampleRate: self.targetSampleRate,
                        normLevel: normLevel,
                        rawRMS: rawChunkRMS,
                        cleanSamples16k: clean16kChunk.isEmpty ? nil : clean16kChunk
                    )
                    if !passedChunks.isEmpty {
                        self.recordSentMicPeakRawRMS(curRaw)
                    }
                    for outChunk in passedChunks {
                        self.onMicChunk?(outChunk, normLevel)
                    }
                } else {
                    self.recordSentMicPeakRawRMS(curRaw)
                    self.onMicChunk?(chunk, normLevel)
                }
            }
        }
    }

    /// 在音频引擎停止/重启或系统来电/Siri中断时统一复位播报态、声纹门禁与音量电平，彻底杜绝 phase 永久卡 .speaking 与门禁锁死在 0.055
    private func resetPlaybackOnStopOrInterruptLocked(clearEngineRefs: Bool, notifyPlaybackFinished: Bool) {
        setPlaybackAcceptingInput(false)
        let wasActive = setAssistantPlaybackActive(false)
        playbackQueue.sync {
            let hadActivePlayback = wasActive
                || self.hasStartedTurnPlayback
                || self.scheduledBuffers > 0
                || !self.prebufferQueue.isEmpty
            self.playbackRunning = false
            self.playbackGeneration &+= 1
            self.scheduledBuffers = 0
            self.pcmCarryByte = nil
            self.prebufferQueue.removeAll(keepingCapacity: !clearEngineRefs)
            self.prebufferedFrames = 0
            self.hasStartedTurnPlayback = false
            self.turnAudioStreamDone = false
            if let player = self.playbackPlayerNode {
                player.stop()
                player.reset()
            }
            if clearEngineRefs {
                self.playbackPlayerNode = nil
                self.playbackEngine = nil
                self.playbackFloatFormat = nil
            }
            self.playbackSpeakerGate?.setAssistantSpeaking(false)
            if hadActivePlayback {
                self.onPlaybackLevel?(0)
                if notifyPlaybackFinished {
                    self.onPlaybackFinished?(true)
                }
            }
        }
    }

    private func stopEngineLocked(deactivateSession: Bool) {
        isRunning = false
        vpioWatchdogWorkItem?.cancel()
        vpioWatchdogWorkItem = nil
        speakerRouteVerifyWorkItem?.cancel()
        speakerRouteVerifyWorkItem = nil
        if let o = configChangeObserver {
            NotificationCenter.default.removeObserver(o)
            configChangeObserver = nil
        }
        resetPlaybackOnStopOrInterruptLocked(clearEngineRefs: true, notifyPlaybackFinished: !deactivateSession)
        micBuffer.removeAll(keepingCapacity: false)
        micRaw16kSamples.removeAll(keepingCapacity: false)
        micRawSumSq = 0
        micRawFrameCount = 0
        agcRecentRMSWindow.removeAll(keepingCapacity: false)
        agcWarmupFrames = 0
        agcSpeechHangoverFrames = 0
        agcCurrentGain = 1.0
        hpPrevX = 0
        hpPrevY = 0
        resetMusicEchoGateLocked(releaseDuck: true)
        converter = nil
        voiceprintConverter = nil

        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            if eng.isRunning {
                eng.stop()
            }
        }
        playerNode = nil
        engine = nil

        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredInput(nil)
        try? session.overrideOutputAudioPort(.none)
        if deactivateSession {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func installEngineConfigObserver(for eng: AVAudioEngine) {
        if let o = configChangeObserver {
            NotificationCenter.default.removeObserver(o)
            configChangeObserver = nil
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                // 仅忽略启动瞬间(0.35s)与引擎仍在运行时的配置通知；设备切换导致引擎真正停止时合并重启恢复
                guard self.isRunning, !self.isConfiguringEngine, !self.isInterrupted else { return }
                guard self.engine === eng else { return }
                guard CACurrentMediaTime() - self.lastEngineStartTime >= 0.35 else { return }
                guard !eng.isRunning else { return }
                self.scheduleCoalescedRestartLocked(after: 0.2)
            }
        }
    }

    private func installSessionObserversIfNeeded() {
        if routeObserver == nil {
            routeObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self,
                      let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
                self.queue.async {
                    guard self.isRunning, !self.isConfiguringEngine, !self.isInterrupted else { return }
                    let session = AVAudioSession.sharedInstance()
                    let prevBuiltInSpeaker = self.isUsingBuiltInSpeaker

                    switch reason {
                    case .newDeviceAvailable:
                        // 新外设接入（戴上蓝牙耳机/连接车载/插上有线耳机）：立即解除本机路由锁定并跟进新设备
                        self.routeTarget = .auto
                        self.suppressA2DPForReceiver = false
                        if self.primaryExternalOutputLocked(session: session) != nil || !self.externalInputsLocked(session: session).isEmpty {
                            try? session.setPreferredInput(nil)
                            try? session.overrideOutputAudioPort(.none)
                        }
                        self.emitRouteSnapshotLocked(session: session)
                        self.scheduleCoalescedRestartLocked(after: 0.2)

                    case .oldDeviceUnavailable:
                        // 外设断开：回落到用户偏好的本机扬声器/听筒并平滑重启音频引擎
                        self.routeTarget = .auto
                        self.suppressA2DPForReceiver = false
                        self.emitRouteSnapshotLocked(session: session)
                        self.scheduleCoalescedRestartLocked(after: 0.2)

                    case .override, .routeConfigurationChange, .categoryChange:
                        // 尊重用户在控制中心或系统 AVRoutePickerView 中主动切换的输出设备，绝不强行抢回扬声器
                        let snapshot = self.buildRouteSnapshotLocked(session: session)
                        let active = snapshot.activeRoute
                        let withinVPIOStartupBounce = (reason == .categoryChange)
                            && (CACurrentMediaTime() - self.lastEngineStartTime < 0.7)
                            && (self.routeTarget == .speaker || (self.routeTarget == .auto && self.preferSpeaker))

                        if active.isExternal {
                            let isA2DPOut = session.currentRoute.outputs.contains {
                                Self.isA2DPMediaOutputPort($0.portType)
                            }
                            self.routeTarget = .external(
                                uid: isA2DPOut ? nil : active.inputPortUID,
                                kind: active.kind,
                                name: active.name,
                                preferA2DP: isA2DPOut
                            )
                            self.suppressA2DPForReceiver = false
                        } else if active.kind == .speaker {
                            self.routeTarget = .speaker
                            self.preferSpeaker = true
                            self.suppressA2DPForReceiver = false
                        } else if active.kind == .receiver && !withinVPIOStartupBounce {
                            self.routeTarget = .receiver
                            self.preferSpeaker = false
                        }

                        self.emitRouteSnapshotLocked(session: session)
                        if session.isInputGainSettable {
                            try? session.setInputGain(1.0)
                        }

                        // 若切路由导致硬件采样率变化、引擎暂停，或在 A2DP/免提/耳机间切换模式，则按新目标合并重启引擎（不改写用户刚选的设备）
                        let engineStopped = (self.engine?.isRunning == false)
                        let sampleRateShifted = self.lastConfiguredHardwareSampleRate > 0
                            && abs(session.sampleRate - self.lastConfiguredHardwareSampleRate) > 100
                        let nowA2DP = session.currentRoute.outputs.contains { Self.isA2DPMediaOutputPort($0.portType) }
                        let a2dpProfileMismatch = (nowA2DP && !self.isCurrentRunA2DPMediaRoute)
                        let acousticModeChanged = (prevBuiltInSpeaker != self.isUsingBuiltInSpeaker) && !withinVPIOStartupBounce && !(nowA2DP && self.isCurrentRunA2DPMediaRoute)
                        if !self.isSystemRoutePickerOpen && (reason == .override || reason == .routeConfigurationChange) && (engineStopped || sampleRateShifted || acousticModeChanged || a2dpProfileMismatch) {
                            self.scheduleCoalescedRestartLocked(after: 0.18)
                        } else if engineStopped {
                            self.scheduleCoalescedRestartLocked(after: 0.2)
                        }
                        Task { @MainActor in
                            MusicPlayerManager.shared.notifyVoiceAudioSessionActivated(.realtimeVoice)
                        }

                    default:
                        self.emitRouteSnapshotLocked(session: session)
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
                let rawOpts = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: rawOpts)
                self.queue.async {
                    if type == .began {
                        self.cancelScheduledRestartsLocked()
                        self.isInterrupted = true
                        self.resetPlaybackOnStopOrInterruptLocked(clearEngineRefs: false, notifyPlaybackFinished: true)
                        if let eng = self.engine, eng.isRunning {
                            eng.pause()
                        }
                    } else if type == .ended {
                        self.isInterrupted = false
                        if opts.contains(.shouldResume) || self.isRunning {
                            self.scheduleCoalescedRestartLocked(after: 0.3)
                        }
                    }
                }
            }
        }
    }

    private func removeAllObservers() {
        if let o = routeObserver {
            NotificationCenter.default.removeObserver(o)
            routeObserver = nil
        }
        if let o = interruptObserver {
            NotificationCenter.default.removeObserver(o)
            interruptObserver = nil
        }
        if let o = configChangeObserver {
            NotificationCenter.default.removeObserver(o)
            configChangeObserver = nil
        }
    }
}

// MARK: - 实时语音协议分支（自动适配 xAI / OpenAI GA / OpenAI Beta）

private enum RealtimeProtocolFlavor {
    case xaiNested
    case openaiGA
    case openaiBeta
}

// MARK: - 实时语音 Live 管理器（WebSocket 全双工 + 自动重连 + Antigravity Tool Bridge）

@MainActor
final class RealtimeVoiceManager: ObservableObject {
    static let shared = RealtimeVoiceManager()

    private static let configKey = "agy_realtime_voice_config_v1"
    private static let vadMigratedV6103Key = "agy_rt_vad_migrated_v6103"
    private static let vadThresholdMigratedV61014Key = "agy_rt_vad_thresh_migrated_v61014"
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
    @Published var externalAudioRouteName: String? = nil
    @Published var activeAudioRoute: LiveAudioRouteOption = .builtInSpeaker
    @Published var availableAudioRoutes: [LiveAudioRouteOption] = [.builtInSpeaker]
    /// 标识用户刚在通话内主动切换输出设备（短窗保护共存音乐不被误判为耳机拔出而暂停）
    private(set) var isSwitchingAudioRoute: Bool = false
    private var audioRouteSwitchGuardTask: Task<Void, Never>?
    @Published var showCaptions: Bool = true
    @Published var audioLevel: CGFloat = 0
    @Published var captions: [LiveCaptionEntry] = []
    @Published var activeAgentStep: String? = nil
    @Published var pendingAgentDispatch: PendingAgentDispatch? = nil
    @Published var callStartedAt: Date? = nil
    @Published var connectedServerModel: String? = nil
    @Published var boundSessionId: String? = nil
    @Published var boundConversationId: String? = nil
    @Published var boundSessionTitle: String? = nil
    @Published var isPreparingSessionContext: Bool = false
    /// 全屏实时语音界面是否处于展示态（与通话生命周期解耦，支持最小化悬浮续聊）
    @Published var isOverlayPresented: Bool = false
    /// 通话是否处于最小化悬浮态
    @Published var isMinimized: Bool = false
    /// 全局悬浮按钮点击展开信号（由 ChatView 监听并恢复全屏语音页）
    @Published var expandRequestSeq: Int = 0

    /// 当前是否有进行中的实时语音通话（连接、重连、聆听、思考、执行工具、播报均视为活跃）
    var isCallOngoing: Bool {
        phase.isActiveSession
    }

    /// 是否应显示全局悬浮通话按钮
    var shouldShowFloatingButton: Bool {
        isCallOngoing && isMinimized && !isOverlayPresented
    }

    /// 悬浮按钮展示的简洁状态文案
    var floatingStatusLabel: String {
        if pendingAgentDispatch != nil { return "待确认" }
        if isMuted { return "已静音" }
        if isPreparingSessionContext { return "同步中" }
        switch phase {
        case .connecting: return "连接中"
        case .reconnecting: return "重连中"
        case .listening, .userSpeaking: return "通话中"
        case .thinking: return "思考中"
        case .runningAgent: return "执行中"
        case .speaking: return "回复中"
        case .idle, .error: return "通话中"
        }
    }

    // 内部连接与协议状态
    private let audioPipeline = RealtimeAudioPipeline()
    private let transportGuard = RealtimeTransportGuard()
    private var activeOverlayToken: UUID? = nil
    private var wsSession: URLSession?
    private var wsDelegate: RealtimeWSDelegate?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var handshakeFallbackTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var activeToolTasks: [String: Task<Void, Never>] = [:]
    private var activeToolCallIds: [String: String] = [:]
    private var preActiveTaskUserItemIds: Set<String> = []
    private var postActiveTaskUserItemIds: Set<String> = []
    private var userSpokeSinceActiveTaskStarted: Bool = false
    private var lastAutoSteerAt: Date = .distantPast
    private var lastAutoSteerPrompt: String = ""
    private var handledCallIds: Set<String> = []
    private var connectionEpoch: Int = 0
    private var reconnectAttempts: Int = 0
    private var lastHTTPStatusCode: Int? = nil
    private var audioStartedForCurrentConnection = false

    private var isAudioPlaying = false
    private var isResponseInProgress = false
    private var activeResponseId: String? = nil
    private var awaitingCancelAck: Bool = false
    private var pendingCancelResponseId: String? = nil
    private var pendingToolOutputs: [(callId: String?, output: String, stripTools: Bool)] = []
    private var toolsTemporarilyStrippedForTurn2 = false
    private var pendingStopSessionAfterMusicReply = false
    private var userSpokeSincePendingDispatch = false
    private var lastUserTranscriptSincePending: String = ""
    private var hasEverReceivedInputTranscription: Bool = false
    private var recentObservedUserItemIds: [String] = []
    private var prePendingUserItemIds: Set<String> = []
    private var postPendingUserItemIds: Set<String> = []
    private var pendingDispatchExpireTask: Task<Void, Never>? = nil
    private var pendingDispatchVerifyTask: Task<Void, Never>? = nil
    private var pendingVerifyRequest: (pending: PendingAgentDispatch, callId: String, candidatePrompt: String, explicitConfirmedArg: Bool?, epoch: Int)? = nil
    private var cancelResponseFallbackTask: Task<Void, Never>? = nil
    private var activeAssistantCaptionId: UUID? = nil
    private var recentAssistantSpokenTexts: [(text: String, at: Date)] = []
    private var suppressEchoResponseUntil: Date? = nil
    private var lastEchoInterceptNoticeAt: Date = .distantPast
    private var isOpenAirBackgroundMusicActive: Bool = false
    private var lastSyncedServerVADThreshold: Double? = nil
    private var pendingContextSummary: String = ""
    private var sessionUpdateSent = false
    private var protocolFlavor: RealtimeProtocolFlavor = .xaiNested
    private weak var boundAppState: AppState?
    private var lastMicLevelUpdate: CFTimeInterval = 0

    private let httpSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        if let d = UserDefaults.standard.data(forKey: Self.configKey),
           var decoded = try? JSONDecoder().decode(RealtimeVoiceConfig.self, from: d) {
            var needsPersist = false
            // v6.10.3 一次性低延迟迁移：将旧版默认 550ms VAD 自动优化为 300ms（保留用户自定义其他值）
            if !UserDefaults.standard.bool(forKey: Self.vadMigratedV6103Key) {
                UserDefaults.standard.set(true, forKey: Self.vadMigratedV6103Key)
                if decoded.silenceDurationMs == 550 {
                    decoded.silenceDurationMs = 300
                    needsPersist = true
                }
            }
            // v6.10.14 一次性远场灵敏度迁移：将旧版偏严默认 0.72 VAD 阈值下调为 0.45，解决离手机稍远无反应
            if !UserDefaults.standard.bool(forKey: Self.vadThresholdMigratedV61014Key) {
                UserDefaults.standard.set(true, forKey: Self.vadThresholdMigratedV61014Key)
                if decoded.vadThreshold >= 0.68 && decoded.vadThreshold <= 0.75 {
                    decoded.vadThreshold = 0.45
                    needsPersist = true
                }
            }
            if needsPersist, let updated = try? JSONEncoder().encode(decoded) {
                UserDefaults.standard.set(updated, forKey: Self.configKey)
            }
            self.config = decoded
            self.preferSpeaker = decoded.preferSpeaker
            self.showCaptions = decoded.showCaptionsByDefault
        } else {
            UserDefaults.standard.set(true, forKey: Self.vadMigratedV6103Key)
            UserDefaults.standard.set(true, forKey: Self.vadThresholdMigratedV61014Key)
            self.config = RealtimeVoiceConfig()
        }
        let hasEarpiece = UIDevice.current.userInterfaceIdiom != .pad
        self.activeAudioRoute = (self.preferSpeaker || !hasEarpiece) ? .builtInSpeaker : .builtInReceiver
        self.availableAudioRoutes = hasEarpiece ? [.builtInSpeaker, .builtInReceiver] : [.builtInSpeaker]
    }

    var isConfigured: Bool { config.isConfigured }

    func syncRuntimePreferencesFromConfig() {
        preferSpeaker = config.preferSpeaker
        showCaptions = config.showCaptionsByDefault
        if !config.confirmBeforeDispatch {
            clearPendingAgentDispatchState()
        }
        if phase.isActiveSession && sessionUpdateSent {
            audioPipeline.setPreferSpeaker(preferSpeaker)
            audioPipeline.updateSampleRate(config.effectiveSampleRate)
            sendSessionUpdate(flavor: protocolFlavor, epoch: connectionEpoch)
        }
    }

    // MARK: - 动态拉取模型列表 & 连通性探测（P0-6: 杜绝超时死锁，精确捕获 HTTP 错误码）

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

    private static func buildWebSocketRequest(url: URL, model: String, apiKey: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        // P0-5: 仅对 OpenAI 官方旧版 preview 模型附带 OpenAI-Beta: realtime=v1，避免破坏 OpenAI Realtime GA (gpt-realtime)
        if let host = url.host?.lowercased(),
           (host == "api.openai.com" || host.hasSuffix(".openai.com")),
           model.lowercased().contains("preview") {
            req.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }
        return req
    }

    func testConnection(config testCfg: RealtimeVoiceConfig, apiKey testKey: String) async -> (ok: Bool, latencyMs: Int, detail: String) {
        guard let url = testCfg.resolvedWebSocketURL else {
            return (false, 0, "请先填写有效的 Base URL 与模型 ID")
        }
        guard !testCfg.trimmedModel.isEmpty else {
            return (false, 0, "请先选择或输入实时语音模型 ID")
        }
        let req = Self.buildWebSocketRequest(url: url, model: testCfg.trimmedModel, apiKey: testKey)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 12
        let delegate = RealtimeWSDelegate()
        let codeLock = NSLock()
        var capturedHTTPCode: Int? = nil
        delegate.onHTTPStatus = { code in
            codeLock.lock()
            capturedHTTPCode = code
            codeLock.unlock()
        }
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: req)
        let started = Date()
        task.resume()
        defer {
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        // P0-6: 超时任务直接 cancel WebSocket task，彻底避免 TaskGroup 永久死等
        let timeoutJob = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if !Task.isCancelled {
                task.cancel(with: .goingAway, reason: nil)
            }
        }
        defer { timeoutJob.cancel() }

        do {
            let msg = try await withTaskCancellationHandler {
                try await task.receive()
            } onCancel: {
                task.cancel(with: .goingAway, reason: nil)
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
            codeLock.lock()
            let httpCode = capturedHTTPCode
            codeLock.unlock()
            if let code = httpCode {
                return (false, ms, "握手被拒（HTTP \(code)），请检查 API Key、模型名或网关 WebSocket 反代配置")
            }
            if ms >= 9800 {
                return (false, ms, "连接超时（10s 未收到首包事件），请检查网关是否支持 /v1/realtime")
            }
            return (false, ms, "连接失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 启动、重连、应用锁联动与清理

    func startSession(
        appState: AppState,
        context: LiveVoiceSessionContext? = nil,
        overlayToken: UUID? = nil
    ) async {
        stopSession(force: true)
        activeOverlayToken = overlayToken
        isOverlayPresented = true
        isMinimized = false

        guard config.resolvedWebSocketURL != nil, !config.trimmedModel.isEmpty else {
            phase = .error("请先在「语音服务 → 实时语音」中配置接口地址与模型")
            return
        }

        // P1-5: 在权限弹窗 await 之前即推进世代号，避免弹窗期间退出产生僵尸通话
        connectionEpoch &+= 1
        let epoch = connectionEpoch

        // 预先展示目标会话标题并进入连接态，避免载入历史会话上下文期间界面短暂闪现 .idle
        boundAppState = appState
        boundSessionId = context?.sessionId ?? appState.currentSession?.id
        boundConversationId = context?.conversationId ?? appState.conversationId ?? appState.currentSession?.conversationId
        boundSessionTitle = context?.sessionTitle ?? appState.currentSession.map { appState.title(of: $0) }
        phase = .connecting

        // 先停止普通听写/朗读并通知内置音乐播放器按共存/避让策略处理，避免音频会话冲突；同时并行预热声纹 Core ML 与刷新服务端长期记忆（与权限/载入完全重叠）
        SpeechManager.shared.stopSpeaking(deactivateAudioSession: false)
        SpeechManager.shared.cancelRecording()
        MusicPlayerManager.shared.beginVoiceActivity(.realtimeVoice)
        if SpeakerVerificationManager.shared.isEffectivelyActive {
            SpeakerVerificationManager.shared.preloadModelInBackground(priority: .userInitiated)
        }
        let memoryRefreshTask = Task { @MainActor in
            await appState.refreshAgentMemory()
        }

        let micGranted = await requestMicPermission()
        guard connectionEpoch == epoch, !Task.isCancelled else { return }
        guard micGranted else {
            phase = .error("请在系统设置中开启 Antigravity 的麦克风权限")
            MusicPlayerManager.shared.endVoiceActivity(.realtimeVoice)
            return
        }

        // 若从历史会话切入且该会话尚未切换或回放仍在加载，先等待回放就绪，确保上下文与 conversationId 完整
        if let wantedSid = context?.sessionId, !wantedSid.isEmpty, appState.currentSession?.id != wantedSid {
            isPreparingSessionContext = true
            await appState.openSessionById(wantedSid)
            isPreparingSessionContext = false
            guard connectionEpoch == epoch, !Task.isCancelled else { return }
        } else if appState.loadingSession != nil {
            isPreparingSessionContext = true
            await appState.ensureCurrentSessionLoaded(timeoutSeconds: 3.5)
            isPreparingSessionContext = false
            guard connectionEpoch == epoch, !Task.isCancelled else { return }
        }

        boundAppState = appState
        boundSessionId = appState.currentSession?.id ?? context?.sessionId
        boundConversationId = {
            if let c = appState.conversationId, !c.isEmpty { return c }
            if let c = appState.currentSession?.conversationId, !c.isEmpty { return c }
            if let c = context?.conversationId, !c.isEmpty { return c }
            return nil
        }()
        boundSessionTitle = appState.currentSession.map { appState.title(of: $0) } ?? context?.sessionTitle
        pendingContextSummary = buildRecentChatContext(from: appState.items)
        preferSpeaker = config.preferSpeaker
        showCaptions = config.showCaptionsByDefault
        isMuted = false
        audioLevel = 0
        captions = []
        activeAgentStep = nil
        clearPendingAgentDispatchState()
        activeAssistantCaptionId = nil
        handledCallIds.removeAll()
        pendingToolOutputs.removeAll()
        isResponseInProgress = false
        activeResponseId = nil
        awaitingCancelAck = false
        pendingCancelResponseId = nil
        hasEverReceivedInputTranscription = false
        recentObservedUserItemIds.removeAll()
        toolsTemporarilyStrippedForTurn2 = false
        pendingStopSessionAfterMusicReply = false
        connectedServerModel = nil
        reconnectAttempts = 0
        callStartedAt = Date()

        SpeakerVerificationManager.shared.resetRealtimeStats()
        SpeakerVerificationManager.shared.realtimeGate.setAssistantSpeaking(false)

        // 最多等待 1.2s 确保已拉取服务端最新长期记忆与专题笔记，超时则直接复用本地缓存不阻塞建连
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = await memoryRefreshTask.value
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            await group.next()
            group.cancelAll()
        }
        guard connectionEpoch == epoch, !Task.isCancelled else { return }

        openWebSocketConnection(epoch: epoch, isReconnect: false)
    }

    private func openWebSocketConnection(epoch: Int, isReconnect: Bool) {
        guard connectionEpoch == epoch,
              let wsURL = config.resolvedWebSocketURL,
              !config.trimmedModel.isEmpty else { return }

        teardownConnectionOnly(keepAudioRunning: isReconnect)

        sessionUpdateSent = false
        lastHTTPStatusCode = nil
        isResponseInProgress = false
        activeResponseId = nil
        awaitingCancelAck = false
        pendingCancelResponseId = nil
        toolsTemporarilyStrippedForTurn2 = false
        phase = isReconnect ? .reconnecting(attempt: reconnectAttempts) : .connecting
        UIApplication.shared.isIdleTimerDisabled = true

        let req = Self.buildWebSocketRequest(url: wsURL, model: config.trimmedModel, apiKey: apiKey)
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 3600
        cfg.waitsForConnectivity = false

        let delegate = RealtimeWSDelegate()
        delegate.onOpen = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleWebSocketOpened(epoch: epoch)
            }
        }
        delegate.onHTTPStatus = { [weak self] code in
            Task { @MainActor [weak self] in
                guard let self, self.connectionEpoch == epoch else { return }
                self.lastHTTPStatusCode = code
            }
        }

        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: req)
        wsDelegate = delegate
        wsSession = session
        wsTask = task
        transportGuard.reset(epoch: epoch, wsTask: task)
        transportGuard.setMuted(isMuted)
        task.resume()

        // P1-4: 在独立后台任务收包，音频 Base64 解码与播放完全不占 @MainActor
        let guardRef = transportGuard
        let pipelineRef = audioPipeline
        receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled && guardRef.isCurrentEpoch(epoch) {
                do {
                    let message = try await task.receive()
                    guard guardRef.isCurrentEpoch(epoch) else { return }
                    let text: String?
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8)
                    @unknown default: text = nil
                    }
                    guard let text, let data = text.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let type = obj["type"] as? String else {
                        continue
                    }

                    // 音频 Delta 快速通道：直接在后台解码 PCM16 并送入音频引擎；
                    // 仅当音频引擎当前确实接收播放帧时才推进 .speaking 与声纹门禁播报态，杜绝引擎重启/来电中断期间丢包反锁门禁
                    if type == "response.output_audio.delta" || type == "response.audio.delta" {
                        let respId = obj["response_id"] as? String
                        if guardRef.isResponseCancelled(respId) {
                            continue
                        }
                        if let b64 = obj["delta"] as? String,
                           let pcm = Data(base64Encoded: b64), !pcm.isEmpty {
                            let accepted = pipelineRef.enqueuePCM16Output(pcm)
                            if accepted {
                                await MainActor.run { [weak self] in
                                    guard let self, self.connectionEpoch == epoch else { return }
                                    // 声纹门禁的 isAssistantSpeaking 已由 audioPipeline.playbackQueue 精确同步维护，
                                    // 此处仅更新 UI 播报态，杜绝 MainActor 异步滞后把门禁反锁在播报高门槛状态
                                    if !self.isAudioPlaying {
                                        self.isAudioPlaying = true
                                        MusicPlayerManager.shared.setVoiceSpeechDeepDuck(true)
                                    }
                                    if self.activeAgentStep == nil && self.phase != .speaking {
                                        self.phase = .speaking
                                    }
                                }
                            }
                        }
                        continue
                    }

                    await MainActor.run { [weak self] in
                        self?.handleControlEvent(type: type, rawData: data, epoch: epoch)
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.handleConnectionDropped(error: error, epoch: epoch)
                    }
                    return
                }
            }
        }

        // P1-1: 心跳检测失败主动触发断线重连/失败清理
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self, self.connectionEpoch == epoch, let ws = self.wsTask else { return }
                ws.sendPing { [weak self] err in
                    guard let err else { return }
                    Task { @MainActor [weak self] in
                        self?.handleConnectionDropped(error: err, epoch: epoch)
                    }
                }
            }
        }
    }

    private func handleWebSocketOpened(epoch: Int) {
        guard connectionEpoch == epoch else { return }
        reconnectAttempts = 0
        // P2-2: 握手成功后再抢占系统音频，避免 401/断网秒败时误打断用户音乐
        startAudioPipelineIfNeeded(epoch: epoch)

        // P0-5: 1.5s 兜底，防止某些非标准网关不先发 session.created 导致永远不发送 session.update
        handshakeFallbackTask?.cancel()
        handshakeFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.connectionEpoch == epoch, !self.sessionUpdateSent else { return }
            self.sessionUpdateSent = true
            self.protocolFlavor = self.defaultFlavorForCurrentConfig()
            self.sendSessionUpdate(flavor: self.protocolFlavor, epoch: epoch)
            self.transportGuard.setSessionReady(true, epoch: epoch)
            if self.phase == .connecting || { if case .reconnecting = self.phase { return true }; return false }() {
                self.phase = .listening
            }
        }
    }

    private func startAudioPipelineIfNeeded(epoch: Int) {
        guard !audioStartedForCurrentConnection else { return }
        audioStartedForCurrentConnection = true
        let guardRef = transportGuard
        let gate = SpeakerVerificationManager.shared.realtimeGate
        gate.onSpeechCandidateDetected = { active in
            Task { @MainActor in
                MusicPlayerManager.shared.setVoiceSpeechDeepDuck(active)
            }
        }
        let hasEarpiece = UIDevice.current.userInterfaceIdiom != .pad
        MusicPlayerManager.shared.updateVoiceAudioRoute(isBuiltInSpeaker: externalAudioRouteName == nil && (preferSpeaker || !hasEarpiece))
        audioPipeline.start(
            sampleRate: config.effectiveSampleRate,
            preferSpeaker: preferSpeaker,
            hasEarpiece: hasEarpiece,
            speakerGate: gate,
            onMicChunk: { [weak self] pcmData, _ in
                // P1-4: 麦克风 Base64 编码与 WS 发送完全在音频串行队列完成，零 MainActor 阻塞
                if let ws = guardRef.currentTaskForMicSend(epoch: epoch) {
                    let b64 = pcmData.base64EncodedString()
                    let payload = #"{"type":"input_audio_buffer.append","audio":"\#(b64)"}"#
                    ws.send(.string(payload)) { [weak self] err in
                        guard let err else { return }
                        Task { @MainActor [weak self] in
                            self?.handleConnectionDropped(error: err, epoch: epoch)
                        }
                    }
                }
            },
            onMicLevel: { [weak self] rms in
                // 节流推送麦克风音量到主线程驱动语音球（即使声纹门禁待验中也能即时响应）
                let now = CACurrentMediaTime()
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    guard now - self.lastMicLevelUpdate >= 0.04 else { return }
                    self.lastMicLevelUpdate = now
                    if self.phase == .listening || self.phase == .userSpeaking {
                        self.audioLevel = CGFloat(rms)
                    }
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
            onPlaybackFinished: { [weak self] forcedReset in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    let wasPlaying = self.isAudioPlaying || self.phase == .speaking
                    self.isAudioPlaying = false
                    if wasPlaying {
                        self.audioLevel = 0
                    }
                    if self.activeAgentStep == nil && self.phase == .speaking && (forcedReset || !self.isResponseInProgress) {
                        self.phase = .listening
                    }
                    if !self.isAudioPlaying && self.phase != .userSpeaking {
                        MusicPlayerManager.shared.setVoiceSpeechDeepDuck(false)
                    }
                    if self.pendingStopSessionAfterMusicReply && !self.isResponseInProgress {
                        self.pendingStopSessionAfterMusicReply = false
                        self.stopSession(force: true)
                    }
                }
            },
            onRouteStateChanged: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    self.applyRouteSnapshot(snapshot)
                }
            },
            onAudioError: { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == epoch else { return }
                    self.failSession(message: msg)
                }
            },
            onMusicEchoProbeDuck: { active in
                Task { @MainActor in
                    MusicPlayerManager.shared.setVoiceMusicEchoProbeDuck(active)
                }
            }
        )
    }

    /// 接收 MusicPlayerManager 同步的共存播放状态，实时驱动音频管线的公放音乐回声门控与服务端 VAD 阈值校准
    func updateBackgroundMusicPlaybackState(playing: Bool, effectiveVolume: Float, onOpenAirSpeaker: Bool) {
        let openAirMusic = playing && onOpenAirSpeaker
        audioPipeline.setBackgroundMusicState(
            playing: playing,
            effectiveVolume: effectiveVolume,
            onOpenAirSpeaker: onOpenAirSpeaker
        )
        let changed = (isOpenAirBackgroundMusicActive != openAirMusic)
        isOpenAirBackgroundMusicActive = openAirMusic
        guard changed, phase.isActiveSession, sessionUpdateSent else { return }
        let targetVAD = effectiveServerVADThreshold()
        if let last = lastSyncedServerVADThreshold, abs(last - targetVAD) < 0.01 {
            return
        }
        sendSessionUpdate(flavor: protocolFlavor, epoch: connectionEpoch)
    }

    private func effectiveServerVADThreshold() -> Double {
        if isOpenAirBackgroundMusicActive {
            return max(config.vadThreshold, 0.58)
        }
        return config.vadThreshold
    }

    private func handleConnectionDropped(error: Error, epoch: Int) {
        guard connectionEpoch == epoch else { return }
        // 鉴权/路由明确错误（400/401/403/404）不重试，直接给出明确诊断
        if let code = lastHTTPStatusCode, (400..<500).contains(code) {
            failSession(message: "实时语音握手失败（HTTP \(code)），请检查 API Key、模型 ID 或网关 WebSocket 配置")
            return
        }
        // 已成功建连过且网络瞬断：最多自动指数退避重连 2 次
        if audioStartedForCurrentConnection && reconnectAttempts < 2 {
            reconnectAttempts += 1
            let attempt = reconnectAttempts
            let delaySec: UInt64 = attempt == 1 ? 1 : 3
            teardownConnectionOnly(keepAudioRunning: true)
            phase = .reconnecting(attempt: attempt)
            appendCaption(role: .system, text: "网络波动，正在第 \(attempt) 次重连…")
            reconnectTask?.cancel()
            reconnectTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delaySec * 1_000_000_000)
                guard let self, self.connectionEpoch == epoch, !Task.isCancelled else { return }
                self.openWebSocketConnection(epoch: epoch, isReconnect: true)
            }
            return
        }
        failSession(message: "实时语音连接中断：\(error.localizedDescription)")
    }

    /// 将当前进行中的全屏实时语音界面最小化为全局悬浮按钮，保持 WebSocket 与 AVAudioSession 零中断
    func minimizeToFloating() {
        guard isCallOngoing else {
            isMinimized = false
            isOverlayPresented = false
            return
        }
        isMinimized = true
        isOverlayPresented = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// 从任意页面的全局悬浮按钮恢复/展开全屏实时语音界面
    func requestExpandOverlay() {
        guard isCallOngoing else {
            isMinimized = false
            return
        }
        isMinimized = false
        expandRequestSeq &+= 1
    }

    /// 标记全屏语音页已呈现（接管当前覆盖层归属令牌，恢复常亮）
    func markOverlayPresented(token: UUID) {
        activeOverlayToken = token
        isOverlayPresented = true
        isMinimized = false
        if isCallOngoing {
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }

    /// 全屏语音页消失回调：仅在非最小化态且令牌匹配时终止通话，最小化切换页面绝不销毁会话
    func markOverlayDisappeared(token: UUID) {
        if activeOverlayToken == token {
            isOverlayPresented = false
        }
        if isMinimized && isCallOngoing {
            UIApplication.shared.isIdleTimerDisabled = false
            return
        }
        stopSession(ifMatching: token)
    }

    /// P1-1: 统一失败收口——完整取消所有任务、释放 URLSession、递增世代号，防止迟到回调覆盖错误态
    private func failSession(message: String) {
        let wasHidden = !isOverlayPresented
        let appStateRef = boundAppState
        isMinimized = false
        connectionEpoch &+= 1
        transportGuard.invalidate(epoch: connectionEpoch)
        teardownAllTasksAndAudio()
        phase = .error(message)
        if wasHidden {
            appStateRef?.showToast(message)
        }
    }

    /// 挂断通话并等待底层音频队列彻底停止引擎与释放 AVAudioSession（供语音设置页挂断后无缝切换录音/试听，杜绝竞态）
    func stopSessionAndAwaitAudioTeardown(force: Bool = true) async {
        stopSession(force: force)
        await audioPipeline.waitForIdle()
    }

    func stopSession(ifMatching token: UUID? = nil, force: Bool = false) {
        // 防止旧弹窗滞后的 onDisappear 误杀刚刚重新打开的新实时语音连接
        if !force, let token, let active = activeOverlayToken, token != active {
            return
        }
        activeOverlayToken = nil
        isOverlayPresented = false
        isMinimized = false
        isPreparingSessionContext = false
        connectionEpoch &+= 1
        transportGuard.invalidate(epoch: connectionEpoch)
        teardownAllTasksAndAudio()
        boundAppState = nil
        boundSessionId = nil
        boundConversationId = nil
        boundSessionTitle = nil
        callStartedAt = nil
        externalAudioRouteName = nil
        activeAudioRoute = (preferSpeaker || UIDevice.current.userInterfaceIdiom == .pad) ? .builtInSpeaker : .builtInReceiver
        availableAudioRoutes = UIDevice.current.userInterfaceIdiom == .pad ? [.builtInSpeaker] : [.builtInSpeaker, .builtInReceiver]
        audioRouteSwitchGuardTask?.cancel()
        audioRouteSwitchGuardTask = nil
        isSwitchingAudioRoute = false
        phase = .idle
    }

    /// P0-7: 开启应用锁进入后台时立即安全收口，杜绝锁屏后台持续录音或静默触发 Agent 命令
    func handleAppEnteredBackground(isAppLockEnabled: Bool) {
        guard phase.isActiveSession else { return }
        if isAppLockEnabled {
            stopSession()
        }
    }

    private func teardownConnectionOnly(keepAudioRunning: Bool) {
        handshakeFallbackTask?.cancel()
        handshakeFallbackTask = nil
        cancelResponseFallbackTask?.cancel()
        cancelResponseFallbackTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil

        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        wsSession?.invalidateAndCancel()
        wsSession = nil
        wsDelegate = nil
        if !keepAudioRunning {
            let stoppedEpoch = connectionEpoch
            audioStartedForCurrentConnection = false
            // 若音乐正在共存混音中，跳过 setActive(false) 避免音频咔哒卡顿；等引擎彻底停稳后再通知音乐恢复高音质 .playback 或自动续播
            let shouldDeactivate = !MusicPlayerManager.shared.isPlaying
            audioPipeline.stop(deactivateSession: shouldDeactivate) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.connectionEpoch == stoppedEpoch, !self.isCallOngoing else { return }
                    MusicPlayerManager.shared.endVoiceActivity(.realtimeVoice)
                }
            }
        }
    }

    private func teardownAllTasksAndAudio() {
        teardownConnectionOnly(keepAudioRunning: false)
        for (_, t) in activeToolTasks {
            t.cancel()
        }
        activeToolTasks.removeAll()
        activeToolCallIds.removeAll()
        preActiveTaskUserItemIds.removeAll()
        postActiveTaskUserItemIds.removeAll()
        userSpokeSinceActiveTaskStarted = false
        lastAutoSteerAt = .distantPast
        lastAutoSteerPrompt = ""
        handledCallIds.removeAll()
        pendingToolOutputs.removeAll()
        UIApplication.shared.isIdleTimerDisabled = false

        isAudioPlaying = false
        SpeakerVerificationManager.shared.realtimeGate.setAssistantSpeaking(false)
        SpeakerVerificationManager.shared.realtimeGate.onSpeechCandidateDetected = nil
        SpeakerVerificationManager.shared.realtimeGate.setBackgroundMusicCoexistence(active: false, onBuiltInSpeaker: false)
        MusicPlayerManager.shared.setVoiceMusicEchoProbeDuck(false)
        MusicPlayerManager.shared.setVoiceSpeechDeepDuck(false)
        isOpenAirBackgroundMusicActive = false
        lastSyncedServerVADThreshold = nil
        isResponseInProgress = false
        activeResponseId = nil
        awaitingCancelAck = false
        pendingCancelResponseId = nil
        hasEverReceivedInputTranscription = false
        recentObservedUserItemIds.removeAll()
        toolsTemporarilyStrippedForTurn2 = false
        pendingStopSessionAfterMusicReply = false
        audioLevel = 0
        activeAgentStep = nil
        clearPendingAgentDispatchState(closeOrphanedCall: false)
        activeAssistantCaptionId = nil
        recentAssistantSpokenTexts.removeAll()
        suppressEchoResponseUntil = nil
        lastEchoInterceptNoticeAt = .distantPast
        sessionUpdateSent = false
    }

    func toggleMute() {
        isMuted.toggle()
        transportGuard.setMuted(isMuted)
        audioPipeline.setMuted(isMuted)
        if isMuted && phase == .userSpeaking {
            phase = .listening
        }
    }

    private func applyRouteSnapshot(_ snapshot: LiveAudioRouteSnapshot) {
        activeAudioRoute = snapshot.activeRoute
        availableAudioRoutes = snapshot.availableRoutes
        externalAudioRouteName = snapshot.externalRouteName
        if snapshot.activeRoute.kind == .speaker {
            preferSpeaker = true
        } else if snapshot.activeRoute.kind == .receiver {
            preferSpeaker = false
        }
        MusicPlayerManager.shared.updateVoiceAudioRoute(isBuiltInSpeaker: snapshot.isOpenAirPlayback)
    }

    private func markAudioRouteSwitchWindow() {
        isSwitchingAudioRoute = true
        audioRouteSwitchGuardTask?.cancel()
        audioRouteSwitchGuardTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.isSwitchingAudioRoute = false
        }
    }

    func toggleSpeaker() {
        let hasEarpiece = UIDevice.current.userInterfaceIdiom != .pad
        let target: LiveAudioRouteOption = (preferSpeaker && hasEarpiece) ? .builtInReceiver : .builtInSpeaker
        selectAudioRoute(target)
    }

    func selectAudioRoute(_ option: LiveAudioRouteOption) {
        markAudioRouteSwitchWindow()
        if option.kind == .speaker {
            preferSpeaker = true
            config.preferSpeaker = true
        } else if option.kind == .receiver {
            preferSpeaker = false
            config.preferSpeaker = false
        }
        activeAudioRoute = option
        externalAudioRouteName = option.isExternal ? option.name : nil
        audioPipeline.selectRoute(option)
        let isOpenAir = option.kind == .speaker || option.kind == .carAudio || option.kind == .airPlay || option.isOutputOnlyExternal
        MusicPlayerManager.shared.updateVoiceAudioRoute(isBuiltInSpeaker: isOpenAir)
    }

    func refreshAvailableAudioRoutes() {
        let hasEarpiece = UIDevice.current.userInterfaceIdiom != .pad
        audioPipeline.refreshRouteSnapshot(hasEarpiece: hasEarpiece) { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.applyRouteSnapshot(snapshot)
            }
        }
    }

    func prepareForSystemRoutePicker() {
        markAudioRouteSwitchWindow()
        audioPipeline.prepareForSystemRoutePicker()
    }

    func didDismissSystemRoutePicker() {
        markAudioRouteSwitchWindow()
        audioPipeline.didDismissSystemRoutePicker()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.refreshAvailableAudioRoutes()
        }
    }

    func toggleCaptions() {
        showCaptions.toggle()
        config.showCaptionsByDefault = showCaptions
    }

    /// 挂载非标准网关 response.cancel / 口头插话打断后的 response.done 缺失兜底，避免 pendingToolOutputs 永久排队
    private func scheduleCancelResponseFallback(cancelledRid: String?, epoch: Int, delayNs: UInt64 = 800_000_000) {
        cancelResponseFallbackTask?.cancel()
        cancelResponseFallbackTask = nil
        guard isResponseInProgress else { return }
        cancelResponseFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard let self, !Task.isCancelled, self.connectionEpoch == epoch else { return }
            if self.isResponseInProgress && self.activeResponseId == cancelledRid {
                self.isResponseInProgress = false
                self.activeResponseId = nil
                self.awaitingCancelAck = false
                self.pendingCancelResponseId = nil
                self.cancelResponseFallbackTask = nil
                if !self.pendingToolOutputs.isEmpty {
                    self.flushPendingToolOutputsIfReady()
                } else {
                    self.restoreToolsAfterTurn2IfNeeded()
                    if !self.isAudioPlaying && self.activeAgentStep == nil && self.phase.isActiveSession && self.phase != .userSpeaking {
                        self.phase = .listening
                    }
                }
            }
        }
    }

    /// 手动打断当前语音播报（P1-3: 标记当前 response_id 已取消，丢弃在途残包；含非标准网关 response.done 兜底）
    func interruptNow() {
        let epoch = connectionEpoch
        let cancelledRid = activeResponseId
        if let rid = cancelledRid {
            transportGuard.markResponseCancelled(rid)
        }
        audioPipeline.interruptPlayback()
        isAudioPlaying = false
        SpeakerVerificationManager.shared.realtimeGate.setAssistantSpeaking(false)
        MusicPlayerManager.shared.setVoiceMusicEchoProbeDuck(false)
        MusicPlayerManager.shared.setVoiceSpeechDeepDuck(false)
        archiveActiveAssistantCaptionText()
        activeAssistantCaptionId = nil
        suppressEchoResponseUntil = nil
        awaitingCancelAck = true
        pendingCancelResponseId = cancelledRid
        sendJSON(["type": "response.cancel"])

        scheduleCancelResponseFallback(cancelledRid: cancelledRid, epoch: epoch, delayNs: 800_000_000)

        restoreToolsAfterTurn2IfNeeded()
        if activeAgentStep == nil && phase.isActiveSession {
            phase = .listening
        }
    }

    /// 通话中停止正在执行的 Antigravity 任务（P1-9）
    func stopRunningAgentTask() {
        guard let appState = boundAppState else { return }
        Task { await appState.stop() }
    }

    /// 通话中热切换路由模式
    func setRoutingMode(_ mode: RealtimeRoutingMode) {
        config.routingMode = mode
        if phase.isActiveSession && sessionUpdateSent {
            sendSessionUpdate(flavor: protocolFlavor, epoch: connectionEpoch)
        }
    }

    /// 通话中热切换「派发任务前先确认」开关
    func setConfirmBeforeDispatch(_ enabled: Bool) {
        config.confirmBeforeDispatch = enabled
        if !enabled {
            clearPendingAgentDispatchState()
        }
        if phase.isActiveSession && sessionUpdateSent {
            sendSessionUpdate(flavor: protocolFlavor, epoch: connectionEpoch)
        }
    }

    /// 用户点击屏幕「确认派发」：立即执行待确认任务，完成后由语音助手口语播报结论
    func confirmPendingAgentDispatch() {
        guard let pending = pendingAgentDispatch, pending.epoch == connectionEpoch else {
            clearPendingAgentDispatchState()
            return
        }
        let adoptedCallId = (pendingVerifyRequest?.pending.id == pending.id && pendingVerifyRequest?.epoch == pending.epoch)
            ? pendingVerifyRequest?.callId
            : nil
        clearPendingAgentDispatchState(closeOrphanedCall: false)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if isAudioPlaying || isResponseInProgress {
            interruptNow()
        }
        executeConfirmedAgentTask(callId: adoptedCallId, prompt: pending.prompt, epoch: pending.epoch)
    }

    /// 用户点击屏幕「取消」：放弃本次待派发任务
    func cancelPendingAgentDispatch() {
        guard let pending = pendingAgentDispatch else { return }
        let danglingCallId = (pendingVerifyRequest?.pending.id == pending.id && pendingVerifyRequest?.epoch == connectionEpoch)
            ? pendingVerifyRequest?.callId
            : nil
        clearPendingAgentDispatchState(closeOrphanedCall: false)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if isAudioPlaying || isResponseInProgress {
            interruptNow()
        }
        if let cid = danglingCallId {
            enqueueOrSendToolOutput(
                callId: cid,
                output: "{\"status\":\"cancelled_by_user\",\"instruction\":\"用户已点击取消本次任务派发，请不要执行，简短回应已取消即可。\"}",
                stripTools: true
            )
        }
        appendCaption(role: .system, text: "已取消派发任务")
    }

    private func closeOrphanedVerifyRequestIfNeeded(excludingCallId: String? = nil) {
        guard let orphan = pendingVerifyRequest else { return }
        pendingDispatchVerifyTask?.cancel()
        pendingDispatchVerifyTask = nil
        pendingVerifyRequest = nil
        guard orphan.epoch == connectionEpoch, orphan.callId != excludingCallId else { return }
        enqueueOrSendToolOutput(
            callId: orphan.callId,
            output: "{\"status\":\"superseded\",\"instruction\":\"该确认请求已过期或被更新，无需执行。\"}",
            stripTools: false
        )
    }

    private func clearPendingAgentDispatchState(closeOrphanedCall: Bool = true) {
        pendingDispatchExpireTask?.cancel()
        pendingDispatchExpireTask = nil
        if closeOrphanedCall {
            closeOrphanedVerifyRequestIfNeeded()
        } else {
            pendingDispatchVerifyTask?.cancel()
            pendingDispatchVerifyTask = nil
            pendingVerifyRequest = nil
        }
        pendingAgentDispatch = nil
        userSpokeSincePendingDispatch = false
        lastUserTranscriptSincePending = ""
        prePendingUserItemIds.removeAll()
        postPendingUserItemIds.removeAll()
    }

    private func recordObservedUserItemId(_ itemId: String?) {
        guard let id = itemId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return }
        if !recentObservedUserItemIds.contains(id) {
            recentObservedUserItemIds.append(id)
            if recentObservedUserItemIds.count > 24 {
                recentObservedUserItemIds.removeFirst(recentObservedUserItemIds.count - 24)
            }
        }
    }

    private static func containsWholeEnglishWord(_ word: String, in text: String) -> Bool {
        let pattern = "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: word) + "(?![a-z0-9])"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 剥离双重否定（“不要取消 / 别取消 / don't cancel”）与跳过询问（“不用问了 / no need to ask / no problem”）等非取消短语，
    /// 返回剩余文本与是否命中明确的双重否定保留意图，彻底杜绝“别确认了/不需要确认”反匹配为确认
    private static func stripNonCancelOverrides(from lower: String) -> (residual: String, hadDoubleNegKeep: Bool) {
        let doubleNegKeepOverrides = [
            "不需要取消", "不用取消", "不要取消", "不必取消", "别取消",
            "不用撤回", "不要撤回", "别撤回",
            "do not cancel", "don't cancel", "do not abort", "don't abort", "do not stop", "don't stop"
        ]
        let skipAskOverrides = [
            "不用再确认了", "不用再确认", "不需要确认了", "不需要确认", "不用确认了", "不必确认了", "不必确认",
            "不用再问了", "不用再问", "不要再问了", "不要再问", "别再问了", "别再问",
            "不需要问", "不用问了", "不用问", "不要问了", "不要问", "不必问", "别问了", "别问",
            "不好意思",
            "no need to confirm", "no need to ask",
            "do not ask", "don't ask", "no problem", "no worries"
        ]
        var s = lower
        var hadDoubleNegKeep = false
        for phrase in doubleNegKeepOverrides {
            if s.contains(phrase) {
                hadDoubleNegKeep = true
                s = s.replacingOccurrences(of: phrase, with: " ")
            }
        }
        for phrase in skipAskOverrides {
            if s.contains(phrase) {
                s = s.replacingOccurrences(of: phrase, with: " ")
            }
        }
        return (s, hadDoubleNegKeep)
    }

    private static func looksLikeCancellation(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }

        // 先仅剥离双重否定/免问短语（而不是整句一刀切跳过），确保如“不要取消，算了”仍能被准确判为取消
        let (residual, _) = stripNonCancelOverrides(from: lower)
        let stripped = residual.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if stripped.isEmpty { return false }
        if stripped == "不" || stripped == "否" {
            return true
        }

        // 优先匹配明确的中文否定/取消/拒绝/犹豫短语，彻底拦截“不确认/不同意/不是的/不太可以/不太好吧/我拒绝确认/无法确认/别直接执行”等
        let cancelZhHits = [
            "取消", "算了", "放弃", "停下", "暂停", "撤回", "作罢", "打住",
            "先等等", "等一下", "等会", "慢着", "暂缓", "别急", "先别", "先不", "不了", "别动",
            "不确认", "不同意", "不是", "不对", "不行", "不可", "不妥", "不中", "不好",
            "不用", "不要", "不想", "不能", "不必", "不需要", "不确定",
            "不打算", "不准备", "不觉得", "不认为", "不建议", "不合适", "没必要",
            "不派", "不查", "不发", "不执行", "不做", "不弄", "不搞", "不开始", "不继续",
            "别派", "别查", "别执行", "别做", "别弄", "别发", "别搞", "别开始", "别继续", "别同意", "别确认",
            "没同意", "未同意", "未确认", "没确认", "还没确认",
            "拒绝", "反对", "否认", "驳回", "无法", "无权", "难以", "并非",
            "切勿", "千万别", "绝对不", "绝不", "暂不", "还没", "尚未"
        ]
        if cancelZhHits.contains(where: { residual.contains($0) }) {
            return true
        }

        // 覆盖带程度/时间副词或空格的中文/中英混说否定（如“不太可以 / 不太好吧 / 别直接执行 / 别马上执行 / 不 ok / 不是很确定”）
        let zhNegPattern = #"(?:不|别|没|未|勿|莫)\s*(?:太|很|怎么|大|是很|太想|敢|直接|马上|立即|立刻|先|再|去|真|真的)?\s*(?:可以|行|好|对|是|妥|中|确认|确定|同意|派发|派|执行|查|发|做|弄|搞|开始|继续|去|想|要|用|需要|能|ok|okay|sure|yes)"#
        if residual.range(of: zhNegPattern, options: .regularExpression) != nil {
            return true
        }

        // 英文否定/取消/拒绝词（含 not/no/never/refuse/wait/hold on/hold off/pause）
        let cancelEnWords = [
            "cancel", "abort", "stop", "nevermind", "never mind", "never",
            "don't", "do not", "doesn't", "didn't", "won't", "wouldn't", "can't", "cannot",
            "shouldn't", "should not", "mustn't", "must not",
            "nope", "no", "not", "nah", "wait", "hold on", "hold off", "pause",
            "reject", "decline", "deny", "refuse", "refused", "disagree", "negative", "unconfirmed", "skip"
        ]
        return cancelEnWords.contains(where: { containsWholeEnglishWord($0, in: residual) })
    }

    private static func looksLikeConfirmation(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, !looksLikeCancellation(lower) else { return false }

        // 拦截反问句、犹豫思考、推迟或修改条件（如“你确认吗？”、“嗯，我再想想”、“稍后再执行吧”、“好的，但是先改一下”、“are you sure?”）
        if lower.hasSuffix("?") || lower.hasSuffix("？") {
            return false
        }
        let zhQuestionOrHedge = [
            "吗", "么", "呢", "是不是", "对不对", "好不好", "行不行", "可不可以", "能不能", "要不要",
            "再想想", "想想", "考虑", "稍后", "一会儿", "待会儿", "过会儿", "回头", "之后再", "等会儿",
            "先确认", "再确认", "确认一下", "改一下", "修改", "换成", "但是", "不过", "可是", "只是"
        ]
        if zhQuestionOrHedge.contains(where: { lower.contains($0) }) {
            return false
        }
        let enQuestionOrHedge = [
            "are you", "is it", "is that", "can you", "could you", "would you", "do you", "should i", "should we",
            "later", "maybe", "think about", "let me", "check first", "change", "instead", "but", "however"
        ]
        if enQuestionOrHedge.contains(where: { containsWholeEnglishWord($0, in: lower) }) {
            return false
        }

        let (residual, hadDoubleNegKeep) = stripNonCancelOverrides(from: lower)
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let strippedOrig = lower.trimmingCharacters(in: trimChars)
        let strippedRes = residual.trimmingCharacters(in: trimChars)

        let exactShortConfirms: Set<String> = [
            "好", "行", "嗯", "嗯嗯", "对", "中", "妥", "是的", "可以", "确认",
            "同意", "执行", "派发", "查吧", "继续", "开始", "好的", "好呀", "好吧", "行啊", "行吧",
            "ok", "okay", "yes", "yeah", "yep", "sure", "confirm", "confirmed", "go", "proceed",
            "no problem", "no worries"
        ]
        if exactShortConfirms.contains(strippedOrig) || exactShortConfirms.contains(strippedRes) {
            return true
        }

        // 纯粹双重否定保留意图（如“不要取消” / “别取消” / “don't cancel”且无取消/改口/疑问后缀）
        if hadDoubleNegKeep && strippedRes.isEmpty {
            return true
        }

        // 其余确认词在剥离免问/双重否定前缀后的 residual 上匹配，防止“不需要确认/no need to confirm”自触发确认，同时放行“不用问了，直接执行”
        let confirmZhSubstrings = [
            "确认", "可以", "好的", "好呀", "好吧", "行啊", "行吧", "没问题", "没有问题",
            "同意", "去查吧", "查吧", "派发吧", "执行吧", "开始吧", "继续吧",
            "直接执行", "直接派发", "直接查", "直接做", "直接发", "马上执行", "立即执行", "继续执行",
            "没错", "是的", "嗯嗯", "搞吧", "发吧"
        ]
        if confirmZhSubstrings.contains(where: { residual.contains($0) }) {
            return true
        }

        let confirmEnWords = [
            "ok", "okay", "yes", "yeah", "yep", "sure", "confirm", "confirmed",
            "go ahead", "proceed", "do it", "just do it"
        ]
        if confirmEnWords.contains(where: { containsWholeEnglishWord($0, in: residual) }) {
            return true
        }
        return ["no problem", "no worries"].contains(where: { containsWholeEnglishWord($0, in: lower) })
    }

    /// 判断用户在任务运行中途说出的短语是否仅为无指令随口附和（如“嗯/好的/知道了”），避免误中断
    private static func isMinorBackchannel(_ text: String) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let clean = text.trimmingCharacters(in: trimChars).lowercased()
        guard !clean.isEmpty else { return true }
        let fillers: Set<String> = [
            "嗯", "嗯嗯", "哦", "哦哦", "啊", "好", "好的", "好吧", "行", "行吧", "对", "是的",
            "明白", "知道了", "收到", "了解", "没事", "没关系", "谢谢", "感谢", "哈哈", "呵呵",
            "ok", "okay", "yes", "yeah", "yep", "uh", "uh-huh", "aha", "got it", "thanks", "thank you"
        ]
        if fillers.contains(clean) { return true }
        return clean.count <= 1
    }

    /// 判断用户在任务运行中途是否发出了纯停止指令（不含新任务要求）
    private static func isPureStopTaskCommand(_ text: String) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let clean = text.trimmingCharacters(in: trimChars).lowercased()
        guard !clean.isEmpty, clean.count <= 12 else { return false }
        let pureStops: Set<String> = [
            "停止", "停下", "停一下", "先停下", "先停一下", "暂停", "暂停一下",
            "停止任务", "终止任务", "中止任务", "取消任务", "别做了", "先别做了",
            "不要做了", "不用做了", "算了别做了", "算了停吧", "停掉", "停掉吧",
            "stop", "stop it", "stop now", "cancel", "cancel task", "abort", "never mind"
        ]
        return pureStops.contains(clean)
    }

    private var hasRunningAgentTask: Bool {
        !activeToolTasks.isEmpty
            || (boundAppState?.isBoundSessionRunning(
                expectedSessionId: boundSessionId,
                expectedConversationId: boundConversationId
            ) == true)
    }

    /// 识别高危/破坏性操作词，防止模型在二次确认时静默为原任务偷塞删除/清空/重启等破坏性指令
    private static func hasAddedDestructiveIntent(pendingPrompt: String, candidatePrompt: String) -> Bool {
        let pLow = pendingPrompt.lowercased()
        let cLow = candidatePrompt.lowercased()
        let zhDanger = [
            "删除", "删掉", "删库", "清空", "清除", "抹掉", "格式化", "卸载", "重装",
            "重启", "关机", "停机", "停掉", "停止服务", "关闭服务", "杀掉", "杀死",
            "覆盖", "销毁", "重置", "强制推送", "强推", "回滚"
        ]
        for w in zhDanger {
            if cLow.contains(w) && !pLow.contains(w) {
                return true
            }
        }
        let enDanger = [
            "rm", "delete", "remove", "drop", "truncate", "wipe", "format", "uninstall",
            "reboot", "shutdown", "poweroff", "halt", "kill", "pkill", "killall",
            "reset", "destroy", "overwrite", "purge", "prune", "force", "mkfs", "sudo"
        ]
        for w in enDanger {
            if containsWholeEnglishWord(w, in: cLow) && !containsWholeEnglishWord(w, in: pLow) {
                return true
            }
        }
        return false
    }

    /// 判断模型传入的确认 placeholder 是否仅为简短无新指令的代词（如“确认执行/继续执行”），此时将严格锁定执行原 pending.prompt
    private static func isGenericConfirmationPlaceholder(_ candidatePrompt: String) -> Bool {
        let clean = candidatePrompt.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !clean.isEmpty, clean.count <= 10 else { return false }
        let placeholders: Set<String> = [
            "确认", "确认执行", "确认派发", "继续", "继续执行", "执行", "执行任务", "执行上述任务", "执行刚才的任务",
            "confirm", "confirmed", "proceed", "execute", "run", "do it"
        ]
        return placeholders.contains(clean)
    }

    /// 计算两次任务描述的双向 2-gram 重合度（兼顾长度比与新增破坏性词一票否决），杜绝模型替换全新或扩写破坏性 prompt
    private static func promptsShareContext(_ pendingPrompt: String, _ candidatePrompt: String) -> Bool {
        if hasAddedDestructiveIntent(pendingPrompt: pendingPrompt, candidatePrompt: candidatePrompt) {
            return false
        }
        func bigrams(of s: String) -> Set<String> {
            let chars = s.lowercased().unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
            }.map { Character($0) }
            guard chars.count >= 2 else {
                return chars.isEmpty ? [] : [String(chars)]
            }
            var set = Set<String>()
            set.reserveCapacity(chars.count - 1)
            for i in 0..<(chars.count - 1) {
                set.insert(String([chars[i], chars[i + 1]]))
            }
            return set
        }
        let a = bigrams(of: pendingPrompt)
        let b = bigrams(of: candidatePrompt)
        let minCnt = min(a.count, b.count)
        let maxCnt = max(a.count, b.count)
        guard minCnt > 0 else { return false }
        let overlap = a.intersection(b).count
        let dice = (2.0 * Double(overlap)) / Double(a.count + b.count)
        if dice >= 0.38 { return true }
        let minCoverage = Double(overlap) / Double(minCnt)
        let lengthRatio = Double(maxCnt) / Double(minCnt)
        return minCoverage >= 0.50 && lengthRatio <= 1.85
    }

    /// 识别公放背景音乐期间云端 ASR 常见的单/双字回声幻觉叹词（如“嗯/呃/啊/哦”），防止未开口时持续触发误识别
    private static func isLikelyMusicEchoFillerTranscript(_ text: String) -> Bool {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let clean = text.trimmingCharacters(in: trimChars).lowercased()
        guard !clean.isEmpty, clean.count <= 4 else { return false }
        let hallucinationFillers: Set<String> = [
            "嗯", "嗯嗯", "嗯哼", "呃", "呃呃", "啊", "啊啊", "哦", "哦哦", "唔", "额", "呵",
            "hm", "hmm", "hmmm", "uh", "uhh", "um", "umm", "mhm", "ah", "oh", "eh"
        ]
        return hallucinationFillers.contains(clean)
    }

    /// 识别服务端转写是否与 AI 刚播报过的原话高度重合（兜底拦住外接蓝牙音箱等极端扬声器回声复读循环）
    private static func isLikelySelfEchoTranscript(
        _ userText: String,
        recentAssistant: [(text: String, at: Date)],
        activeAssistantText: String?,
        now: Date = Date()
    ) -> Bool {
        let trimmed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // 绝不拦截用户的简短确认/取消口令
        if looksLikeConfirmation(trimmed) || looksLikeCancellation(trimmed) {
            return false
        }
        func normalize(_ s: String) -> String {
            String(s.lowercased().unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
            }.map { Character($0) })
        }
        let normUser = normalize(trimmed)
        guard normUser.count >= 4 else { return false }

        var candidates: [String] = []
        if let active = activeAssistantText, !active.isEmpty {
            candidates.append(active)
        }
        for item in recentAssistant where now.timeIntervalSince(item.at) <= 14.0 {
            candidates.append(item.text)
        }
        guard !candidates.isEmpty else { return false }

        func bigrams(of norm: String) -> Set<String> {
            let chars = Array(norm)
            guard chars.count >= 2 else { return [] }
            var set = Set<String>()
            set.reserveCapacity(chars.count - 1)
            for i in 0..<(chars.count - 1) {
                set.insert(String([chars[i], chars[i + 1]]))
            }
            return set
        }
        let userBigrams = bigrams(of: normUser)

        for rawAssist in candidates {
            let normAssist = normalize(rawAssist)
            guard normAssist.count >= 4 else { continue }
            // 1) 完整复读或句首截断复读（如“哎呀，你又...”直接落在 AI 原话内）
            if normAssist.contains(normUser) {
                return true
            }
            // 2) 长句复读允许轻微 ASR 错字/标点差异：用户 2-gram 被 AI 刚说内容覆盖 >= 72%
            if normUser.count >= 6 && !userBigrams.isEmpty {
                let assistBigrams = bigrams(of: normAssist)
                let common = userBigrams.intersection(assistBigrams).count
                if Double(common) / Double(userBigrams.count) >= 0.72 {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - 控制与字幕事件分发

    private func defaultFlavorForCurrentConfig() -> RealtimeProtocolFlavor {
        if config.isOpenAIOfficialHost {
            return config.trimmedModel.lowercased().contains("preview") ? .openaiBeta : .openaiGA
        }
        return .xaiNested
    }

    private func detectFlavor(fromSession sess: [String: Any]?) -> RealtimeProtocolFlavor {
        if config.isOpenAIOfficialHost {
            if let sType = sess?["type"] as? String, sType == "realtime" {
                return .openaiGA
            }
            if sess?["audio"] != nil && sess?["input_audio_format"] == nil {
                return .openaiGA
            }
            return .openaiBeta
        }
        if sess?["audio"] != nil || sess?["input_audio_format"] == nil {
            return .xaiNested
        }
        return .openaiBeta
    }

    private func handleControlEvent(type: String, rawData: Data, epoch: Int) {
        guard connectionEpoch == epoch else { return }
        guard let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else { return }

        switch type {
        case "session.created", "conversation.created":
            // P0-5: 同时兼容先发 session.created 与仅发 conversation.created 的网关
            startAudioPipelineIfNeeded(epoch: epoch)
            handshakeFallbackTask?.cancel()
            handshakeFallbackTask = nil
            let sess = obj["session"] as? [String: Any]
            if let sm = sess?["model"] as? String, !sm.isEmpty {
                connectedServerModel = sm
            }
            if !sessionUpdateSent {
                sessionUpdateSent = true
                protocolFlavor = detectFlavor(fromSession: sess)
                sendSessionUpdate(flavor: protocolFlavor, epoch: epoch)
                transportGuard.setSessionReady(true, epoch: epoch)
            }
            if phase == .connecting || { if case .reconnecting = phase { return true }; return false }() {
                phase = .listening
            }

        case "session.updated":
            if let sm = (obj["session"] as? [String: Any])?["model"] as? String, !sm.isEmpty {
                connectedServerModel = sm
            }
            transportGuard.setSessionReady(true, epoch: epoch)
            if phase == .connecting || { if case .reconnecting = phase { return true }; return false }() {
                phase = .listening
            }

        case "response.created":
            cancelResponseFallbackTask?.cancel()
            cancelResponseFallbackTask = nil
            let rid = (obj["response"] as? [String: Any])?["id"] as? String
                ?? obj["response_id"] as? String
            // 若刚刚拦截了扬声器自激回声，自动取消由该回声触发的下一轮无意义回复
            if let until = suppressEchoResponseUntil, Date() < until {
                suppressEchoResponseUntil = nil
                if let rid, !rid.isEmpty {
                    transportGuard.markResponseCancelled(rid)
                }
                isResponseInProgress = true
                activeResponseId = rid
                awaitingCancelAck = true
                pendingCancelResponseId = rid
                sendJSON(["type": "response.cancel"])
                scheduleCancelResponseFallback(cancelledRid: rid, epoch: epoch, delayNs: 800_000_000)
                if activeAgentStep == nil && phase.isActiveSession {
                    phase = .listening
                }
                return
            }
            isResponseInProgress = true
            if pendingCancelResponseId == nil || rid != pendingCancelResponseId {
                awaitingCancelAck = false
                pendingCancelResponseId = nil
            }
            activeResponseId = rid
            SpeakerVerificationManager.shared.realtimeGate.closeTurnForAssistantReply()
            audioPipeline.beginAssistantAudioTurn()

        case "input_audio_buffer.speech_started":
            // P1-3: 立即标记当前在播响应已打断，彻底屏蔽在途残包回弹 .speaking，并挂载 response.done 缺失兜底
            let cancelledRid = activeResponseId
            if let rid = cancelledRid {
                transportGuard.markResponseCancelled(rid)
            }
            if isResponseInProgress {
                scheduleCancelResponseFallback(cancelledRid: cancelledRid, epoch: epoch, delayNs: 900_000_000)
            }
            let speechItemId = (obj["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            recordObservedUserItemId(speechItemId)
            if pendingAgentDispatch != nil {
                userSpokeSincePendingDispatch = true
                if let sid = speechItemId, !sid.isEmpty, !prePendingUserItemIds.contains(sid) {
                    postPendingUserItemIds.insert(sid)
                }
            }
            if hasRunningAgentTask {
                userSpokeSinceActiveTaskStarted = true
                if let sid = speechItemId, !sid.isEmpty, !preActiveTaskUserItemIds.contains(sid) {
                    postActiveTaskUserItemIds.insert(sid)
                }
            }
            if !isAudioPlaying {
                suppressEchoResponseUntil = nil
            }
            audioPipeline.interruptPlayback()
            isAudioPlaying = false
            SpeakerVerificationManager.shared.realtimeGate.setAssistantSpeaking(false)
            MusicPlayerManager.shared.setVoiceSpeechDeepDuck(true)
            archiveActiveAssistantCaptionText()
            activeAssistantCaptionId = nil
            restoreToolsAfterTurn2IfNeeded()
            if activeAgentStep == nil {
                phase = .userSpeaking
            }

        case "input_audio_buffer.speech_stopped":
            recordObservedUserItemId(obj["item_id"] as? String)
            // 服务端已确认用户本轮说完，立刻关闭声纹放行窗，防止紧随其后的 AI 播报声漏回 server_vad
            SpeakerVerificationManager.shared.realtimeGate.closeTurnForAssistantReply()
            if !isAudioPlaying {
                MusicPlayerManager.shared.setVoiceSpeechDeepDuck(false)
            }
            if activeAgentStep == nil {
                phase = .thinking
            }

        case "input_audio_buffer.committed":
            let committedId = (obj["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            recordObservedUserItemId(committedId)
            if pendingAgentDispatch != nil, let cid = committedId, !cid.isEmpty, !prePendingUserItemIds.contains(cid) {
                postPendingUserItemIds.insert(cid)
            }
            if hasRunningAgentTask {
                userSpokeSinceActiveTaskStarted = true
                if let cid = committedId, !cid.isEmpty, !preActiveTaskUserItemIds.contains(cid) {
                    postActiveTaskUserItemIds.insert(cid)
                }
            }

        case let t where t.hasPrefix("conversation.item.input_audio_transcription") && t.hasSuffix(".completed"):
            let tr = (obj["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let itemId = (obj["item_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !tr.isEmpty {
                hasEverReceivedInputTranscription = true
                let activeAssistText: String? = activeAssistantCaptionId.flatMap { id in
                    captions.first(where: { $0.id == id })?.text
                }
                let isMusicFillerHallucination = isOpenAirBackgroundMusicActive
                    && pendingAgentDispatch == nil
                    && Self.isLikelyMusicEchoFillerTranscript(tr)
                    && audioPipeline.recentMicPeakRawRMS(within: 3.0) < 0.045
                if isMusicFillerHallucination || Self.isLikelySelfEchoTranscript(
                    tr,
                    recentAssistant: recentAssistantSpokenTexts,
                    activeAssistantText: activeAssistText
                ) {
                    // 兜底熔断：拦截与 AI 刚播报原话重合的自激回声，以及公放背景音乐期间无清晰人声能量支撑的孤立“嗯/呃/啊”幻觉转写
                    sendJSON(["type": "input_audio_buffer.clear"])
                    suppressEchoResponseUntil = Date().addingTimeInterval(1.8)
                    if isResponseInProgress && !isAudioPlaying {
                        let cancelledRid = activeResponseId
                        if let rid = cancelledRid {
                            transportGuard.markResponseCancelled(rid)
                        }
                        awaitingCancelAck = true
                        pendingCancelResponseId = cancelledRid
                        sendJSON(["type": "response.cancel"])
                        scheduleCancelResponseFallback(cancelledRid: cancelledRid, epoch: epoch, delayNs: 800_000_000)
                        suppressEchoResponseUntil = nil
                    }
                    if !isMusicFillerHallucination, Date().timeIntervalSince(lastEchoInterceptNoticeAt) >= 4.0 {
                        lastEchoInterceptNoticeAt = Date()
                        appendCaption(role: .system, text: "已拦截扬声器回声")
                    }
                    if activeAgentStep == nil && !isAudioPlaying && phase.isActiveSession {
                        phase = .listening
                    }
                    return
                }
                suppressEchoResponseUntil = nil
                appendCaption(role: .user, text: tr)
                if pendingAgentDispatch != nil {
                    // 隔离确认卡片弹出之前的上一轮迟到转写（例如 Turn 1 原话晚到），绝不误触发确认或取消
                    let isStalePrePending = !itemId.isEmpty && prePendingUserItemIds.contains(itemId)
                    let belongsToPostPending = !isStalePrePending && (
                        userSpokeSincePendingDispatch
                        || (!itemId.isEmpty && postPendingUserItemIds.contains(itemId))
                    )
                    if belongsToPostPending {
                        if let verifyReq = pendingVerifyRequest, verifyReq.epoch == epoch {
                            pendingDispatchVerifyTask?.cancel()
                            pendingDispatchVerifyTask = nil
                            pendingVerifyRequest = nil
                            userSpokeSincePendingDispatch = true
                            lastUserTranscriptSincePending = tr
                            resolveConfirmedDispatchWithTranscript(
                                pending: verifyReq.pending,
                                callId: verifyReq.callId,
                                candidatePrompt: verifyReq.candidatePrompt,
                                explicitConfirmedArg: verifyReq.explicitConfirmedArg,
                                transcript: tr,
                                epoch: epoch
                            )
                        } else {
                            userSpokeSincePendingDispatch = true
                            lastUserTranscriptSincePending = tr
                            if Self.looksLikeCancellation(tr) {
                                clearPendingAgentDispatchState()
                                appendCaption(role: .system, text: "已根据口头指令取消派发任务")
                            }
                        }
                    }
                } else if config.routingMode != .voiceOnly,
                          hasRunningAgentTask,
                          !Self.isMinorBackchannel(tr),
                          Self.looksLikeTaskSteerIntent(tr) {
                    // 隔离启动任务前同一轮语音的迟到转写，仅响应任务运行期间用户新开口说出且确有中止/改方向/纠偏意图的插话，避免日常闲聊误中断后台长任务
                    let isStalePreTask = !itemId.isEmpty && preActiveTaskUserItemIds.contains(itemId)
                    let belongsToMidTaskSpeech = !isStalePreTask && (
                        userSpokeSinceActiveTaskStarted
                        || (!itemId.isEmpty && postActiveTaskUserItemIds.contains(itemId))
                    )
                    if belongsToMidTaskSpeech {
                        let needsDangerConfirm = config.confirmBeforeDispatch
                            && !Self.isPureStopTaskCommand(tr)
                            && Self.hasAddedDestructiveIntent(pendingPrompt: "", candidatePrompt: tr)
                        if !needsDangerConfirm {
                            triggerVoiceMidTaskSteer(transcript: tr, epoch: epoch)
                        }
                    }
                }
            }

        case "response.output_audio.done", "response.audio.done":
            let rid = obj["response_id"] as? String
            if let active = activeResponseId, let rid, !rid.isEmpty, active != rid {
                return
            }
            if !transportGuard.isResponseCancelled(rid) {
                audioPipeline.markAssistantAudioStreamDone()
            }

        case "response.output_audio_transcript.delta", "response.audio_transcript.delta", "response.text.delta":
            let rid = obj["response_id"] as? String
            if transportGuard.isResponseCancelled(rid) { return }
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                appendOrUpdateAssistantCaption(delta: delta)
            }

        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            let rid = obj["response_id"] as? String
            if transportGuard.isResponseCancelled(rid) {
                activeAssistantCaptionId = nil
                return
            }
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
            let resp = obj["response"] as? [String: Any]
            let doneRid = (resp?["id"] as? String) ?? (obj["response_id"] as? String)
            // 防误清校验：已被打断的旧响应迟到 response.done，绝不误清当前正在进行的全新响应状态
            if let active = activeResponseId, let doneRid, !doneRid.isEmpty, active != doneRid {
                return
            }

            cancelResponseFallbackTask?.cancel()
            cancelResponseFallbackTask = nil
            isResponseInProgress = false
            activeResponseId = nil
            awaitingCancelAck = false
            pendingCancelResponseId = nil
            activeAssistantCaptionId = nil
            audioPipeline.markAssistantAudioStreamDone()

            // P1-2: 显式检查 response.status == "failed"，不再静默吞掉限流/配额错误
            if let resp, (resp["status"] as? String) == "failed" {
                let details = resp["status_details"] as? [String: Any]
                let errObj = details?["error"] as? [String: Any]
                let reason = (errObj?["message"] as? String)
                    ?? (details?["reason"] as? String)
                    ?? "模型未能生成本次回复"
                appendCaption(role: .system, text: "回复失败：\(reason)")
            }

            // P1-2: 若工具结果在上一轮响应结束前就已返回并排队，此刻安全触发 Turn 2 快速播报；否则若刚结束 Turn 2 则恢复 tools 定义
            if !pendingToolOutputs.isEmpty {
                flushPendingToolOutputsIfReady()
            } else {
                restoreToolsAfterTurn2IfNeeded()
            }

            if !isAudioPlaying && activeAgentStep == nil && pendingToolOutputs.isEmpty && phase.isActiveSession {
                phase = .listening
            }

        case "error":
            let errObj = obj["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String)
                ?? (obj["message"] as? String)
                ?? "实时语音服务端返回错误"
            let lower = msg.lowercased()
            if lower.contains("no active response") || lower.contains("cancellation failed") {
                // 仅当确实在等待对应 response.cancel 确认且未切入全新响应时才复位，杜绝迟到错误误清后续活跃响应
                let matchesPendingCancel = awaitingCancelAck && (
                    activeResponseId == nil
                    || pendingCancelResponseId == nil
                    || activeResponseId == pendingCancelResponseId
                )
                if matchesPendingCancel {
                    awaitingCancelAck = false
                    pendingCancelResponseId = nil
                    cancelResponseFallbackTask?.cancel()
                    cancelResponseFallbackTask = nil
                    isResponseInProgress = false
                    activeResponseId = nil
                    if !pendingToolOutputs.isEmpty {
                        flushPendingToolOutputsIfReady()
                    }
                }
                return
            }
            appendCaption(role: .system, text: "错误：\(msg)")
            if phase == .connecting {
                failSession(message: msg)
            }

        default:
            break
        }
    }

    private func sendSessionUpdate(flavor: RealtimeProtocolFlavor, epoch: Int) {
        guard connectionEpoch == epoch else { return }
        let rate = config.effectiveSampleRate
        let instructions = buildSystemInstructions()
        let effectiveVAD = effectiveServerVADThreshold()
        lastSyncedServerVADThreshold = effectiveVAD
        let turnDetection: [String: Any] = [
            "type": "server_vad",
            "threshold": effectiveVAD,
            "silence_duration_ms": config.silenceDurationMs,
            "prefix_padding_ms": 300
        ]
        var toolProps: [String: Any] = [
            "prompt": [
                "type": "string",
                "description": "要派发给 Antigravity 执行的清晰完整任务指令"
            ]
        ]
        if config.confirmBeforeDispatch {
            toolProps["confirmed"] = [
                "type": "boolean",
                "description": "仅当已向用户复述任务且用户明确口头同意后才传 true；首次提议任务时必须传 false"
            ]
        }
        let toolDesc = config.confirmBeforeDispatch
            ? "将任务或深度问题交给当前 Antigravity Agent 会话执行。首次调用时（confirmed=false）客户端会先弹出确认卡片并暂停执行，等待你向用户口头复述确认；只有用户明确同意后再传 confirmed=true 才会真正执行。若 Antigravity 正在后台执行任务且用户中途开口纠偏/调整，可直接调用本工具传入新指令，客户端会自动安全中止上一轮并无缝继续。"
            : "将任务或深度问题交给当前 Antigravity Agent 会话执行。Antigravity 拥有完整 VPS 终端、文件读写、代码分析、MCP 工具、联网检索与长期记忆能力。凡是需要查询真实服务器/代码/文件/网络状态、修改文件、执行命令或复杂推理的请求，都应调用此工具；若已有任务正在执行而用户中途插话调整，也直接调用本工具传入新指令，客户端会自动安全中止原步骤并继续。"
        let timeToolDef: [String: Any] = [
            "type": "function",
            "name": "get_current_time",
            "description": "获取设备本地当前实时动态时钟，包括精确年月日、星期几、农历日期、时分秒、时段（清晨/上午/下午/晚上等）、时区以及昨天和明天的日期星期。本地 0 延迟执行，无需联网或派发后台任务。只要用户问时间、日期、星期、明天周几，或对话推进后需要最新动态时间，立即调用此工具。",
            "parameters": [
                "type": "object",
                "properties": [:] as [String: Any]
            ]
        ]
        let musicToolDef: [String: Any] = [
            "type": "function",
            "name": "control_music",
            "description": "在实时语音通话中直接唤醒并控制内置多渠道音乐播放器（优先播放 YouTube Music 会员 256k 完整全曲/播客、用户自建 Navidrome/Subsonic/Jellyfin/VPS/M3U 曲库、Audius 完整曲库和 24/7 音乐电台；默认仅播放完整版曲目，严禁降级为 30 秒试听）。本地直连执行，无需确认卡、绝不要派发给 ask_antigravity。默认采用边聊边听模式（keep_voice=true）：保持实时语音不断开，音乐以柔和背景音混音播放；仅当用户明确说“放完歌就挂断/退出语音专心听”时才传 keep_voice=false。",
            "parameters": [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["play", "play_playlist", "play_liked", "play_history", "pause", "resume", "next", "previous", "stop", "status", "volume", "open_player", "list_sources"],
                        "description": "操作类型：play 搜歌或点播，play_playlist 按歌单名播放，play_liked 播我喜欢的，play_history 播最近听过，pause/resume/next/previous/stop 播控，status 查当前曲目，volume 调背景音乐音量，open_player 最小化语音并打开播放器页，list_sources 查已配置音源"
                    ],
                    "query": [
                        "type": "string",
                        "description": "歌名、歌手、风格、电台关键词或歌单名（如“周杰伦 晴天”“Lo-Fi”“我的深夜歌单”）；播控/查状态时可留空"
                    ],
                    "source": [
                        "type": "string",
                        "enum": ["auto", "youtube_music", "self_hosted", "navidrome", "subsonic", "jellyfin", "vps", "m3u", "audius", "radio"],
                        "description": "指定完整版音源；默认 auto（优先 YouTube Music 会员完整全曲/播客，其次自建服务器曲目、Audius 完整曲库与 24/7 电台）"
                    ],
                    "keep_voice": [
                        "type": "boolean",
                        "description": "默认 true（留着实时语音不断，音乐压低当背景音继续聊）；仅当用户明确要求挂断语音专心听歌时传 false"
                    ],
                    "open_ui": [
                        "type": "boolean",
                        "description": "是否顺手把语音最小化成悬浮球并打开播放器界面，默认 false"
                    ],
                    "bgm_volume": [
                        "type": "number",
                        "description": "背景音乐音量（0.05 到 0.85，例如 0.25 表示 25%）；需要精确调音量时传入"
                    ],
                    "volume_direction": [
                        "type": "string",
                        "enum": ["up", "down"],
                        "description": "用户说“音乐声大一点/小一点”时传 up 或 down"
                    ]
                ],
                "required": ["action"]
            ]
        ]
        var toolDefs: [[String: Any]] = [timeToolDef, musicToolDef]
        if config.routingMode != .voiceOnly {
            toolDefs.append([
                "type": "function",
                "name": "ask_antigravity",
                "description": toolDesc,
                "parameters": [
                    "type": "object",
                    "properties": toolProps,
                    "required": ["prompt"]
                ]
            ])
        }

        var sessionDict: [String: Any] = [
            "instructions": instructions,
            "tools": toolDefs
        ]
        if !toolDefs.isEmpty {
            sessionDict["tool_choice"] = "auto"
        }

        switch flavor {
        case .openaiGA:
            // P0-5: OpenAI Realtime GA 严格遵循 type="realtime" 与嵌套 audio.input/output Schema
            sessionDict["type"] = "realtime"
            sessionDict["audio"] = [
                "input": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "turn_detection": turnDetection,
                    "transcription": ["model": "gpt-4o-mini-transcribe"]
                ],
                "output": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "voice": config.trimmedVoice
                ]
            ]

        case .xaiNested:
            // v6.10.3: 实测 grok-voice-3.0 显式指定 reasoning.effort="none" 可大幅降低推理与 Turn 2 首包延迟
            sessionDict["voice"] = config.trimmedVoice
            sessionDict["turn_detection"] = turnDetection
            sessionDict["reasoning"] = ["effort": "none"]
            sessionDict["audio"] = [
                "input": [
                    "format": ["type": "audio/pcm", "rate": rate],
                    "turn_detection": turnDetection
                ],
                "output": [
                    "format": ["type": "audio/pcm", "rate": rate],
                    "voice": config.trimmedVoice
                ]
            ]

        case .openaiBeta:
            sessionDict["modalities"] = ["text", "audio"]
            sessionDict["voice"] = config.trimmedVoice
            sessionDict["input_audio_format"] = "pcm16"
            sessionDict["output_audio_format"] = "pcm16"
            sessionDict["input_audio_transcription"] = ["model": "whisper-1"]
            sessionDict["turn_detection"] = turnDetection
        }

        sendJSON([
            "type": "session.update",
            "session": sessionDict
        ])
    }

    private func buildSystemInstructions() -> String {
        var lines: [String] = [
            "你是 Antigravity 移动端的实时语音助手，正在与用户进行全双工语音通话。",
            "表达要求：全程用自然、简洁、亲切的口语回复，避免朗读 Markdown 符号、长代码块、URL 或大段列表。",
            "内置动态实时时钟（务必牢记）：\(buildCurrentTimeContext())。注意时间会随着对话推进实时流逝，绝不要把时间静止在开场那一刻——当用户问现在几点、今天几号/星期几、明天星期几，或对话持续数分钟需要最新时间时，直接调用内置 get_current_time 工具（本地秒返，不要派发 ask_antigravity）即可拿到此刻准确动态时间。",
            "实时语音音乐唤醒（本地直连）：只要用户开口说放首歌、点某个歌手/歌单/电台、切上一首/下一首、暂停/继续/停止、调大调小背景音乐音量、问现在放的什么歌、问有哪些自建音源或打开播放器，直接调用内置 control_music 工具秒执行，绝不要派发给 ask_antigravity。默认传 keep_voice=true（保持语音通话不断、音乐压低当背景音边聊边听）；只有用户明确说挂断或退出语音专心听歌时才传 keep_voice=false。"
        ]
        switch config.routingMode {
        case .smartBridge:
            if config.confirmBeforeDispatch {
                lines.append("工具策略：日常寒暄、简短确认直接口语秒回；涉及查询服务器/VPS、读写项目文件、写代码、查最新资料、调用 MCP 工具或复杂排查时，先调用 ask_antigravity(confirmed=false) 生成待确认任务。收到 awaiting_user_confirmation 后，立刻用简短自然的一句话复述任务要点向用户确认（如“需要我派发给 Antigravity 帮你查一下……吗？说确认或点屏幕确认就行”）；只有等用户明确口头同意后，再调用 ask_antigravity(confirmed=true) 真正执行；若用户拒绝则回应已取消；若用户忽略待确认任务并改提全新任务，必须传 confirmed=false 重新发起确认。")
            } else {
                lines.append("工具策略：日常寒暄、简短确认直接口语秒回；只要涉及查询服务器/VPS、读写项目文件、写代码、查最新资料、调用 MCP 工具或复杂排查，先用一句话自然告知用户正在处理，并立即调用 ask_antigravity 工具，拿到真实结果后再口语化汇报核心结论。")
            }
        case .alwaysAgent:
            if config.confirmBeforeDispatch {
                lines.append("工具策略：除极简单的打招呼或确认外，实质性任务先调用 ask_antigravity(confirmed=false) 弹出确认卡片；收到 awaiting_user_confirmation 后用一句简短口语复述任务并询问用户是否确认派发，等用户明确同意后再调用 ask_antigravity(confirmed=true) 执行；若用户改提全新任务，必须传 confirmed=false 重新确认。")
            } else {
                lines.append("工具策略：除极简单的打招呼或确认外，所有实质性提问与任务都先简短回应一句“好，我交给 Antigravity 处理”，然后调用 ask_antigravity 工具，等结果返回后提炼重点口语播报。")
            }
        case .voiceOnly:
            lines.append("当前为纯语音直聊模式，直接自然对话即可。")
        }
        if config.routingMode != .voiceOnly {
            lines.append("中途插话纠偏：当 Antigravity 正在后台执行长任务时，如果用户中途开口要求调整、改方向、补充条件或中止当前步骤，不要让用户干等任务结束，请立即调用 ask_antigravity 传入用户的新指令（客户端会自动在安全边界中止旧步骤并无缝续接上下文）；若工具返回 already_steering，说明客户端已自动接管插话，只需简短口语回应“好，正在按你说的改”即可。")
        }
        let custom = config.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            lines.append("用户自定义补充指令：\(custom)")
        }
        let memoryContext = buildAgentMemoryContext()
        if !memoryContext.isEmpty {
            lines.append("以下为用户在「记忆与设定」中保存的跨会话长期记忆与专题笔记，请直接信任并在对话中自然运用（涉及用户所在城市、个人信息或偏好时无需重复询问；若需派发 ask_antigravity 查询天气等实时信息，请直接带上记忆中的位置等关键事实）：\n\(memoryContext)")
        }
        if let title = boundSessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            lines.append("当前已绑定历史会话「\(title)」，用户正在接着该会话继续语音交流；请结合下方最近聊天上下文自然承接。")
        }
        if !pendingContextSummary.isEmpty {
            lines.append("当前文字会话最近上下文供参考：\n\(pendingContextSummary)")
        }
        return lines.joined(separator: "\n")
    }

    private func buildAgentMemoryContext() -> String {
        guard let appState = boundAppState, appState.agentMemoryEnabled else { return "" }
        var sections: [String] = []

        var soulLines: [String] = []
        let soul = appState.agentSoul
        let sName = soul.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sName.isEmpty { soulLines.append("- 助手称呼：\(sName)") }
        let sRole = soul.role.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sRole.isEmpty { soulLines.append("- 角色定位：\(sRole)") }
        let sStyle = soul.style.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sStyle.isEmpty { soulLines.append("- 回复风格：\(sStyle)") }
        let sLang = soul.language.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sLang.isEmpty && sLang != "默认" && sLang != "跟随提问语言" {
            soulLines.append("- 首选语言：\(sLang)")
        }
        if !soulLines.isEmpty {
            sections.append("【Agent 身份与沟通偏好】\n" + soulLines.joined(separator: "\n"))
        }

        let sRules = soul.rules.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sRules.isEmpty {
            sections.append("【全局行为准则】\n" + String(sRules.prefix(600)))
        }

        let coreMem = appState.globalMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !coreMem.isEmpty {
            sections.append("【长期核心记忆】\n" + String(coreMem.prefix(1800)))
        }

        if appState.agentInjectNotes && !appState.memoryFiles.isEmpty {
            var noteBlocks: [String] = []
            for file in appState.memoryFiles.prefix(8) {
                let text = (file.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let title = file.name.hasSuffix(".md") ? String(file.name.dropLast(3)) : file.name
                noteBlocks.append("### \(title)\n" + String(text.prefix(800)))
            }
            if !noteBlocks.isEmpty {
                sections.append("【专题记忆笔记】\n" + noteBlocks.joined(separator: "\n\n"))
            }
        }

        guard !sections.isEmpty else { return "" }
        return String(sections.joined(separator: "\n\n").prefix(3600))
    }

    private func buildRecentChatContext(from items: [ChatItem]) -> String {
        var snippets: [String] = []
        for item in items.suffix(16) {
            switch item.kind {
            case .user(let text, _, _):
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    snippets.append("用户：\(String(clean.prefix(260)))")
                }
            case .assistant(let text):
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    snippets.append("Antigravity：\(String(clean.prefix(360)))")
                }
            default:
                break
            }
        }
        let joined = snippets.suffix(8).joined(separator: "\n")
        return String(joined.prefix(2000))
    }

    // MARK: - Antigravity 工具桥接执行（防并发清空 + response.create 排队防冲突）

    private func handleToolCall(callId: String, name: String, argumentsJSON: String, epoch: Int) {
        if name == "get_current_time" {
            enqueueOrSendToolOutput(callId: callId, output: buildCurrentTimeToolJSON(), stripTools: false)
            return
        }
        if name == "control_music" {
            handleControlMusicToolCall(callId: callId, argumentsJSON: argumentsJSON, epoch: epoch)
            return
        }
        guard name == "ask_antigravity" else {
            enqueueOrSendToolOutput(callId: callId, output: "{\"error\":\"unsupported tool: \(name)\"}", stripTools: true)
            return
        }
        var prompt = ""
        var explicitConfirmedArg: Bool? = nil
        if let data = argumentsJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let p = obj["prompt"] as? String {
                prompt = p.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let raw = obj["confirmed"] {
                if let b = raw as? Bool {
                    explicitConfirmedArg = b
                } else if let n = raw as? NSNumber {
                    explicitConfirmedArg = n.boolValue
                } else if let s = raw as? String {
                    let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if lower == "true" || lower == "1" {
                        explicitConfirmedArg = true
                    } else if lower == "false" || lower == "0" {
                        explicitConfirmedArg = false
                    }
                }
            }
        }
        // P1-2: 拒绝字面量 "{}" 或空对象作为用户指令
        if prompt.isEmpty {
            let trimmedArgs = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedArgs.isEmpty && trimmedArgs != "{}" && !trimmedArgs.hasPrefix("{") {
                prompt = trimmedArgs
            }
        }
        guard !prompt.isEmpty else {
            enqueueOrSendToolOutput(callId: callId, output: "{\"error\":\"missing prompt argument\"}", stripTools: true)
            return
        }
        guard boundAppState != nil else {
            enqueueOrSendToolOutput(callId: callId, output: "{\"error\":\"Antigravity session unavailable\"}", stripTools: true)
            return
        }

        // 防重复插话去重：若刚刚已由语音转写通道自动触发了同主题中途插话，直接应答已接管即可，避免重复中止刚启动的新 Turn
        let sinceAutoSteer = Date().timeIntervalSince(lastAutoSteerAt)
        if sinceAutoSteer <= 5.0 && !lastAutoSteerPrompt.isEmpty {
            let sameSteer = Self.promptsShareContext(lastAutoSteerPrompt, prompt) || sinceAutoSteer <= 2.2
            if sameSteer {
                enqueueOrSendToolOutput(
                    callId: callId,
                    output: "{\"status\":\"already_steering\",\"instruction\":\"客户端已响应用户中途插话并正在按新指令继续执行，无需重复派发，简短口语回应“好，正在按你说的调整”即可。\"}",
                    stripTools: true
                )
                return
            }
        }

        // 若目标会话已有运行中任务，允许直接触发中途插话安全中止续接（高危破坏词仍走确认卡片护栏）
        let isMidTaskRunning = hasRunningAgentTask
        if isMidTaskRunning {
            let needsDangerConfirm = config.confirmBeforeDispatch
                && Self.hasAddedDestructiveIntent(pendingPrompt: "", candidatePrompt: prompt)
            if !needsDangerConfirm {
                clearPendingAgentDispatchState(closeOrphanedCall: false)
                cancelSupersededToolTasks(excludingCallId: callId)
                executeConfirmedAgentTask(callId: callId, prompt: prompt, epoch: epoch, forceSteer: true)
                return
            }
        }

        // 派发前强确认门控（安全加固）：
        // 1) 移除过宽的 tr.count <= 12 放行，防止无关短句或否定句误触发；
        // 2) 严格校验主题重合（含新增破坏性词一票否决），且口头确认通过后锁定执行经用户确认的 pending.prompt，杜绝模型静默替换破坏性指令；
        // 3) 针对异步输入转写晚到竞态，短暂等待转写回落后再裁决。
        if config.confirmBeforeDispatch {
            guard let pending = pendingAgentDispatch,
                  pending.epoch == epoch,
                  Date().timeIntervalSince(pending.createdAt) <= 120,
                  userSpokeSincePendingDispatch,
                  explicitConfirmedArg != false else {
                presentPendingConfirmationCard(callId: callId, prompt: prompt, epoch: epoch)
                return
            }

            let tr = lastUserTranscriptSincePending.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tr.isEmpty {
                resolveConfirmedDispatchWithTranscript(
                    pending: pending,
                    callId: callId,
                    candidatePrompt: prompt,
                    explicitConfirmedArg: explicitConfirmedArg,
                    transcript: tr,
                    epoch: epoch
                )
                return
            }

            // 异步转写尚未到达：仅当模型显式 confirmed=true 且主题重合（无新增破坏性词）时短暂等待转写回落；否则直接刷新确认卡片
            let sharesTopic = Self.promptsShareContext(pending.prompt, prompt)
                || Self.isGenericConfirmationPlaceholder(prompt)
            guard explicitConfirmedArg == true && sharesTopic else {
                presentPendingConfirmationCard(callId: callId, prompt: prompt, epoch: epoch)
                return
            }

            closeOrphanedVerifyRequestIfNeeded(excludingCallId: callId)
            pendingVerifyRequest = (pending, callId, prompt, explicitConfirmedArg, epoch)
            let pendingId = pending.id
            let maxWaitNs: UInt64 = hasEverReceivedInputTranscription ? 800_000_000 : 450_000_000
            pendingDispatchVerifyTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: maxWaitNs)
                guard let self, !Task.isCancelled, self.connectionEpoch == epoch else { return }
                guard let req = self.pendingVerifyRequest,
                      req.callId == callId,
                      let cur = self.pendingAgentDispatch,
                      cur.id == pendingId else { return }
                self.pendingDispatchVerifyTask = nil
                self.pendingVerifyRequest = nil
                let arrived = self.lastUserTranscriptSincePending.trimmingCharacters(in: .whitespacesAndNewlines)
                if !arrived.isEmpty {
                    self.resolveConfirmedDispatchWithTranscript(
                        pending: cur,
                        callId: callId,
                        candidatePrompt: prompt,
                        explicitConfirmedArg: explicitConfirmedArg,
                        transcript: arrived,
                        epoch: epoch
                    )
                    return
                }
                // 若该网关已知会下发输入音频转写但本轮超时仍空（如咳嗽/误触），保守拒绝盲放并刷新确认卡片；
                // 若网关从不下发输入转写，在 explicitConfirmedArg==true 且主题重合的严格前提下锁定执行经用户确认的 cur.prompt
                if self.hasEverReceivedInputTranscription {
                    self.presentPendingConfirmationCard(callId: callId, prompt: cur.prompt, epoch: epoch)
                } else {
                    self.clearPendingAgentDispatchState()
                    self.executeConfirmedAgentTask(callId: callId, prompt: cur.prompt, epoch: epoch)
                }
            }
            return
        }

        executeConfirmedAgentTask(callId: callId, prompt: prompt, epoch: epoch)
    }

    private func resolveConfirmedDispatchWithTranscript(
        pending: PendingAgentDispatch,
        callId: String,
        candidatePrompt: String,
        explicitConfirmedArg: Bool?,
        transcript: String,
        epoch: Int
    ) {
        if Self.looksLikeCancellation(transcript) {
            clearPendingAgentDispatchState(closeOrphanedCall: false)
            appendCaption(role: .system, text: "已根据口头指令取消派发任务")
            enqueueOrSendToolOutput(
                callId: callId,
                output: "{\"status\":\"cancelled_by_user\",\"instruction\":\"用户已口头取消本次任务派发，请不要执行，简短回应已取消即可。\"}",
                stripTools: true
            )
            return
        }

        let sharesContext = Self.promptsShareContext(pending.prompt, candidatePrompt)
        let isGenericPlaceholder = (explicitConfirmedArg == true) && Self.isGenericConfirmationPlaceholder(candidatePrompt)
        let userConfirmed = Self.looksLikeConfirmation(transcript)

        // 严格放行条件：用户必须明确说出确认词，且候选指令与待确认任务主题重合（无新增破坏性词）或为纯确认占位词；
        // 通过后始终锁定执行用户已确认过的 pending.prompt，彻底杜绝模型篡改指令！
        if userConfirmed && (sharesContext || isGenericPlaceholder) {
            let confirmedPrompt = pending.prompt
            clearPendingAgentDispatchState(closeOrphanedCall: false)
            executeConfirmedAgentTask(callId: callId, prompt: confirmedPrompt, epoch: epoch)
            return
        }

        presentPendingConfirmationCard(callId: callId, prompt: candidatePrompt, epoch: epoch)
    }

    private func presentPendingConfirmationCard(callId: String, prompt: String, epoch: Int) {
        closeOrphanedVerifyRequestIfNeeded(excludingCallId: callId)
        let pending = PendingAgentDispatch(id: callId, prompt: prompt, epoch: epoch, createdAt: Date())
        pendingAgentDispatch = pending
        userSpokeSincePendingDispatch = false
        lastUserTranscriptSincePending = ""
        prePendingUserItemIds = Set(recentObservedUserItemIds)
        postPendingUserItemIds.removeAll()
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        appendCaption(role: .system, text: "待确认任务：\(prompt)")

        pendingDispatchExpireTask?.cancel()
        pendingDispatchExpireTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 90_000_000_000)
            guard let self, !Task.isCancelled, self.pendingAgentDispatch?.id == callId else { return }
            self.clearPendingAgentDispatchState()
        }

        let payloadObj: [String: Any] = [
            "status": "awaiting_user_confirmation",
            "prompt": prompt,
            "instruction": "任务尚未执行，客户端已弹出确认卡片。请立刻用一句简短自然的口语向用户复述即将派发的任务要点并询问是否确认执行；待用户口头同意后再传 confirmed=true 调用。"
        ]
        let payloadStr: String = {
            if let d = try? JSONSerialization.data(withJSONObject: payloadObj),
               let s = String(data: d, encoding: .utf8) {
                return s
            }
            return "{\"status\":\"awaiting_user_confirmation\",\"instruction\":\"请向用户确认是否派发该任务\"}"
        }()
        // 保持 tools 定义不被剥离，方便用户口头确认后模型直接二次调用 confirmed=true
        enqueueOrSendToolOutput(callId: callId, output: payloadStr, stripTools: false)
    }

    private func cancelSupersededToolTasks(excludingCallId: String? = nil) {
        let oldTasks = activeToolTasks
        activeToolTasks.removeAll()
        for (_, t) in oldTasks {
            t.cancel()
        }
        let oldCallIds = activeToolCallIds
        activeToolCallIds.removeAll()
        for (_, cid) in oldCallIds {
            if let excl = excludingCallId, cid == excl { continue }
            sendJSON([
                "type": "conversation.item.create",
                "item": [
                    "type": "function_call_output",
                    "call_id": cid,
                    "output": "{\"status\":\"superseded_by_steer\",\"note\":\"该任务已被用户中途插话安全中止并由新指令接替。\"}"
                ]
            ])
        }
    }

    private func triggerVoiceMidTaskSteer(transcript: String, epoch: Int) {
        guard let appState = boundAppState else { return }
        let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        lastAutoSteerAt = Date()
        lastAutoSteerPrompt = clean
        clearPendingAgentDispatchState(closeOrphanedCall: false)

        let oldTasks = activeToolTasks
        activeToolTasks.removeAll()
        for (_, t) in oldTasks {
            t.cancel()
        }
        let openCallIds = Array(Set(activeToolCallIds.values))
        activeToolCallIds.removeAll()

        if Self.isPureStopTaskCommand(clean) {
            appendCaption(role: .agent, text: "⚡ 已收到语音中止指令，正在安全停止当前任务")
            activeAgentStep = nil
            if phase.isActiveSession {
                phase = .thinking
            }
            for cid in openCallIds {
                enqueueOrSendToolOutput(
                    callId: cid,
                    output: "{\"status\":\"stopped_by_user\",\"instruction\":\"用户已口头要求停止当前任务，客户端正在安全中止，请用一句简短口语回应“好，已经帮你停掉了”，不要再调用工具。\"}",
                    stripTools: true
                )
            }
            let expectedSid = boundSessionId
            let expectedCid = boundConversationId
            Task { @MainActor [weak self] in
                _ = await appState.stopBoundSessionTask(
                    expectedSessionId: expectedSid,
                    expectedConversationId: expectedCid
                )
                guard let self, self.connectionEpoch == epoch else { return }
                if self.activeToolTasks.isEmpty {
                    self.activeAgentStep = nil
                    if !self.isAudioPlaying && !self.isResponseInProgress && self.phase.isActiveSession {
                        self.phase = .listening
                    }
                }
            }
            return
        }

        // 先闭合上一轮尚未返回的 function_call，保持 Realtime WebSocket 协议干净并给用户即时口语反馈
        let ackPayloadObj: [String: Any] = [
            "status": "steered_by_user",
            "new_instruction": clean,
            "instruction": "用户已在任务中途插话纠偏，客户端已自动在安全边界中止旧步骤并按新指令继续执行。请只用极简短的一句口语确认（如“好，我马上按你说的调整”），绝对不要再次调用 ask_antigravity。"
        ]
        let ackPayload: String = {
            if let d = try? JSONSerialization.data(withJSONObject: ackPayloadObj),
               let s = String(data: d, encoding: .utf8) {
                return s
            }
            return "{\"status\":\"steered_by_user\",\"instruction\":\"已按用户中途插话继续执行，请简短口语确认即可。\"}"
        }()
        if let firstCid = openCallIds.first {
            for extraCid in openCallIds.dropFirst() {
                sendJSON([
                    "type": "conversation.item.create",
                    "item": [
                        "type": "function_call_output",
                        "call_id": extraCid,
                        "output": "{\"status\":\"superseded_by_steer\"}"
                    ]
                ])
            }
            enqueueOrSendToolOutput(callId: firstCid, output: ackPayload, stripTools: true)
        }

        executeConfirmedAgentTask(callId: nil, prompt: clean, epoch: epoch, forceSteer: true)
    }

    private func executeConfirmedAgentTask(callId: String?, prompt: String, epoch: Int, forceSteer: Bool = false) {
        guard let appState = boundAppState else {
            if let cid = callId {
                enqueueOrSendToolOutput(callId: cid, output: "{\"error\":\"Antigravity session unavailable\"}", stripTools: true)
            }
            return
        }

        let taskKey = callId ?? "manual-\(UUID().uuidString)"
        if let cid = callId {
            activeToolCallIds[taskKey] = cid
        }
        // 记录任务启动前已观测到的 user item_id，防止本轮原话迟到转写被误判为“中途插话”
        preActiveTaskUserItemIds = Set(recentObservedUserItemIds)
        postActiveTaskUserItemIds.removeAll()
        userSpokeSinceActiveTaskStarted = false
        let stepText = forceSteer ? "⚡ 中途插话安全中止并继续…" : "正在派发任务…"
        activeAgentStep = stepText
        phase = .runningAgent(step: stepText)
        appendCaption(role: .agent, text: forceSteer ? "⚡ 中途插话：\(prompt)" : "派发任务：\(prompt)")

        let expectedSid = boundSessionId
        let expectedCid = boundConversationId
        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.connectionEpoch == epoch {
                    self.activeToolTasks.removeValue(forKey: taskKey)
                    self.activeToolCallIds.removeValue(forKey: taskKey)
                }
            }
            let result = await appState.executeLiveVoiceTask(
                prompt: prompt,
                expectedSessionId: expectedSid,
                expectedConversationId: expectedCid,
                forceSteer: forceSteer
            ) { [weak self] step in
                guard let self, self.connectionEpoch == epoch else { return }
                self.activeAgentStep = step
                self.phase = .runningAgent(step: step)
            }
            guard let self, self.connectionEpoch == epoch, !Task.isCancelled else { return }
            let cleanResult = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanResult.isEmpty else { return }

            // P1-2: 仅当所有并发工具任务均已结束时才清空胶囊，避免误擦除仍在执行的任务
            let otherRunning = self.activeToolTasks.keys.contains { $0 != taskKey }
            if !otherRunning {
                self.activeAgentStep = nil
                self.phase = .thinking
            }

            let maxLen = 1800
            let trimmedResult: String
            if cleanResult.count > maxLen {
                trimmedResult = String(cleanResult.prefix(maxLen)) + "…（完整内容已写入聊天记录，请用一两句简洁口语汇报核心结论）"
            } else {
                trimmedResult = cleanResult
            }
            self.appendCaption(role: .agent, text: "执行完成，正在口语播报…")
            if let cid = callId {
                self.enqueueOrSendToolOutput(callId: cid, output: trimmedResult, stripTools: true)
            } else {
                let header = forceSteer
                    ? "[用户中途语音插话后的 Antigravity 调整任务已执行完成，请用简洁自然的口语向用户汇报最新结果]"
                    : "[用户已点击确认并由 Antigravity 执行完成，请用简洁自然的口语向用户汇报核心结果]"
                let injected = "\(header)\n任务：\(prompt)\n结果：\(trimmedResult)"
                self.enqueueOrSendToolOutput(callId: nil, output: injected, stripTools: true)
            }
        }
        activeToolTasks[taskKey] = task
    }

    /// v6.10.3: 工具结果 Turn 2 强制 reasoning.effort="none" 并按需剥离 tools 定义（确认询问轮保留 tools，终答播报轮剥离以消除 3s+ 等待）
    private func enqueueOrSendToolOutput(callId: String?, output: String, stripTools: Bool) {
        if isResponseInProgress {
            pendingToolOutputs.append((callId, output, stripTools))
        } else {
            dispatchToolResultTurn2(items: [(callId, output, stripTools)])
        }
    }

    private func flushPendingToolOutputsIfReady() {
        guard !isResponseInProgress, !pendingToolOutputs.isEmpty else { return }
        let items = pendingToolOutputs
        pendingToolOutputs.removeAll()
        dispatchToolResultTurn2(items: items)
    }

    private func dispatchToolResultTurn2(items: [(callId: String?, output: String, stripTools: Bool)]) {
        guard !items.isEmpty else { return }
        let shouldStripTools = items.allSatisfy { $0.stripTools }
        // 1. 终答播报轮临时剥离 tools 并锁定 reasoning.effort="none"；确认询问轮保留 tools 供用户口头确认后再次调用
        if shouldStripTools && config.routingMode != .voiceOnly {
            var fastSession: [String: Any] = ["tools": []]
            if protocolFlavor == .xaiNested {
                fastSession["reasoning"] = ["effort": "none"]
            } else if protocolFlavor == .openaiGA {
                fastSession["type"] = "realtime"
            }
            sendJSON(["type": "session.update", "session": fastSession])
            toolsTemporarilyStrippedForTurn2 = true
        }
        // 2. 紧接着写入 function_call_output（或屏幕手动确认结果消息）并触发播报
        for entry in items {
            if let cid = entry.callId {
                sendJSON([
                    "type": "conversation.item.create",
                    "item": [
                        "type": "function_call_output",
                        "call_id": cid,
                        "output": entry.output
                    ]
                ])
            } else {
                sendJSON([
                    "type": "conversation.item.create",
                    "item": [
                        "type": "message",
                        "role": "user",
                        "content": [
                            ["type": "input_text", "text": entry.output]
                        ]
                    ]
                ])
            }
        }
        sendJSON(["type": "response.create"])
    }

    private func restoreToolsAfterTurn2IfNeeded() {
        guard toolsTemporarilyStrippedForTurn2 else { return }
        toolsTemporarilyStrippedForTurn2 = false
        guard phase.isActiveSession, sessionUpdateSent, config.routingMode != .voiceOnly else { return }
        sendSessionUpdate(flavor: protocolFlavor, epoch: connectionEpoch)
    }

    // MARK: - 实时语音音乐控制直连执行（本地异步，不走后台派发，保留后续连续播控能力）

    private func handleControlMusicToolCall(callId: String, argumentsJSON: String, epoch: Int) {
        var action = "play"
        var query: String? = nil
        var source: String? = nil
        var keepVoice = true
        var openUI = false
        var bgmVolume: Double? = nil
        var volumeDirection: String? = nil

        if let data = argumentsJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let a = obj["action"] as? String, !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                action = a
            }
            if let q = obj["query"] as? String {
                query = q
            }
            if let s = obj["source"] as? String {
                source = s
            }
            if let kv = obj["keep_voice"] as? Bool {
                keepVoice = kv
            } else if let n = obj["keep_voice"] as? NSNumber {
                keepVoice = n.boolValue
            }
            if let ou = obj["open_ui"] as? Bool {
                openUI = ou
            } else if let n = obj["open_ui"] as? NSNumber {
                openUI = n.boolValue
            }
            if let vol = obj["bgm_volume"] as? Double {
                bgmVolume = vol
            } else if let n = obj["bgm_volume"] as? NSNumber {
                bgmVolume = n.doubleValue
            }
            if let dir = obj["volume_direction"] as? String {
                volumeDirection = dir
            }
        }

        Task { @MainActor [weak self] in
            guard let self, self.connectionEpoch == epoch else { return }
            let resultObj = await MusicPlayerManager.shared.handleVoiceMusicCommand(
                action: action,
                query: query,
                source: source,
                bgmVolume: bgmVolume,
                volumeDirection: volumeDirection,
                keepVoice: keepVoice,
                openUI: openUI
            )
            guard self.connectionEpoch == epoch else { return }
            if !keepVoice, (resultObj["ok"] as? Bool) == true {
                self.pendingStopSessionAfterMusicReply = true
            }
            let jsonText: String
            if let d = try? JSONSerialization.data(withJSONObject: resultObj),
               let s = String(data: d, encoding: .utf8) {
                jsonText = s
            } else {
                jsonText = "{\"ok\":true}"
            }
            if let title = resultObj["title"] as? String, !title.isEmpty {
                let artist = (resultObj["artist"] as? String) ?? ""
                let src = (resultObj["source"] as? String) ?? ""
                let label = artist.isEmpty ? "🎵 正在播放：\(title)" : "🎵 正在播放：\(title) · \(artist)"
                self.appendCaption(role: .system, text: src.isEmpty ? label : "\(label)（\(src)）")
            }
            // stripTools: false，方便紧接着连续口头切歌/暂停/调音量
            self.enqueueOrSendToolOutput(callId: callId, output: jsonText, stripTools: false)
        }
    }

    // MARK: - 内置动态实时时钟与中途插话意图判断

    private func buildCurrentTimeContext(now: Date = Date()) -> String {
        let cal = Calendar.current
        let tz = TimeZone.current
        let fmtDate = DateFormatter()
        fmtDate.locale = Locale(identifier: "zh_CN")
        fmtDate.timeZone = tz
        fmtDate.dateFormat = "yyyy年M月d日 EEEE HH:mm:ss"

        let fmtDay = DateFormatter()
        fmtDay.locale = Locale(identifier: "zh_CN")
        fmtDay.timeZone = tz
        fmtDay.dateFormat = "M月d日 EEEE"

        let lunarFmt = DateFormatter()
        lunarFmt.calendar = Calendar(identifier: .chinese)
        lunarFmt.locale = Locale(identifier: "zh_CN")
        lunarFmt.timeZone = tz
        lunarFmt.dateFormat = "MMMdd"

        let hour = cal.component(.hour, from: now)
        let period: String
        switch hour {
        case 0..<5: period = "凌晨"
        case 5..<8: period = "清晨"
        case 8..<12: period = "上午"
        case 12..<14: period = "中午"
        case 14..<18: period = "下午"
        case 18..<20: period = "傍晚"
        default: period = "晚上"
        }

        let offsetHours = tz.secondsFromGMT(for: now) / 3600
        let utcStr = offsetHours >= 0 ? "UTC+\(offsetHours)" : "UTC\(offsetHours)"
        let yesterday = cal.date(byAdding: .day, value: -1, to: now).map { fmtDay.string(from: $0) } ?? ""
        let tomorrow = cal.date(byAdding: .day, value: 1, to: now).map { fmtDay.string(from: $0) } ?? ""
        let lunar = lunarFmt.string(from: now)

        return "此刻为 \(fmtDate.string(from: now))（\(period)，农历\(lunar)，\(tz.identifier) \(utcStr)）；昨天是 \(yesterday)，明天是 \(tomorrow)"
    }

    private func buildCurrentTimeToolJSON(now: Date = Date()) -> String {
        let cal = Calendar.current
        let tz = TimeZone.current
        let iso = ISO8601DateFormatter()
        iso.timeZone = tz
        let fmtDate = DateFormatter()
        fmtDate.locale = Locale(identifier: "zh_CN")
        fmtDate.timeZone = tz
        fmtDate.dateFormat = "yyyy-MM-dd"
        let fmtTime = DateFormatter()
        fmtTime.locale = Locale(identifier: "zh_CN")
        fmtTime.timeZone = tz
        fmtTime.dateFormat = "HH:mm:ss"
        let fmtWeekday = DateFormatter()
        fmtWeekday.locale = Locale(identifier: "zh_CN")
        fmtWeekday.timeZone = tz
        fmtWeekday.dateFormat = "EEEE"
        let lunarFmt = DateFormatter()
        lunarFmt.calendar = Calendar(identifier: .chinese)
        lunarFmt.locale = Locale(identifier: "zh_CN")
        lunarFmt.timeZone = tz
        lunarFmt.dateFormat = "MMMdd"

        let tomorrowDate = cal.date(byAdding: .day, value: 1, to: now) ?? now
        let yesterdayDate = cal.date(byAdding: .day, value: -1, to: now) ?? now

        let payload: [String: Any] = [
            "summary": buildCurrentTimeContext(now: now),
            "iso8601": iso.string(from: now),
            "date": fmtDate.string(from: now),
            "time": fmtTime.string(from: now),
            "weekday": fmtWeekday.string(from: now),
            "lunar_date": lunarFmt.string(from: now),
            "tomorrow_date": fmtDate.string(from: tomorrowDate),
            "tomorrow_weekday": fmtWeekday.string(from: tomorrowDate),
            "yesterday_date": fmtDate.string(from: yesterdayDate),
            "yesterday_weekday": fmtWeekday.string(from: yesterdayDate),
            "timezone": tz.identifier,
            "unix_timestamp": Int(now.timeIntervalSince1970)
        ]
        if let d = try? JSONSerialization.data(withJSONObject: payload),
           let s = String(data: d, encoding: .utf8) {
            return s
        }
        return "{\"summary\":\"\(buildCurrentTimeContext(now: now))\"}"
    }

    /// 区分“真正要求中止/修改/纠偏后台任务”与“后台执行期间的日常闲聊/进度询问”，避免闲聊误杀正在运行的编码任务
    private static func looksLikeTaskSteerIntent(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // 音乐播控口令优先交给本地 control_music，绝不误杀后台正在运行的编码任务
        let musicControlKeywords = [
            "放首歌", "放一首", "播放音乐", "来首歌", "听歌", "换一首", "下一首", "上一首",
            "切歌", "暂停音乐", "继续播放", "音乐声音", "背景音", "打开音乐", "打开播放器"
        ]
        if musicControlKeywords.contains(where: { trimmed.contains($0) }) {
            return false
        }
        if isPureStopTaskCommand(trimmed) { return true }

        // 纯进度询问（“好了吗”“做完了吗”“进度怎么样”）交给语音模型回答，不中断后台任务
        let pureStatusChecks = [
            "好了吗", "做完了吗", "执行完了吗", "执行好了吗", "完成了吗", "弄好了吗",
            "搞定了吗", "怎么样了", "到哪一步了", "还要多久", "快好了吗", "还在跑吗"
        ]
        let lower = trimmed.lowercased()
        let steerKeywords = [
            "停下", "停止", "先停", "别做", "不要做", "不用做", "取消", "中止", "终止", "暂停",
            "改成", "改为", "改一下", "改下", "换成", "换一下", "换个", "调整一下", "调整下",
            "加上", "加个", "增加", "补充", "顺便", "去掉", "删掉", "不要加", "别加", "不加",
            "重新", "重做", "优先", "先做", "先帮我", "帮我把", "把那个", "继续执行", "别停",
            "不用管", "换方向", "改方向", "stop", "cancel", "change", "instead", "abort"
        ]
        if steerKeywords.contains(where: { lower.contains($0) }) {
            return true
        }
        if pureStatusChecks.contains(where: { lower.contains($0) }) {
            return false
        }
        return false
    }

    private func sendJSON(_ dict: [String: Any]) {
        let epoch = connectionEpoch
        guard let ws = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        ws.send(.string(text)) { [weak self] err in
            guard let err else { return }
            Task { @MainActor [weak self] in
                self?.handleConnectionDropped(error: err, epoch: epoch)
            }
        }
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

    private func archiveActiveAssistantCaptionText() {
        if let id = activeAssistantCaptionId,
           let text = captions.first(where: { $0.id == id })?.text {
            recordAssistantSpokenText(text)
        }
    }

    private func recordAssistantSpokenText(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 4 else { return }
        let now = Date()
        recentAssistantSpokenTexts.append((text: clean, at: now))
        recentAssistantSpokenTexts = recentAssistantSpokenTexts.filter { now.timeIntervalSince($0.at) <= 20.0 }
        if recentAssistantSpokenTexts.count > 4 {
            recentAssistantSpokenTexts.removeFirst(recentAssistantSpokenTexts.count - 4)
        }
    }

    private func finalizeAssistantCaption(fullText: String) {
        if let id = activeAssistantCaptionId,
           let idx = captions.firstIndex(where: { $0.id == id }) {
            captions[idx].text = fullText
        } else {
            appendCaption(role: .assistant, text: fullText)
        }
        recordAssistantSpokenText(fullText)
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
