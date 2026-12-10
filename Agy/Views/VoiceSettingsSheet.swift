import SwiftUI
import UIKit

/// 实时语音 Live、自定义 TTS 朗读与 STT 语音转录配置页（兼容 xAI Grok Voice / OpenAI Realtime / 硅基流动 / Groq / Fish Audio / 本地网关）
struct VoiceSettingsSheet: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var speech = SpeechManager.shared
    @ObservedObject private var live = RealtimeVoiceManager.shared
    @ObservedObject private var speakerVerify = SpeakerVerificationManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.dismiss) private var dismiss
    var embedded: Bool = false
    var onClose: (() -> Void)? = nil

    @State private var tab: Int // 0 = 实时语音 Live, 1 = TTS 朗读, 2 = STT 语音转录, 3 = 声纹门禁
    @State private var showClearVoiceprintAlert = false

    private enum CallConflictAction: Identifiable {
        case sttTest
        case ttsTest
        case voiceprintPhrase(Int)
        case voiceprintLiveTest

        var id: String {
            switch self {
            case .sttTest: return "stt"
            case .ttsTest: return "tts"
            case .voiceprintPhrase(let idx): return "vp-\(idx)"
            case .voiceprintLiveTest: return "vp-test"
            }
        }
    }
    @State private var pendingCallConflict: CallConflictAction? = nil

    // 实时语音 Live 草稿状态
    @State private var liveDraft = RealtimeVoiceConfig()
    @State private var liveKey = ""
    @State private var showLiveKey = false
    @State private var loadingLiveModels = false
    @State private var liveModelsError: String? = nil
    @State private var testingLiveWS = false
    @State private var liveTestStatus: (ok: Bool, text: String)? = nil

    // TTS 草稿状态
    @State private var ttsDraft = CustomTTSConfig()
    @State private var ttsKey = ""
    @State private var showTTSKey = false
    @State private var sampleText = "你好，这是 Antigravity 自定义语音朗读测试。"
    @State private var testingTTS = false
    @State private var ttsTestStatus: (ok: Bool, text: String)? = nil

    // STT 草稿状态
    @State private var sttDraft = CustomSTTConfig()
    @State private var sttKey = ""
    @State private var showSTTKey = false
    @State private var testingSTTRecording = false
    @State private var testingSTTUploading = false
    @State private var sttTestStatus: (ok: Bool, text: String)? = nil

    @State private var dirty = false
    @State private var didLoad = false
    @State private var showUnsavedAlert = false
    @State private var sttLocaleDraft = "zh-CN"
    @State private var showLiveModelPicker = false
    @State private var liveModelSearch = ""

    init(embedded: Bool = false, initialTab: Int = 0, onClose: (() -> Void)? = nil) {
        self.embedded = embedded
        self.onClose = onClose
        _tab = State(initialValue: initialTab)
    }

    private struct LivePreset: Identifiable {
        let id: String
        let title: String
        let baseURL: String
        let model: String
        let voice: String
    }

    private static let livePresets: [LivePreset] = [
        LivePreset(id: "openai-rt", title: "OpenAI Realtime", baseURL: "https://api.openai.com/v1", model: "gpt-realtime", voice: "alloy"),
        LivePreset(id: "openai-4o-rt", title: "OpenAI 4o-realtime", baseURL: "https://api.openai.com/v1", model: "gpt-4o-realtime-preview", voice: "coral"),
        LivePreset(id: "xai-grok", title: "xAI Grok Voice", baseURL: "https://api.x.ai/v1", model: "grok-voice-latest", voice: "Ara")
    ]

    private static let liveQuickVoices = ["Ara", "Rex", "Sal", "Eve", "Leo", "Una", "alloy", "coral", "verse", "shimmer"]

    private struct TTSPreset: Identifiable {
        let id: String
        let title: String
        let baseURL: String
        let model: String
        let voice: String
        let format: String
    }

    private struct STTPreset: Identifiable {
        let id: String
        let title: String
        let baseURL: String
        let model: String
    }

    private static let ttsPresets: [TTSPreset] = [
        TTSPreset(id: "openai-4o", title: "OpenAI 4o-mini-tts", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini-tts", voice: "coral", format: "mp3"),
        TTSPreset(id: "openai-tts1", title: "OpenAI tts-1", baseURL: "https://api.openai.com/v1", model: "tts-1", voice: "nova", format: "mp3"),
        TTSPreset(id: "sf-cosy", title: "硅基流动 CosyVoice2", baseURL: "https://api.siliconflow.cn/v1", model: "FunAudioLLM/CosyVoice2-0.5B", voice: "FunAudioLLM/CosyVoice2-0.5B:alex", format: "mp3"),
        TTSPreset(id: "sf-fish", title: "硅基流动 FishSpeech", baseURL: "https://api.siliconflow.cn/v1", model: "fishaudio/fish-speech-1.5", voice: "fishaudio/fish-speech-1.5:alex", format: "mp3"),
        TTSPreset(id: "local-kokoro", title: "本地 Edge / Kokoro", baseURL: "http://127.0.0.1:8880/v1", model: "kokoro", voice: "zf_xiaoxiao", format: "mp3")
    ]

    private static let sttPresets: [STTPreset] = [
        STTPreset(id: "openai-4o", title: "OpenAI 4o-transcribe", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini-transcribe"),
        STTPreset(id: "openai-whisper", title: "OpenAI whisper-1", baseURL: "https://api.openai.com/v1", model: "whisper-1"),
        STTPreset(id: "groq-v3", title: "Groq Whisper V3 Turbo", baseURL: "https://api.groq.com/openai/v1", model: "whisper-large-v3-turbo"),
        STTPreset(id: "sf-sensevoice", title: "硅基流动 SenseVoice", baseURL: "https://api.siliconflow.cn/v1", model: "FunAudioLLM/SenseVoiceSmall")
    ]

    private static let sttLanguages: [(id: String, label: String)] = [
        ("auto", "自动检测"),
        ("zh", "中文 (zh)"),
        ("en", "English (en)"),
        ("ja", "日本語 (ja)"),
        ("ko", "한국어 (ko)")
    ]

    private static let audioFormats = ["mp3", "wav", "aac", "flac"]

    private func attemptClose() {
        if dirty {
            showUnsavedAlert = true
        } else {
            closeSelf()
        }
    }

    private func closeSelf() {
        if testingSTTRecording {
            speech.cancelRecording()
            testingSTTRecording = false
        }
        speakerVerify.cancelRecording()
        if let onClose { onClose() } else { dismiss() }
    }

    @ViewBuilder
    var body: some View {
        if embedded {
            voiceBody
        } else {
            NavigationStack {
                voiceBody
            }
        }
    }

    private var voiceBody: some View {
            VStack(spacing: 0) {
                Picker("模块", selection: $tab) {
                    Text("实时语音").tag(0)
                    Text("声纹门禁").tag(3)
                    Text("朗读 TTS").tag(1)
                    Text("转录 STT").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                if tab == 0 {
                    liveForm
                } else if tab == 3 {
                    voiceprintForm
                } else if tab == 1 {
                    ttsForm
                } else {
                    sttForm
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("语音服务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            attemptClose()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 15, weight: .semibold))
                                Text("返回")
                            }
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        saveAll()
                    } label: {
                        Text("保存")
                            .fontWeight(dirty ? .bold : .semibold)
                    }
                }
            }
            .interactiveDismissDisabled(dirty)
            .alert("有未保存的语音配置", isPresented: $showUnsavedAlert) {
                Button("保存并离开") {
                    saveAll()
                    closeSelf()
                }
                Button("放弃修改", role: .destructive) {
                    dirty = false
                    closeSelf()
                }
                Button("继续编辑", role: .cancel) {}
            } message: {
                Text("你刚刚修改了语音参数，尚未点击保存。")
            }
            .sheet(isPresented: $showLiveModelPicker) {
                liveModelSearchSheet
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .onAppear {
                guard !didLoad else { return }
                didLoad = true
                loadFromManager()
                speakerVerify.loadDraftFromSavedProfile()
            }
            .onChange(of: tab) { _ in
                if testingSTTRecording {
                    speech.cancelRecording()
                    testingSTTRecording = false
                }
                if speakerVerify.isRecordingEnrollment || speakerVerify.isRecordingLiveTest {
                    speakerVerify.cancelRecording()
                }
            }
            .onChange(of: speech.isRecording) { rec in
                if !rec && testingSTTRecording {
                    testingSTTRecording = false
                }
            }
            .onDisappear {
                if testingSTTRecording {
                    speech.cancelRecording()
                    testingSTTRecording = false
                }
                speakerVerify.cancelRecording()
            }
            .alert("清除机主声纹？", isPresented: $showClearVoiceprintAlert) {
                Button("取消", role: .cancel) {}
                Button("确认清除", role: .destructive) {
                    speakerVerify.clearVoiceprint()
                    state.showToast("已清除声纹并关闭声纹门禁")
                }
            } message: {
                Text("将从本机 Keychain 删除全部已注册的声纹模板与质心向量，并自动关闭声纹门禁。")
            }
            .alert(
                "实时语音通话进行中",
                isPresented: Binding(
                    get: { pendingCallConflict != nil },
                    set: { if !$0 { pendingCallConflict = nil } }
                ),
                presenting: pendingCallConflict
            ) { action in
                Button("挂断通话并继续", role: .destructive) {
                    Task {
                        await live.stopSessionAndAwaitAudioTeardown(force: true)
                        await executeAfterResolvingCallConflict(action)
                    }
                }
                Button("保持通话", role: .cancel) {}
            } message: { _ in
                Text("当前有正在进行的实时语音通话（含悬浮通话），录音或试听会占用音频通道。是否先挂断当前通话并继续？")
            }
    }

    private func executeAfterResolvingCallConflict(_ action: CallConflictAction) async {
        switch action {
        case .sttTest:
            await startSTTTestRecording()
        case .ttsTest:
            await executeTTSTest()
        case .voiceprintPhrase(let idx):
            await speakerVerify.startPhraseRecording(phraseIndex: idx)
        case .voiceprintLiveTest:
            await speakerVerify.startLiveTestRecording()
        }
    }

    private func loadFromManager() {
        liveDraft = live.config
        liveKey = live.apiKey
        ttsDraft = speech.ttsConfig
        ttsKey = speech.ttsAPIKey
        sttDraft = speech.sttConfig
        sttKey = speech.sttAPIKey
        sttLocaleDraft = speech.localeId
        dirty = false
    }

    private func saveAll() {
        if liveDraft.isOpenAIOfficialHost {
            liveDraft.sampleRate = 24000
        }
        live.config = liveDraft
        live.apiKey = liveKey
        live.syncRuntimePreferencesFromConfig()
        speech.ttsConfig = ttsDraft
        speech.ttsAPIKey = ttsKey
        speech.sttConfig = sttDraft
        speech.sttAPIKey = sttKey
        speech.localeId = sttLocaleDraft
        dirty = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        state.showToast("语音配置已保存")
    }

    // MARK: - Tab 0: 实时语音 Live 配置（全动态模型切换 + WebSocket 连通性验证）

    private var liveForm: some View {
        Form {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Self.livePresets) { p in
                            Button {
                                liveDraft.baseURL = p.baseURL
                                liveDraft.model = p.model
                                liveDraft.voice = p.voice
                                dirty = true
                            } label: {
                                Text(p.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(appearance.accent)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(appearance.accent.opacity(0.11), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }

                        if !ttsDraft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                liveDraft.baseURL = ttsDraft.baseURL
                                if liveKey.isEmpty && !ttsKey.isEmpty { liveKey = ttsKey }
                                dirty = true
                            } label: {
                                Text("复用 TTS 网关")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("快捷预设")
            } footer: {
                Text("支持任意兼容 OpenAI / xAI Realtime WebSocket 协议的网关与模型，配置后点聊天框右下角波形图标即可进入全双工实时语音对话。")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Base URL（自动推导 wss://.../v1/realtime，也可直接填 wss:// 地址）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("https://api.openai.com/v1 或自定义网关", text: $liveDraft.baseURL)
                        .font(.system(size: 14, design: .monospaced))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: liveDraft.baseURL) { _ in dirty = true }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("API Key（安全存储于系统 Keychain）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if showLiveKey {
                        TextField("sk-... / 自定义 Key", text: $liveKey)
                            .font(.system(size: 13.5, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: liveKey) { _ in dirty = true }
                    } else {
                        SecureField("sk-... / 自定义 Key", text: $liveKey)
                            .font(.system(size: 13.5, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: liveKey) { _ in dirty = true }
                    }
                    HStack(spacing: 14) {
                        Button {
                            showLiveKey.toggle()
                        } label: {
                            Label(showLiveKey ? "隐藏" : "显示", systemImage: showLiveKey ? "eye.slash" : "eye")
                                .font(.system(size: 12.5))
                        }
                        .buttonStyle(.borderless)

                        Button {
                            if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                                liveKey = s
                                dirty = true
                            }
                        } label: {
                            Label("粘贴", systemImage: "doc.on.clipboard")
                                .font(.system(size: 12.5))
                        }
                        .buttonStyle(.borderless)

                        Spacer()

                        if liveKey.isEmpty && !ttsKey.isEmpty {
                            Button("复用 TTS Key") {
                                liveKey = ttsKey
                                dirty = true
                            }
                            .font(.system(size: 12.5))
                            .buttonStyle(.borderless)
                        } else if liveKey.isEmpty && !sttKey.isEmpty {
                            Button("复用 STT Key") {
                                liveKey = sttKey
                                dirty = true
                            }
                            .font(.system(size: 12.5))
                            .buttonStyle(.borderless)
                        }
                    }
                }
            } header: {
                Text("接口与鉴权")
            } footer: {
                if let ws = liveDraft.resolvedWebSocketURL?.absoluteString {
                    Text("实际 WebSocket 端点：\(ws)")
                } else {
                    Text("请输入有效的 https:// 或 wss:// 网关地址")
                        .foregroundStyle(liveDraft.trimmedBaseURL.isEmpty ? Color.secondary : Color.red)
                }
            }

            Section {
                HStack(spacing: 8) {
                    Text("模型 ID")
                        .frame(width: 64, alignment: .leading)
                    TextField("如 grok-voice-latest / gpt-realtime", text: $liveDraft.model)
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: liveDraft.model) { _ in dirty = true }

                    Button {
                        Task { await fetchLiveModels() }
                    } label: {
                        HStack(spacing: 4) {
                            if loadingLiveModels {
                                ProgressView().scaleEffect(0.7)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(loadingLiveModels ? "拉取中" : "拉取模型")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundStyle(appearance.accent)
                    }
                    .buttonStyle(.borderless)
                    .disabled(loadingLiveModels || liveDraft.resolvedModelsURL == nil)
                }

                if let err = liveModelsError {
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }

                if !liveDraft.cachedModels.isEmpty {
                    let topChoices = Array(liveDraft.cachedModels.prefix(8))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 7) {
                            ForEach(topChoices, id: \.self) { m in
                                let active = (liveDraft.trimmedModel == m)
                                Button {
                                    liveDraft.model = m
                                    dirty = true
                                } label: {
                                    Text(m)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .foregroundStyle(active ? appearance.onAccent : .primary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(active ? appearance.accent : Color(.tertiarySystemFill), in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if liveDraft.cachedModels.count > 1 {
                        Button {
                            liveModelSearch = ""
                            showLiveModelPicker = true
                        } label: {
                            HStack {
                                Label("搜索并选择全部模型（共 \(liveDraft.cachedModels.count) 个）", systemImage: "magnifyingglass")
                                    .font(.system(size: 13.5, weight: .medium))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                }

                HStack {
                    Text("音色名")
                        .frame(width: 64, alignment: .leading)
                    TextField("如 Ara / Rex / alloy / coral", text: $liveDraft.voice)
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: liveDraft.voice) { _ in dirty = true }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(Self.liveQuickVoices, id: \.self) { v in
                            let active = (liveDraft.voice.caseInsensitiveCompare(v) == .orderedSame)
                            Button {
                                liveDraft.voice = v
                                dirty = true
                            } label: {
                                Text(v)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(active ? appearance.onAccent : .secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(active ? appearance.accent : Color(.tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 2)
                }

                if liveDraft.isOpenAIOfficialHost {
                    HStack {
                        Text("PCM 采样率")
                        Spacer()
                        Text("24000 Hz（OpenAI 固定标准）")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Picker("PCM 采样率", selection: $liveDraft.sampleRate) {
                        Text("24000 Hz（推荐标准）").tag(24000)
                        Text("16000 Hz（省流量）").tag(16000)
                    }
                    .onChange(of: liveDraft.sampleRate) { _ in dirty = true }
                }
            } header: {
                Text("动态模型与音色")
            } footer: {
                Text("点击「拉取模型」会自动查询网关 /v1/models 并将语音/实时模型排在前列，随时切换不锁死。")
            }

            Section {
                Picker("Antigravity 桥接模式", selection: $liveDraft.routingMode) {
                    ForEach(RealtimeRoutingMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .onChange(of: liveDraft.routingMode) { _ in dirty = true }

                if liveDraft.routingMode != .voiceOnly {
                    Toggle("派发任务前先向我确认", isOn: $liveDraft.confirmBeforeDispatch)
                        .onChange(of: liveDraft.confirmBeforeDispatch) { _ in dirty = true }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("VAD 人声检测阈值")
                        Spacer()
                        Text(String(format: "%.2f", liveDraft.vadThreshold))
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $liveDraft.vadThreshold, in: 0.20...0.95, step: 0.05)
                        .onChange(of: liveDraft.vadThreshold) { _ in dirty = true }
                    Text("越低越灵敏（推荐 0.30~0.45，支持正常距离免提说话）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("停顿断句时长")
                        Spacer()
                        Text("\(liveDraft.silenceDurationMs) ms")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(liveDraft.silenceDurationMs) },
                            set: { liveDraft.silenceDurationMs = Int($0); dirty = true }
                        ),
                        in: 200...1200,
                        step: 50
                    )
                }

                Toggle("默认开启实时字幕", isOn: $liveDraft.showCaptionsByDefault)
                    .onChange(of: liveDraft.showCaptionsByDefault) { _ in dirty = true }

                Toggle("默认扬声器外放（硬件回声消除）", isOn: $liveDraft.preferSpeaker)
                    .onChange(of: liveDraft.preferSpeaker) { _ in dirty = true }

                VStack(alignment: .leading, spacing: 4) {
                    Text("补充语音指令（可选）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("例如：称呼我为老板、回答尽量控制在两句话内", text: $liveDraft.customInstructions, axis: .vertical)
                        .font(.system(size: 14))
                        .lineLimit(1...3)
                        .onChange(of: liveDraft.customInstructions) { _ in dirty = true }
                }
            } header: {
                Text("对话桥接与交互偏好")
            } footer: {
                Text(liveDraft.routingMode.detail)
            }

            Section {
                Toggle(isOn: Binding(
                    get: { speakerVerify.config.enabled },
                    set: { wantOn in
                        if wantOn && !speakerVerify.isEnrolled {
                            withAnimation { tab = 3 }
                            state.showToast("请先录制 3~5 句机主声纹后再开启")
                        } else {
                            speakerVerify.setEnabled(wantOn)
                        }
                    }
                )) {
                    HStack(spacing: 8) {
                        Image(systemName: speakerVerify.isEffectivelyActive ? "checkmark.shield.fill" : "shield")
                            .foregroundStyle(speakerVerify.isEffectivelyActive ? Color.green : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("机主声纹门禁")
                            Text(speakerVerify.isEnrolled
                                 ? "已注册 \(speakerVerify.profile?.templates.count ?? 0) 条声纹 · 阈值 \(String(format: "%.2f", speakerVerify.config.threshold))"
                                 : "仅机主声音可触发实时语音，拦截旁人干扰")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Button {
                    withAnimation { tab = 3 }
                } label: {
                    HStack {
                        Label(speakerVerify.isEnrolled ? "管理声纹模板与阈值测试" : "去录制机主声纹（3~5 句）", systemImage: "waveform.circle.fill")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.borderless)
            } header: {
                Text("端侧声纹安全")
            } footer: {
                Text("基于内置 3D-Speaker CAM++ Core ML 模型完全在本地运行，关闭时与普通实时语音行为完全一致。")
            }

            Section("连通性实测") {
                Button {
                    Task { await runLiveWSTest() }
                } label: {
                    HStack(spacing: 6) {
                        if testingLiveWS {
                            ProgressView().scaleEffect(0.75)
                        } else {
                            Image(systemName: "bolt.horizontal.circle.fill")
                        }
                        Text(testingLiveWS ? "正在握手测试…" : "测试 Realtime WebSocket 连通性")
                            .fontWeight(.semibold)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(testingLiveWS || !liveDraft.isConfigured)

                if let st = liveTestStatus {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: st.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(st.ok ? Color.green : Color.red)
                        Text(st.text)
                            .font(.system(size: 12.5))
                            .foregroundStyle(st.ok ? Color.secondary : Color.red)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var liveModelSearchSheet: some View {
        let q = liveModelSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = q.isEmpty
            ? liveDraft.cachedModels
            : liveDraft.cachedModels.filter { $0.lowercased().contains(q) }
        return NavigationStack {
            List {
                ForEach(filtered, id: \.self) { m in
                    Button {
                        liveDraft.model = m
                        dirty = true
                        showLiveModelPicker = false
                    } label: {
                        HStack {
                            Text(m)
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer()
                            if liveDraft.trimmedModel == m {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(appearance.accent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .searchable(text: $liveModelSearch, prompt: "搜索模型 ID…")
            .navigationTitle("选择实时语音模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showLiveModelPicker = false }
                }
            }
        }
    }

    // MARK: - Tab 3: 端侧声纹门禁（3D-Speaker CAM++ FP16 Core ML + Keychain 多模板注册）

    private var voiceprintTelemetrySummary: String {
        let m = speakerVerify.inferenceMetrics
        if m.totalInferences > 0 {
            return String(
                format: "已预热 · 热推理 %.1f ms（Fbank %.1f ms · 桶 T=%d）· 音频绝不上传",
                m.lastInferenceMs, m.lastFbankMs, m.lastBucketFrames
            )
        }
        if speakerVerify.isModelReady && (m.coldLoadMs > 0 || m.warmupMs > 0) {
            return String(
                format: "已预热就绪（加载 %.0f ms + 预热 %.0f ms）· 异步门禁零阻塞",
                m.coldLoadMs, m.warmupMs
            )
        }
        return "16 kHz / 80维 Log-Mel Fbank + CMVN · 音频与声纹绝不上传"
    }

    private var voiceprintForm: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { speakerVerify.config.enabled },
                    set: { wantOn in
                        if wantOn && !speakerVerify.isEnrolled {
                            state.showToast("请先完成下方至少 3 句声纹录制并保存")
                        } else {
                            speakerVerify.setEnabled(wantOn)
                            state.showToast(wantOn ? "已开启机主声纹门禁" : "已关闭声纹门禁")
                        }
                    }
                )) {
                    HStack(spacing: 10) {
                        Image(systemName: speakerVerify.isEffectivelyActive ? "checkmark.shield.fill" : "shield.slash")
                            .font(.system(size: 20))
                            .foregroundStyle(speakerVerify.isEffectivelyActive ? Color.green : Color.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("启用实时语音声纹门禁")
                                .font(.system(size: 15, weight: .semibold))
                            Text(speakerVerify.isEffectivelyActive
                                 ? "仅机主声音可触发对话与打断播报"
                                 : (speakerVerify.isEnrolled ? "已关闭，所有人声均可正常触发" : "请先完成下方声纹注册"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!speakerVerify.isEnrolled && !speakerVerify.config.enabled)

                Toggle(isOn: Binding(
                    get: { speakerVerify.config.protectSensitiveAccess },
                    set: { wantOn in
                        speakerVerify.setProtectSensitiveAccess(wantOn)
                        state.showToast(wantOn ? "已开启敏感功能声纹门禁" : "已关闭敏感功能声纹门禁")
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("保护敏感功能访问")
                            .font(.system(size: 14.5, weight: .medium))
                        Text("访问设置、账户、环境变量、远程终端前需声纹验证（支持 \(AppLockManager.shared.biometryTitle) 备用验证）")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!speakerVerify.isEffectivelyActive)

                Toggle(isOn: Binding(
                    get: { speakerVerify.config.requireVerificationOnWake },
                    set: { wantOn in
                        speakerVerify.setRequireVerificationOnWake(wantOn)
                        state.showToast(wantOn ? "已开启唤醒声纹门禁" : "已关闭唤醒声纹门禁")
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("唤醒时要求声纹验证")
                            .font(.system(size: 14.5, weight: .medium))
                        Text("切后台重新进入 App 时触发机主声纹验证，失败可用 \(AppLockManager.shared.biometryTitle) 备用解锁")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!speakerVerify.isEffectivelyActive)

                if !speakerVerify.isEnrolled {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 13))
                            .foregroundStyle(appearance.accent)
                            .padding(.top, 1)
                        Text("首次使用请先在下方录制 3~5 句机主声纹并保存，开启后即可同时保护实时语音通话与设置、账户等敏感功能。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("声纹匹配相似度阈值")
                        Spacer()
                        Text(String(format: "%.2f", speakerVerify.config.threshold))
                            .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(appearance.accent)
                    }
                    Slider(
                        value: Binding(
                            get: { speakerVerify.config.threshold },
                            set: { speakerVerify.setThreshold($0) }
                        ),
                        in: 0.22...0.65,
                        step: 0.02
                    )
                    HStack(spacing: 8) {
                        ForEach([(0.30, "宽松 0.30"), (0.36, "标准 0.36"), (0.44, "严格 0.44")], id: \.0) { preset in
                            let val = preset.0
                            let title = preset.1
                            let selected = abs(speakerVerify.config.threshold - val) < 0.015
                            Button {
                                speakerVerify.setThreshold(val)
                            } label: {
                                Text(title)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? appearance.onAccent : Color.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(selected ? appearance.accent : Color(.tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }
                        Spacer()
                    }
                }

                if speakerVerify.isLegacyProfileVersion {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.orange)
                            .padding(.top, 1)
                        Text("检测到旧版硬件 ANE 录制的声纹模板。新版已切换为高精度 CPU FP32 推理引擎，请务必在下方重新录制 3~5 句并保存以获得准确识别。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if speakerVerify.isPreFarFieldProfileVersion {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(appearance.accent)
                            .padding(.top, 1)
                        Text("当前声纹为旧版近场模式（v2）录制，仍可继续使用；若在外放免提或离手机稍远时偶发误拒，建议在下方重新录制 3~5 句以对齐新版远场声学信道（v3）。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 8) {
                    Image(systemName: speakerVerify.isModelReady ? "cpu.fill" : "cpu")
                        .font(.system(size: 13))
                        .foregroundStyle(speakerVerify.isModelReady ? Color.green : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("端侧模型：3D-Speaker CAM++ (CPU FP32 · 192维)")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(speakerVerify.modelLoadError ?? voiceprintTelemetrySummary)
                            .font(.system(size: 11))
                            .foregroundStyle(speakerVerify.modelLoadError != nil ? Color.red : Color.secondary)
                    }
                }
            } header: {
                Text("门禁开关与阈值")
            } footer: {
                Text("3D-Speaker CAM++ 官方参考阈值 0.33；日常推荐标准 0.36（机主短句通常 0.40~0.80，旁人通常低于 0.25）。")
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("已录入 \(speakerVerify.draftTemplates.count) / \(VoiceprintEnrollmentPhrase.defaults.count) 句")
                            .font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Text("有效人声 \(String(format: "%.1f", speakerVerify.draftTotalSpeechSeconds)) 秒")
                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(speakerVerify.draftTotalSpeechSeconds >= 12 ? Color.green : Color.secondary)
                    }

                    ProgressView(value: min(1.0, Double(speakerVerify.draftTemplates.count) / Double(VoiceprintEnrollmentPhrase.defaults.count)))
                        .tint(speakerVerify.canSaveDraftEnrollment ? Color.green : appearance.accent)

                    if speakerVerify.isRecordingEnrollment {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                            Text("正在录制第 \((speakerVerify.activePhraseIndex ?? 0) + 1) 句… \(String(format: "%.1fs", speakerVerify.recordingElapsedSeconds))")
                                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.red)
                            Spacer()
                            Capsule()
                                .fill(Color.red.opacity(0.22))
                                .frame(width: 72, height: 8)
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.red)
                                        .frame(width: max(6, 72 * speakerVerify.recordingLevel), height: 8)
                                }
                                .animation(.easeOut(duration: 0.08), value: speakerVerify.recordingLevel)
                        }
                        .padding(.vertical, 4)
                    } else if speakerVerify.isProcessingEmbedding {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.78)
                            Text("正在执行端侧 VAD 静音切除与 Core ML 特征提取…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let msg = speakerVerify.enrollmentStatusMessage, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 12))
                            .foregroundStyle(msg.contains("失败") || msg.contains("不足") || msg.contains("过短") ? Color.orange : Color.secondary)
                    }
                }
                .padding(.vertical, 2)

                ForEach(VoiceprintEnrollmentPhrase.defaults) { phrase in
                    let recorded = speakerVerify.draftTemplates[phrase.id]
                    let isThisRecording = speakerVerify.isRecordingEnrollment && speakerVerify.activePhraseIndex == phrase.id

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: recorded != nil ? "checkmark.circle.fill" : "\(phrase.id + 1).circle")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(recorded != nil ? Color.green : appearance.accent)
                                .padding(.top, 1)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(phrase.text)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 6) {
                                    Text(phrase.hint)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    if let tpl = recorded {
                                        Text("· 已录 \(String(format: "%.1fs", tpl.durationSeconds))")
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.green)
                                    }
                                }
                            }
                        }

                        HStack {
                            Spacer()
                            Button {
                                if isThisRecording {
                                    speakerVerify.stopPhraseRecordingAndExtract()
                                } else if live.isCallOngoing {
                                    pendingCallConflict = .voiceprintPhrase(phrase.id)
                                } else {
                                    Task { await speakerVerify.startPhraseRecording(phraseIndex: phrase.id) }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: isThisRecording ? "stop.circle.fill" : (recorded != nil ? "arrow.clockwise.circle" : "mic.circle.fill"))
                                        .font(.system(size: 14, weight: .semibold))
                                    Text(isThisRecording ? "停止并提取特征" : (recorded != nil ? "重录" : "按此开始朗读"))
                                        .font(.system(size: 12.5, weight: .semibold))
                                }
                                .foregroundStyle(isThisRecording ? .white : appearance.accent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(isThisRecording ? Color.red : appearance.accent.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                            .disabled(speakerVerify.isProcessingEmbedding || speakerVerify.isRecordingLiveTest || (speakerVerify.isRecordingEnrollment && !isThisRecording))
                        }
                    }
                    .padding(.vertical, 4)
                }

                Button {
                    if speakerVerify.saveDraftEnrollment(enableAfterSave: true) {
                        state.showToast("声纹模板与质心已存入 Keychain，门禁已开启")
                    }
                } label: {
                    HStack {
                        Spacer()
                        Image(systemName: "lock.shield.fill")
                        Text(speakerVerify.isEnrolled ? "更新声纹模板到 Keychain" : "保存声纹到 Keychain 并开启门禁")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .buttonStyle(.borderless)
                .disabled(!speakerVerify.canSaveDraftEnrollment || speakerVerify.isRecordingEnrollment || speakerVerify.isProcessingEmbedding)
            } header: {
                Text("声纹注册（建议录满 5 句，累计 15~20 秒有效语音）")
            } footer: {
                Text("至少完成 3 句即可保存；录满 5 句可构建多模板向量集合 + L2 归一化质心向量，显著提升不同语速与中英混说时的识别准确率。")
            }

            if speakerVerify.isEnrolled {
                Section {
                    Button {
                        if speakerVerify.isRecordingLiveTest {
                            speakerVerify.stopLiveTestAndVerify()
                        } else if live.isCallOngoing {
                            pendingCallConflict = .voiceprintLiveTest
                        } else {
                            Task { await speakerVerify.startLiveTestRecording() }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: speakerVerify.isRecordingLiveTest ? "stop.circle.fill" : "person.wave.2.fill")
                                .foregroundStyle(speakerVerify.isRecordingLiveTest ? Color.red : appearance.accent)
                            Text(speakerVerify.isRecordingLiveTest
                                 ? "停止并计算余弦相似度（\(String(format: "%.1fs", speakerVerify.recordingElapsedSeconds))）"
                                 : "现场说话验证声纹（可让旁人同测对比）")
                                .fontWeight(.semibold)
                                .foregroundStyle(speakerVerify.isRecordingLiveTest ? Color.red : appearance.accent)
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(speakerVerify.isRecordingEnrollment || speakerVerify.isProcessingEmbedding)

                    if let res = speakerVerify.liveTestResult {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: res.passed ? "checkmark.seal.fill" : "xmark.shield.fill")
                                .foregroundStyle(res.passed ? Color.green : Color.orange)
                            Text(res.message)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(res.passed ? Color.primary : Color.orange)
                        }
                    }

                    if let prof = speakerVerify.profile {
                        HStack {
                            Text("已存声纹摘要")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("v\(prof.version) · \(prof.templates.count) 模板 · \(String(format: "%.1fs", prof.totalSpeechSeconds))")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !speakerVerify.recentCheckLogs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("最近验证诊断（机主 vs 旁人实测分数）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                            ForEach(speakerVerify.recentCheckLogs) { item in
                                HStack(spacing: 6) {
                                    Image(systemName: item.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(item.passed ? Color.green : Color.orange)
                                    Text(item.source)
                                        .font(.system(size: 11.5, weight: .medium))
                                    Text(String(format: "综合 %.2f (质心%.2f/模%.2f) vs %.2f",
                                                item.fusedScore, item.centroidScore, item.maxTemplateScore, item.threshold))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(String(format: "T%d·%.0fms", item.bucketFrames, item.inferMs))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    Button(role: .destructive) {
                        showClearVoiceprintAlert = true
                    } label: {
                        Label("清除 Keychain 中的机主声纹", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(speakerVerify.isRecordingEnrollment || speakerVerify.isRecordingLiveTest)
                } header: {
                    Text("现场验证与安全管理")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func fetchLiveModels() async {
        loadingLiveModels = true
        liveModelsError = nil
        let res = await live.fetchAvailableModels(baseURL: liveDraft.baseURL, apiKey: liveKey)
        loadingLiveModels = false
        if let err = res.error {
            liveModelsError = err
        } else {
            liveDraft.cachedModels = res.models
            if liveDraft.trimmedModel.isEmpty, let first = res.models.first {
                liveDraft.model = first
            }
            dirty = true
            state.showToast("已拉取 \(res.models.count) 个可用模型")
        }
    }

    private func runLiveWSTest() async {
        testingLiveWS = true
        liveTestStatus = nil
        let res = await live.testConnection(config: liveDraft, apiKey: liveKey)
        testingLiveWS = false
        liveTestStatus = (res.ok, res.detail)
    }

    // MARK: - Tab 1: TTS 朗读配置

    private var ttsForm: some View {
        Form {
            Section {
                Picker("朗读引擎", selection: $ttsDraft.mode) {
                    ForEach(VoiceProviderMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: ttsDraft.mode) { _ in dirty = true }
            } header: {
                Text("消息朗读引擎")
            } footer: {
                Text(ttsDraft.mode == .system
                     ? "使用 iOS 系统离线语音引擎，零延迟且不消耗额度。"
                     : "兼容所有 OpenAI /v1/audio/speech 协议接口（OpenAI、硅基流动、OneAPI / NewAPI、Fish Audio、Edge-TTS / Kokoro 等），长回复支持句级分段预取无缝连播。")
            }

            if ttsDraft.mode == .custom {
                Section("快捷预设") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.ttsPresets) { p in
                                Button {
                                    ttsDraft.baseURL = p.baseURL
                                    ttsDraft.model = p.model
                                    ttsDraft.voice = p.voice
                                    ttsDraft.responseFormat = p.format
                                    dirty = true
                                } label: {
                                    Text(p.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(appearance.accent)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(appearance.accent.opacity(0.11), in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Base URL 或完整 Speech 接口地址")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("https://api.openai.com/v1", text: $ttsDraft.baseURL)
                            .font(.system(size: 14, design: .monospaced))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: ttsDraft.baseURL) { _ in dirty = true }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("API Key（本地免鉴权服务可留空）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        if showTTSKey {
                            TextField("sk-...", text: $ttsKey)
                                .font(.system(size: 13.5, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: ttsKey) { _ in dirty = true }
                        } else {
                            SecureField("sk-...", text: $ttsKey)
                                .font(.system(size: 13.5, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: ttsKey) { _ in dirty = true }
                        }
                        HStack(spacing: 14) {
                            Button {
                                showTTSKey.toggle()
                            } label: {
                                Label(showTTSKey ? "隐藏" : "显示", systemImage: showTTSKey ? "eye.slash" : "eye")
                                    .font(.system(size: 12.5))
                            }
                            .buttonStyle(.borderless)

                            Button {
                                if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                                    ttsKey = s
                                    dirty = true
                                }
                            } label: {
                                Label("粘贴", systemImage: "doc.on.clipboard")
                                    .font(.system(size: 12.5))
                            }
                            .buttonStyle(.borderless)

                            Spacer()

                            if !liveKey.isEmpty && ttsKey.isEmpty {
                                Button("复用 Live Key") {
                                    ttsKey = liveKey
                                    dirty = true
                                }
                                .font(.system(size: 12.5))
                                .buttonStyle(.borderless)
                            } else if !sttKey.isEmpty && ttsKey.isEmpty {
                                Button("复用 STT Key") {
                                    ttsKey = sttKey
                                    dirty = true
                                }
                                .font(.system(size: 12.5))
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } header: {
                    Text("接口与鉴权")
                } footer: {
                    if let resolved = ttsDraft.resolvedEndpointURL?.absoluteString {
                        Text("实际请求端点：\(resolved)")
                    } else {
                        Text("请输入有效的 http:// 或 https:// 地址")
                            .foregroundStyle(.red)
                    }
                }

                Section("模型与音色参数") {
                    HStack {
                        Text("模型 ID")
                            .frame(width: 72, alignment: .leading)
                        TextField("如 gpt-4o-mini-tts / tts-1", text: $ttsDraft.model)
                            .font(.system(size: 14, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: ttsDraft.model) { _ in dirty = true }
                    }

                    HStack {
                        Text("音色名")
                            .frame(width: 72, alignment: .leading)
                        TextField("如 coral / nova / alloy", text: $ttsDraft.voice)
                            .font(.system(size: 14, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: ttsDraft.voice) { _ in dirty = true }
                    }

                    Picker("音频格式", selection: $ttsDraft.responseFormat) {
                        ForEach(Self.audioFormats, id: \.self) { fmt in
                            Text(fmt.uppercased()).tag(fmt)
                        }
                    }
                    .onChange(of: ttsDraft.responseFormat) { _ in dirty = true }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("语速")
                            Spacer()
                            Text(String(format: "%.2fx", ttsDraft.speed))
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $ttsDraft.speed, in: 0.5...2.0, step: 0.05)
                            .onChange(of: ttsDraft.speed) { _ in dirty = true }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("语气指令（可选，如 gpt-4o-mini-tts 支持）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("例如：自然亲切、播音腔、语速平稳", text: $ttsDraft.instructions)
                            .font(.system(size: 14))
                            .onChange(of: ttsDraft.instructions) { _ in dirty = true }
                    }

                    Toggle("请求失败时自动回退系统朗读", isOn: $ttsDraft.fallbackToSystem)
                        .onChange(of: ttsDraft.fallbackToSystem) { _ in dirty = true }
                }

                Section("试听测试") {
                    TextField("试听文本", text: $sampleText, axis: .vertical)
                        .font(.system(size: 14))
                        .lineLimit(2...4)

                    HStack(spacing: 12) {
                        Button {
                            Task { await runTTSTest() }
                        } label: {
                            HStack(spacing: 6) {
                                if testingTTS {
                                    ProgressView().scaleEffect(0.75)
                                } else {
                                    Image(systemName: "play.circle.fill")
                                }
                                Text(testingTTS ? "合成中…" : "试听当前配置")
                                    .fontWeight(.semibold)
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(testingTTS || sampleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Spacer()

                        if speech.speakingItemId != nil {
                            Button(role: .destructive) {
                                speech.stopSpeaking()
                            } label: {
                                Label("停止", systemImage: "stop.circle.fill")
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    if let st = ttsTestStatus {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: st.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(st.ok ? Color.green : Color.red)
                            Text(st.text)
                                .font(.system(size: 12.5))
                                .foregroundStyle(st.ok ? Color.secondary : Color.red)
                        }
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func runTTSTest() async {
        if live.isCallOngoing {
            pendingCallConflict = .ttsTest
            return
        }
        await executeTTSTest()
    }

    private func executeTTSTest() async {
        testingTTS = true
        ttsTestStatus = nil
        let res = await speech.testCustomTTS(sampleText: sampleText, config: ttsDraft, apiKey: ttsKey)
        testingTTS = false
        if res.ok {
            ttsTestStatus = (true, "合成成功并开始播放（首包耗时 \(res.latencyMs) ms）")
        } else {
            ttsTestStatus = (false, res.error ?? "测试失败")
        }
    }

    // MARK: - Tab 1: STT 语音转录配置

    private var sttForm: some View {
        Form {
            Section {
                Picker("转录引擎", selection: $sttDraft.mode) {
                    ForEach(VoiceProviderMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: sttDraft.mode) { _ in dirty = true }
            } header: {
                Text("语音输入转录引擎")
            } footer: {
                Text(sttDraft.mode == .system
                     ? "使用 iOS 原生实时语音听写，边说边出字。"
                     : "兼容所有 OpenAI /v1/audio/transcriptions 协议接口（OpenAI Whisper / 4o-transcribe、Groq Whisper V3 Turbo、硅基流动 SenseVoice、本地 Faster-Whisper 等）。录音采用 16kHz AAC 压缩，4G 下亦极速上传。")
            }

            if sttDraft.mode == .system {
                Section("系统听写语言") {
                    Picker("默认识别语言", selection: $sttLocaleDraft) {
                        Text("简体中文 (zh-CN)").tag("zh-CN")
                        Text("English (en-US)").tag("en-US")
                    }
                    .onChange(of: sttLocaleDraft) { _ in dirty = true }
                }
            } else {
                Section("快捷预设") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.sttPresets) { p in
                                Button {
                                    sttDraft.baseURL = p.baseURL
                                    sttDraft.model = p.model
                                    dirty = true
                                } label: {
                                    Text(p.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(appearance.accent)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(appearance.accent.opacity(0.11), in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Base URL 或完整 Transcriptions 接口地址")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("https://api.openai.com/v1", text: $sttDraft.baseURL)
                            .font(.system(size: 14, design: .monospaced))
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: sttDraft.baseURL) { _ in dirty = true }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("API Key（本地免鉴权服务可留空）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        if showSTTKey {
                            TextField("sk-... / gsk_...", text: $sttKey)
                                .font(.system(size: 13.5, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: sttKey) { _ in dirty = true }
                        } else {
                            SecureField("sk-... / gsk_...", text: $sttKey)
                                .font(.system(size: 13.5, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: sttKey) { _ in dirty = true }
                        }
                        HStack(spacing: 14) {
                            Button {
                                showSTTKey.toggle()
                            } label: {
                                Label(showSTTKey ? "隐藏" : "显示", systemImage: showSTTKey ? "eye.slash" : "eye")
                                    .font(.system(size: 12.5))
                            }
                            .buttonStyle(.borderless)

                            Button {
                                if let s = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                                    sttKey = s
                                    dirty = true
                                }
                            } label: {
                                Label("粘贴", systemImage: "doc.on.clipboard")
                                    .font(.system(size: 12.5))
                            }
                            .buttonStyle(.borderless)

                            Spacer()

                            if !liveKey.isEmpty && sttKey.isEmpty {
                                Button("复用 Live Key") {
                                    sttKey = liveKey
                                    dirty = true
                                }
                                .font(.system(size: 12.5))
                                .buttonStyle(.borderless)
                            } else if !ttsKey.isEmpty && sttKey.isEmpty {
                                Button("复用 TTS Key") {
                                    sttKey = ttsKey
                                    dirty = true
                                }
                                .font(.system(size: 12.5))
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                } header: {
                    Text("接口与鉴权")
                } footer: {
                    if let resolved = sttDraft.resolvedEndpointURL?.absoluteString {
                        Text("实际请求端点：\(resolved)")
                    } else {
                        Text("请输入有效的 http:// 或 https:// 地址")
                            .foregroundStyle(.red)
                    }
                }

                Section("转录模型与参数") {
                    HStack {
                        Text("模型 ID")
                            .frame(width: 72, alignment: .leading)
                        TextField("如 whisper-1 / SenseVoiceSmall", text: $sttDraft.model)
                            .font(.system(size: 14, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: sttDraft.model) { _ in dirty = true }
                    }

                    Picker("目标语言", selection: $sttDraft.language) {
                        ForEach(Self.sttLanguages, id: \.id) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }
                    .onChange(of: sttDraft.language) { _ in dirty = true }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("上下文提示词 / 专有名词词表（可选）")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        TextField("如 Antigravity, SwiftUI, MCP, VPS", text: $sttDraft.prompt)
                            .font(.system(size: 14))
                            .onChange(of: sttDraft.prompt) { _ in dirty = true }
                    }
                }

                Section("录音转录测试") {
                    HStack(spacing: 12) {
                        Button {
                            Task { await toggleSTTTest() }
                        } label: {
                            HStack(spacing: 6) {
                                if testingSTTUploading {
                                    ProgressView().scaleEffect(0.75)
                                } else {
                                    Image(systemName: testingSTTRecording ? "stop.circle.fill" : "mic.circle.fill")
                                }
                                Text(testingSTTUploading
                                     ? "正在上传转录…"
                                     : (testingSTTRecording ? "停止并测试转录" : "开始录音测试"))
                                    .fontWeight(.semibold)
                            }
                            .foregroundStyle(testingSTTRecording ? Color.red : appearance.accent)
                        }
                        .buttonStyle(.borderless)
                        .disabled(testingSTTUploading)

                        Spacer()

                        if testingSTTRecording {
                            Button("取消") {
                                speech.cancelRecording()
                                testingSTTRecording = false
                            }
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .buttonStyle(.borderless)
                        }
                    }

                    if let st = sttTestStatus {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: st.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(st.ok ? Color.green : Color.red)
                            Text(st.text)
                                .font(.system(size: 13))
                                .foregroundStyle(st.ok ? Color.primary : Color.red)
                        }
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func toggleSTTTest() async {
        if testingSTTRecording {
            testingSTTRecording = false
            testingSTTUploading = true
            sttTestStatus = nil
            let res = await speech.stopRecordingAndTranscribeForTest(config: sttDraft, apiKey: sttKey)
            testingSTTUploading = false
            if let text = res.text, !text.isEmpty {
                sttTestStatus = (true, "「\(text)」（耗时 \(res.latencyMs) ms）")
            } else {
                sttTestStatus = (false, res.error ?? "未识别出文本")
            }
        } else {
            if live.isCallOngoing {
                pendingCallConflict = .sttTest
                return
            }
            await startSTTTestRecording()
        }
    }

    private func startSTTTestRecording() async {
        sttTestStatus = nil
        let started = await speech.startTestAudioCapture()
        testingSTTRecording = started
        if !started, let err = speech.errorMessage, !err.isEmpty {
            sttTestStatus = (false, err)
        }
    }
}
