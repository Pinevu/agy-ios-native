import SwiftUI
import UIKit

/// Gemini Live 风格沉浸式全双工实时语音界面（中间语音层 + Antigravity 实时工具桥接）
struct LiveVoiceOverlayView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var live = RealtimeVoiceManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showSettings = false
    @State private var showQuickModelSheet = false
    @State private var didAutoStart = false
    @State private var configSnapshotBeforeSettings: RealtimeVoiceConfig? = nil

    var body: some View {
        ZStack {
            ambientBackdrop
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 18)
                    .padding(.top, 10)

                if !live.isConfigured {
                    unconfiguredView
                } else {
                    Spacer(minLength: 16)

                    liveOrbSection

                    if let step = live.activeAgentStep {
                        agentActivityPill(step: step)
                            .padding(.top, 18)
                            .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    }

                    if case .error(let msg) = live.phase {
                        errorBanner(msg)
                            .padding(.top, 18)
                            .padding(.horizontal, 24)
                    }

                    Spacer(minLength: 14)

                    if live.showCaptions && !live.captions.isEmpty {
                        captionsPanel
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    bottomControlDock
                        .padding(.horizontal, 22)
                        .padding(.bottom, 22)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            guard !didAutoStart else { return }
            didAutoStart = true
            if live.isConfigured {
                Task { await live.startSession(appState: state) }
            }
        }
        .onDisappear {
            live.stopSession()
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            if let prev = configSnapshotBeforeSettings {
                configSnapshotBeforeSettings = nil
                let changed = (prev.baseURL != live.config.baseURL
                               || prev.model != live.config.model
                               || prev.voice != live.config.voice
                               || prev.sampleRate != live.config.sampleRate
                               || prev.routingMode != live.config.routingMode)
                if live.isConfigured && (changed || !live.phase.isActiveSession) {
                    Task { await live.startSession(appState: state) }
                }
            } else if live.isConfigured && !live.phase.isActiveSession {
                Task { await live.startSession(appState: state) }
            }
        }) {
            VoiceSettingsSheet(initialTab: 0)
                .environmentObject(state)
        }
        .sheet(isPresented: $showQuickModelSheet) {
            QuickLiveModelSheet(onApplyAndReconnect: {
                showQuickModelSheet = false
                if live.isConfigured {
                    Task { await live.startSession(appState: state) }
                }
            }, onOpenFullSettings: {
                showQuickModelSheet = false
                configSnapshotBeforeSettings = live.config
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    showSettings = true
                }
            })
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - 动态氛围背景

    private var phaseColors: [Color] {
        switch live.phase {
        case .idle, .connecting:
            return [Color(red: 0.15, green: 0.25, blue: 0.55), Color(red: 0.08, green: 0.14, blue: 0.30)]
        case .listening:
            return [Color(red: 0.12, green: 0.48, blue: 0.92), Color(red: 0.10, green: 0.72, blue: 0.85)]
        case .userSpeaking:
            return [Color(red: 0.42, green: 0.30, blue: 0.98), Color(red: 0.18, green: 0.65, blue: 1.0)]
        case .thinking:
            return [Color(red: 0.36, green: 0.24, blue: 0.84), Color(red: 0.62, green: 0.34, blue: 0.96)]
        case .runningAgent:
            return [Color(red: 0.96, green: 0.52, blue: 0.14), Color(red: 0.92, green: 0.30, blue: 0.36)]
        case .speaking:
            return [Color(red: 0.06, green: 0.76, blue: 0.88), Color(red: 0.28, green: 0.42, blue: 0.98)]
        case .error:
            return [Color(red: 0.82, green: 0.20, blue: 0.24), Color(red: 0.45, green: 0.10, blue: 0.18)]
        }
    }

    private var ambientBackdrop: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.03, green: 0.04, blue: 0.08),
                    Color(red: 0.05, green: 0.07, blue: 0.13),
                    Color(red: 0.02, green: 0.03, blue: 0.06)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [
                    phaseColors[0].opacity(0.26 + Double(live.audioLevel) * 0.16),
                    phaseColors[1].opacity(0.10),
                    .clear
                ],
                center: UnitPoint(x: 0.5, y: 0.40),
                startRadius: 20,
                endRadius: 340
            )
            .animation(.easeOut(duration: 0.35), value: live.phase)
        }
    }

    // MARK: - 顶部栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                showQuickModelSheet = true
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7.5, height: 7.5)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(live.config.shortModelLabel)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        Text("\(live.config.trimmedVoice) · \(live.config.routingMode.shortLabel)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.white.opacity(0.10), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.6))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    live.toggleCaptions()
                }
            } label: {
                Image(systemName: live.showCaptions ? "captions.bubble.fill" : "captions.bubble")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(live.showCaptions ? .white : .white.opacity(0.55))
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(live.showCaptions ? 0.16 : 0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换实时字幕")

            Button {
                configSnapshotBeforeSettings = live.config
                showSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("实时语音设置")
        }
    }

    private var statusDotColor: Color {
        switch live.phase {
        case .listening, .speaking: return .green
        case .userSpeaking: return .cyan
        case .thinking, .connecting: return .indigo
        case .runningAgent: return .orange
        case .error: return .red
        case .idle: return .gray
        }
    }

    // MARK: - 未配置引导页

    private var unconfiguredView: some View {
        VStack(spacing: 20) {
            Spacer()

            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.cyan.opacity(0.32), Color.blue.opacity(0.08), .clear],
                            center: .center,
                            startRadius: 10,
                            endRadius: 84
                        )
                    )
                    .frame(width: 168, height: 168)

                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(
                        LinearGradient(colors: [.cyan, .blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
            }

            VStack(spacing: 8) {
                Text("实时语音对话 (Live)")
                    .font(.system(size: 23, weight: .bold))
                    .foregroundStyle(.white)
                Text("支持配置任意 OpenAI / xAI Realtime 实时语音网关作为中间语音层，全双工自由打断，并在需要时自动调用当前 Antigravity 会话执行任务。")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Button {
                configSnapshotBeforeSettings = live.config
                showSettings = true
            } label: {
                Label("配置实时语音 API 与模型", systemImage: "slider.horizontal.3")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 13)
                    .background(.white, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 6)

            Spacer()

            Button {
                live.stopSession()
                dismiss()
            } label: {
                Text("返回聊天")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(.white.opacity(0.10), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 32)
        }
    }

    // MARK: - 核心流光语音球

    private var liveOrbSection: some View {
        VStack(spacing: 22) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let energy = Double(min(1.0, max(0.0, live.audioLevel)))
                let breathe = sin(t * 2.2) * 0.045 + energy * 0.24
                let rotA = Angle.degrees(t * 28)
                let rotB = Angle.degrees(-t * 21)

                ZStack {
                    // 外层扩散光晕环
                    Circle()
                        .stroke(
                            AngularGradient(
                                colors: [phaseColors[0].opacity(0.55), phaseColors[1].opacity(0.12), phaseColors[0].opacity(0.55)],
                                center: .center
                            ),
                            lineWidth: 2
                        )
                        .frame(width: 210 + CGFloat(energy * 36), height: 210 + CGFloat(energy * 36))
                        .rotationEffect(rotA)
                        .opacity(live.phase.isActiveSession ? 0.8 : 0.25)

                    Circle()
                        .fill(phaseColors[0].opacity(0.28 + energy * 0.22))
                        .frame(width: 196, height: 196)
                        .blur(radius: 34)
                        .scaleEffect(1.0 + breathe)

                    // 双流光变形球体
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [phaseColors[0], phaseColors[1]],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 152, height: 152)
                            .scaleEffect(x: 1.0 + CGFloat(sin(t * 3.1) * 0.04 + energy * 0.14),
                                         y: 1.0 + CGFloat(cos(t * 2.7) * 0.04 + energy * 0.14))
                            .rotationEffect(rotA)

                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [.white.opacity(0.65), phaseColors[1].opacity(0.45), .clear],
                                    center: UnitPoint(x: 0.35, y: 0.30),
                                    startRadius: 6,
                                    endRadius: 82
                                )
                            )
                            .frame(width: 146, height: 146)
                            .rotationEffect(rotB)
                            .blendMode(.screen)
                    }
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(.white.opacity(0.28), lineWidth: 1)
                            .frame(width: 152, height: 152)
                    )
                    .shadow(color: phaseColors[0].opacity(0.55), radius: 28, y: 6)

                    // 中心状态图标
                    Group {
                        if live.isMuted {
                            Image(systemName: "mic.slash.fill")
                                .font(.system(size: 32, weight: .semibold))
                        } else if case .connecting = live.phase {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.3)
                        } else if case .runningAgent = live.phase {
                            Image(systemName: "sparkles")
                                .font(.system(size: 34, weight: .semibold))
                        } else if case .speaking = live.phase {
                            Image(systemName: "waveform")
                                .font(.system(size: 34, weight: .semibold))
                        } else {
                            Image(systemName: "waveform.and.mic")
                                .font(.system(size: 32, weight: .medium))
                        }
                    }
                    .foregroundStyle(.white)
                }
                .frame(width: 248, height: 248)
                .contentShape(Circle())
                .onTapGesture {
                    if case .speaking = live.phase {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        live.interruptNow()
                    }
                }
            }

            VStack(spacing: 6) {
                Text(live.isMuted ? "麦克风已静音" : live.phase.title)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    if let started = live.callStartedAt, live.phase.isActiveSession {
                        Text(started, style: .timer)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    if case .speaking = live.phase {
                        Text("· 轻点语音球或直接开口即可打断")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.55))
                    } else if case .listening = live.phase {
                        Text("· 免按直接说话")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
        }
    }

    // MARK: - Antigravity 工具执行状态胶囊

    private func agentActivityPill(step: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .tint(.orange)
                .scaleEffect(0.78)
            Text(step)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.22), in: Capsule())
        .overlay(Capsule().stroke(Color.orange.opacity(0.52), lineWidth: 0.8))
    }

    // MARK: - 错误提示与快速重试

    private func errorBanner(_ message: String) -> some View {
        VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button {
                    Task { await live.startSession(appState: state) }
                } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    configSnapshotBeforeSettings = live.config
                    showSettings = true
                } label: {
                    Text("检查接口配置")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.red.opacity(0.38), lineWidth: 0.8)
        )
    }

    // MARK: - 实时字幕面板

    private var captionsPanel: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(live.captions) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text(captionTag(item.role))
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(captionTagColor(item.role))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(captionTagColor(item.role).opacity(0.18), in: Capsule())

                            Text(item.text)
                                .font(.system(size: 13.5))
                                .foregroundStyle(.white.opacity(item.role == .user ? 0.94 : 0.86))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .id(item.id)
                    }
                }
                .padding(12)
            }
            .frame(maxHeight: 164)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(.white.opacity(0.12), lineWidth: 0.6)
            )
            .onChange(of: live.captions.last?.text) { _ in
                if let lastId = live.captions.last?.id {
                    withAnimation(.easeOut(duration: 0.16)) {
                        proxy.scrollTo(lastId, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func captionTag(_ role: LiveCaptionEntry.Role) -> String {
        switch role {
        case .user: return "你"
        case .assistant: return "语音"
        case .agent: return "AGY"
        case .system: return "系统"
        }
    }

    private func captionTagColor(_ role: LiveCaptionEntry.Role) -> Color {
        switch role {
        case .user: return .cyan
        case .assistant: return .indigo
        case .agent: return .orange
        case .system: return .red
        }
    }

    // MARK: - 底部控制栏

    private var bottomControlDock: some View {
        HStack(spacing: 18) {
            // 扬声器 / 听筒
            dockButton(
                icon: live.preferSpeaker ? "speaker.wave.2.fill" : "iphone.gen3",
                label: live.preferSpeaker ? "扬声器" : "听筒",
                active: live.preferSpeaker,
                activeBg: .white.opacity(0.18),
                fg: .white
            ) {
                live.toggleSpeaker()
            }

            // 静音麦克风
            dockButton(
                icon: live.isMuted ? "mic.slash.fill" : "mic.fill",
                label: live.isMuted ? "已静音" : "麦克风",
                active: live.isMuted,
                activeBg: Color.red.opacity(0.85),
                fg: .white
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                live.toggleMute()
            }

            // 播报中：打断按钮；平时：路由模式热切换菜单
            if case .speaking = live.phase {
                dockButton(
                    icon: "hand.raised.fill",
                    label: "打断",
                    active: true,
                    activeBg: Color.orange.opacity(0.88),
                    fg: .white
                ) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    live.interruptNow()
                }
            } else {
                Menu {
                    ForEach(RealtimeRoutingMode.allCases) { mode in
                        Button {
                            live.setRoutingMode(mode)
                        } label: {
                            if live.config.routingMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Text(mode.label)
                            }
                        }
                    }
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(.white.opacity(0.13), in: Circle())
                            .overlay(Circle().stroke(.white.opacity(0.14), lineWidth: 0.6))
                        Text(live.config.routingMode.shortLabel)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }
            }

            // 挂断退出
            dockButton(
                icon: "xmark",
                label: "挂断",
                active: true,
                activeBg: Color.red,
                fg: .white
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                live.stopSession()
                dismiss()
            }
        }
    }

    private func dockButton(
        icon: String,
        label: String,
        active: Bool,
        activeBg: Color,
        fg: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(fg)
                    .frame(width: 56, height: 56)
                    .background(active ? activeBg : .white.opacity(0.12), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(active ? 0.24 : 0.12), lineWidth: 0.6))
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 通话中快捷切换模型与音色弹窗

private struct QuickLiveModelSheet: View {
    @ObservedObject private var live = RealtimeVoiceManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.dismiss) private var dismiss

    var onApplyAndReconnect: () -> Void
    var onOpenFullSettings: () -> Void

    @State private var selectedModel: String = ""
    @State private var selectedVoice: String = ""
    @State private var isLoadingModels = false
    @State private var fetchError: String? = nil

    private static let quickVoices = ["Ara", "Rex", "Sal", "Eve", "Leo", "Una", "alloy", "coral", "verse", "shimmer"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("输入或选择实时语音模型", text: $selectedModel)
                            .font(.system(size: 14, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button {
                            Task { await refreshModels() }
                        } label: {
                            if isLoadingModels {
                                ProgressView().scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isLoadingModels)
                    }

                    if let err = fetchError {
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                    }

                    if !live.config.cachedModels.isEmpty {
                        ForEach(live.config.cachedModels.prefix(15), id: \.self) { m in
                            Button {
                                selectedModel = m
                            } label: {
                                HStack {
                                    Text(m)
                                        .font(.system(size: 13.5, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if selectedModel == m {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 13, weight: .bold))
                                            .foregroundStyle(appearance.accent)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("实时语音模型（点右上角刷新从网关动态拉取）")
                }

                Section("音色") {
                    TextField("音色名（如 Ara / alloy）", text: $selectedVoice)
                        .font(.system(size: 14, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Self.quickVoices, id: \.self) { v in
                                Button {
                                    selectedVoice = v
                                } label: {
                                    Text(v)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(selectedVoice == v ? appearance.onAccent : .primary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6)
                                        .background(
                                            selectedVoice == v ? appearance.accent : Color(.tertiarySystemFill),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section {
                    Button {
                        onOpenFullSettings()
                    } label: {
                        Label("打开完整实时语音设置（网关 / Key / VAD）", systemImage: "slider.horizontal.3")
                    }
                }
            }
            .navigationTitle("切换语音模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用并重连") {
                        live.config.model = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
                        live.config.voice = selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines)
                        onApplyAndReconnect()
                    }
                    .fontWeight(.semibold)
                    .disabled(selectedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                selectedModel = live.config.model
                selectedVoice = live.config.voice
                if live.config.cachedModels.isEmpty && !live.config.trimmedBaseURL.isEmpty {
                    Task { await refreshModels() }
                }
            }
        }
    }

    private func refreshModels() async {
        isLoadingModels = true
        fetchError = nil
        let res = await live.fetchAvailableModels(baseURL: live.config.baseURL, apiKey: live.apiKey)
        isLoadingModels = false
        if let err = res.error {
            fetchError = err
        } else {
            live.config.cachedModels = res.models
        }
    }
}
