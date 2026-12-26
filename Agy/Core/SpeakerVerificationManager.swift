import Foundation
import Combine
import UIKit

// MARK: - iOS 15 轻量版声纹门禁空实现（不依赖 CoreML specVersion=7 模型，保留 Face ID / 密码应用锁）

struct SpeakerVerificationConfig: Codable, Equatable {
    var schemaVersion: Int? = 6
    var enabled: Bool = false
    var threshold: Double = 0.38
    var graceWindowSeconds: Double = 12.0
    var protectSensitiveAccess: Bool = false
    var requireVerificationOnWake: Bool = false
    var sensitiveAccessTrustSeconds: Double = 300.0
}

enum SensitiveAccessTarget: String, Identifiable {
    case settings
    case accounts
    case envVars
    case terminal
    case agentMemory
    case voiceSettings
    case appWake

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .settings: return "系统设置"
        case .accounts: return "账户信息"
        case .envVars: return "环境变量"
        case .terminal: return "VPS 远程终端"
        case .agentMemory: return "记忆与设定"
        case .voiceSettings: return "语音设置"
        case .appWake: return "唤醒解锁"
        }
    }

    var isBlockingWake: Bool { self == .appWake }

    var promptPhrase: String { "" }
}

struct SensitiveAccessGateRequest: Identifiable {
    let id = UUID()
    let target: SensitiveAccessTarget
    let onAuthorized: @MainActor () -> Void
}

struct VoiceprintCheckLog: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let source: String
    let passed: Bool
    let fusedScore: Float
    let centroidScore: Float
    let maxTemplateScore: Float
    let threshold: Float
    let bucketFrames: Int
    let inferMs: Double
}

struct VoiceprintTemplate: Codable, Identifiable, Equatable {
    let id: String
    let phraseIndex: Int
    let phraseText: String
    let durationSeconds: Double
    let embedding: [Float]
    let createdAt: Date
}

struct VoiceprintProfile: Codable, Equatable {
    static let currentVersion: Int = 4
    static let currentModelId: String = "disabled_ios15"
    var version: Int = currentVersion
    var modelId: String = currentModelId
    var embeddingDim: Int = 192
    var templates: [VoiceprintTemplate] = []
    var centroid: [Float] = []
    var totalSpeechSeconds: Double = 0
    var updatedAt: Date = Date()
}

struct VoiceprintEnrollmentPhrase: Identifiable, Equatable {
    let id: Int
    let text: String
    let hint: String
    static let defaults: [VoiceprintEnrollmentPhrase] = []
}

struct SpeakerInferenceMetrics: Equatable {
    var coldLoadMs: Double = 0
    var warmupMs: Double = 0
    var lastFbankMs: Double = 0
    var lastInferenceMs: Double = 0
    var lastBucketFrames: Int = 0
    var totalInferences: Int = 0
    var computeUnitLabel: String = "iOS 15 已停用"
}

/// 零开销音频直通门禁：iOS 15 轻量版直接放行所有麦克风分片
final class SpeakerVerificationGate: @unchecked Sendable {
    var onAsyncWakeup: (() -> Void)? = nil
    var onSpeechCandidateDetected: ((Bool) -> Void)? = nil
    var onVerificationEvent: ((VoiceprintCheckLog, SpeakerInferenceMetrics) -> Void)? = nil

    var isEffectivelyEnabled: Bool { false }

    func resetSession() {}
    func reset() {}
    func setAssistantSpeaking(_ speaking: Bool) {}
    func setPlaybackLevel(_ level: Float) {}
    func closeTurnForAssistantReply() {}
    func setBackgroundMusicCoexistence(active: Bool, onBuiltInSpeaker: Bool) {}
    func hasRecentOwnerVerification(within seconds: Double) -> Bool { true }
    func drainReadyBurst() -> (chunks: [Data], normLevel: Float)? { nil }

    func processChunk(
        _ chunk: Data,
        sampleRate: Double,
        normLevel: Float,
        rawRMS: Float? = nil,
        cleanSamples16k: [Float]? = nil
    ) -> [Data] {
        [chunk]
    }
}

@MainActor
final class SpeakerVerificationManager: ObservableObject {
    static let shared = SpeakerVerificationManager()

    let realtimeGate = SpeakerVerificationGate()

    @Published var config = SpeakerVerificationConfig()
    @Published private(set) var profile: VoiceprintProfile? = nil
    @Published private(set) var isModelReady: Bool = false
    @Published private(set) var modelLoadError: String? = "iOS 15 轻量版已停用端侧声纹模型（请使用 Face ID / 密码应用锁）"
    @Published private(set) var inferenceMetrics = SpeakerInferenceMetrics()

    @Published private(set) var lastRealtimeScore: Float? = nil
    @Published private(set) var lastRealtimePassed: Bool = true
    @Published private(set) var filteredNonOwnerCount: Int = 0
    @Published private(set) var lastFilteredAt: Date? = nil
    @Published private(set) var showTransientFilteredAlert: Bool = false
    @Published private(set) var recentCheckLogs: [VoiceprintCheckLog] = []

    @Published private(set) var isRecordingEnrollment: Bool = false
    @Published private(set) var activePhraseIndex: Int? = nil
    @Published private(set) var isRecordingLiveTest: Bool = false
    @Published private(set) var isRecordingGateVerify: Bool = false
    @Published private(set) var isProcessingEmbedding: Bool = false
    @Published private(set) var recordingLevel: CGFloat = 0
    @Published private(set) var recordingElapsedSeconds: Double = 0
    @Published private(set) var draftTemplates: [Int: VoiceprintTemplate] = [:]
    @Published private(set) var enrollmentStatusMessage: String? = nil
    @Published private(set) var liveTestResult: (passed: Bool, score: Float, message: String)? = nil

    @Published private(set) var sensitiveGateRequest: SensitiveAccessGateRequest? = nil
    @Published private(set) var gateVerifyResult: (passed: Bool, score: Float, message: String)? = nil
    @Published private(set) var gateFailureCount: Int = 0

    var isEnrolled: Bool { false }
    var isLegacyProfileVersion: Bool { false }
    var isEffectivelyActive: Bool { false }
    var draftTotalSpeechSeconds: Double { 0 }
    var canSaveDraftEnrollment: Bool { false }

    func preloadModelInBackground(priority: TaskPriority = .utility) {}
    func resetRealtimeStats() {}
    func handleAppEnteredBackground() {}
    func triggerWakeVerificationIfNeeded(isAppLockActive: Bool) {}

    func requestSensitiveAccess(target: SensitiveAccessTarget, onAuthorized: @escaping @MainActor () -> Void) {
        onAuthorized()
    }

    func cancelSensitiveGate() {
        sensitiveGateRequest = nil
    }

    func startGateVerifyRecording() async {}
    func stopGateVerifyAndEvaluate() async {}
    func verifySensitiveGateWithFallback() async -> Bool {
        sensitiveGateRequest?.onAuthorized()
        sensitiveGateRequest = nil
        return true
    }

    func loadDraftFromSavedProfile() {}
    func startPhraseRecording(phraseIndex: Int) async {}
    func stopPhraseRecordingAndExtract() async {}
    func saveDraftEnrollment(enableAfterSave: Bool = true) -> Bool { false }
    func startLiveTestRecording() async {}
    func stopLiveTestAndVerify() async {}
    func cancelRecording() {}
    func clearVoiceprint() {}
    func setEnabled(_ enabled: Bool) { config.enabled = false }
    func setThreshold(_ threshold: Double) {}
    func setProtectSensitiveAccess(_ enabled: Bool) {}
    func setRequireVerificationOnWake(_ enabled: Bool) {}
}
