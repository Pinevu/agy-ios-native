import SwiftUI
import UIKit

/// Gemini Live 风格沉浸式全双工实时语音界面（响应式布局 + 中间语音层 + Antigravity 实时工具桥接）
struct LiveVoiceOverlayView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var live = RealtimeVoiceManager.shared
    @ObservedObject private var speakerVerify = SpeakerVerificationManager.shared
    @Environment(\.dismiss) private var dismiss

    var sessionContext: LiveVoiceSessionContext? = nil
    var resumeExistingCall: Bool = false

    private struct LiveConnectionSnapshot: Equatable {
        let baseURL: String
        let apiKey: String
        let model: String
        let voice: String
    }

    @State private var showSettings = false
    @State private var settingsInitialTab = 0
    @State private var showQuickModelSheet = false
    @State private var didAutoStart = false
    @State private var resumeAfterSettings = false
    @State private var settingsConnectionSnapshot: LiveConnectionSnapshot? = nil
    @State private var isCaptionsExpanded = false
    @State private var overlayToken = UUID()

    private var boundSessionDisplayTitle: String? {
        let raw = (live.boundSessionTitle ?? sessionContext?.sessionTitle)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    var body: some View {
        GeometryReader { geo in
            let availW = geo.size.width
            let availH = geo.size.height
            let isSmallScreen = availH < 700
            let isWideLayout = availW >= 700
            let isLandscapeSplit = availW >= 760 && availW > availH
            let contentMaxW: CGFloat = isWideLayout ? 720 : .infinity
            let hasCaptions = live.showCaptions && !live.captions.isEmpty
            let expanded = hasCaptions && isCaptionsExpanded
            let hasAgentPill = (live.activeAgentStep != nil)
            // 按是否展开字幕与屏幕尺寸自适应分配空间：iPad 横屏双栏展示声波球 + 实时字幕
            let orbDiameter: CGFloat = {
                if isLandscapeSplit && hasCaptions && !expanded {
                    return min(210, max(150, min(availH * 0.34, availW * 0.22)))
                }
                if hasCaptions {
                    return isSmallScreen
                        ? min(114, max(96, availH * 0.175))
                        : min(144, max(120, availH * 0.182))
                } else {
                    return isSmallScreen
                        ? min(188, max(152, availH * 0.27))
                        : min(232, max(176, availH * 0.29))
                }
            }()
            let glowCenterY: CGFloat = (isLandscapeSplit && hasCaptions && !expanded) ? 0.44 : (expanded ? 0.12 : (hasCaptions ? 0.23 : 0.42))

            ZStack {
                ambientBackdrop(centerY: glowCenterY)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    topBar
                        .padding(.horizontal, 16)
                        .padding(.top, 6)
                        .frame(maxWidth: isLandscapeSplit ? 1040 : contentMaxW)
                        .layoutPriority(2)

                    if live.isConfigured {
                        topSubStatusRow
                            .padding(.horizontal, 18)
                            .padding(.top, 8)
                            .frame(maxWidth: isLandscapeSplit ? 1040 : contentMaxW)
                            .layoutPriority(2)
                    }

                    if !live.isConfigured {
                        unconfiguredView
                            .frame(maxWidth: contentMaxW)
                    } else if isLandscapeSplit && hasCaptions && !expanded {
                        // iPad 横屏专属双栏语音视图：左侧声波球/进度/确认卡，右侧实时字幕流
                        HStack(alignment: .center, spacing: 24) {
                            VStack(spacing: 12) {
                                Spacer(minLength: 8)
                                liveOrbSection(containerSize: orbDiameter, compactLayout: false)
                                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

                                if let step = live.activeAgentStep {
                                    agentActivityPill(step: step)
                                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                                }

                                if case .error(let msg) = live.phase {
                                    errorBanner(msg)
                                }

                                if let pending = live.pendingAgentDispatch {
                                    pendingDispatchConfirmationCard(pending)
                                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                                }
                                Spacer(minLength: 8)
                            }
                            .frame(width: min(360, max(280, availW * 0.36)))

                            captionsPanel(isExpanded: false, isSmallScreen: false)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.opacity.combined(with: .move(edge: .trailing)))
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                        .frame(maxWidth: 1040, maxHeight: .infinity)
                        .layoutPriority(1)

                        bottomControlDock
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                            .frame(maxWidth: 560)
                            .layoutPriority(2)
                    } else {
                        if expanded {
                            compactLiveStatusBar
                                .padding(.horizontal, 16)
                                .padding(.top, 10)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        } else {
                            if !hasCaptions {
                                Spacer(minLength: 12)
                            } else {
                                Spacer()
                                    .frame(height: isSmallScreen ? 6 : 10)
                            }

                            liveOrbSection(containerSize: orbDiameter, compactLayout: hasCaptions)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))

                            if let step = live.activeAgentStep {
                                agentActivityPill(step: step)
                                    .padding(.top, hasCaptions ? 8 : 12)
                                    .padding(.horizontal, 20)
                                    .frame(maxWidth: contentMaxW)
                                    .layoutPriority(2)
                                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                            }
                        }

                        if case .error(let msg) = live.phase {
                            errorBanner(msg)
                                .padding(.top, hasCaptions ? 8 : 12)
                                .padding(.horizontal, 16)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                        }

                        if let pending = live.pendingAgentDispatch {
                            pendingDispatchConfirmationCard(pending)
                                .padding(.top, hasCaptions ? 8 : 12)
                                .padding(.horizontal, 14)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }

                        if hasCaptions {
                            captionsPanel(isExpanded: expanded, isSmallScreen: isSmallScreen)
                                .padding(.horizontal, 14)
                                .padding(.top, expanded ? 10 : (isSmallScreen ? 10 : 14))
                                .padding(.bottom, 12)
                                .frame(maxWidth: contentMaxW, maxHeight: .infinity)
                                .layoutPriority(1)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else {
                            Spacer(minLength: 12)
                        }

                        bottomControlDock
                            .padding(.horizontal, 16)
                            .padding(.bottom, isSmallScreen ? 10 : 14)
                            .frame(maxWidth: isWideLayout ? 560 : .infinity)
                            .layoutPriority(2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.spring(response: 0.40, dampingFraction: 0.86), value: hasCaptions)
                .animation(.spring(response: 0.38, dampingFraction: 0.86), value: expanded)
                .animation(.easeOut(duration: 0.22), value: hasAgentPill)
                .animation(.spring(response: 0.34, dampingFraction: 0.86), value: live.pendingAgentDispatch?.id)
                .animation(.easeInOut(duration: 0.24), value: speakerVerify.showTransientFilteredAlert)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: live.showCaptions) { visible in
            if !visible && isCaptionsExpanded {
                isCaptionsExpanded = false
            }
        }
        .onChange(of: live.captions.isEmpty) { empty in
            if empty && isCaptionsExpanded {
                isCaptionsExpanded = false
            }
        }
        .onAppear {
            live.markOverlayPresented(token: overlayToken)
            guard !didAutoStart else { return }
            didAutoStart = true
            // 从全局悬浮按钮恢复或当前已有进行中的同一通话：零中断直接展示，绝不重新建连
            if resumeExistingCall && live.isCallOngoing {
                return
            }
            if live.isCallOngoing,
               let wantedSid = sessionContext?.sessionId,
               wantedSid == live.boundSessionId {
                return
            }
            if live.isCallOngoing && sessionContext?.sessionId == nil {
                return
            }
            if live.isConfigured {
                Task {
                    await live.startSession(
                        appState: state,
                        context: sessionContext,
                        overlayToken: overlayToken
                    )
                }
            }
        }
        .onDisappear {
            live.markOverlayDisappeared(token: overlayToken)
        }
        .onChange(of: live.phase) { newPhase in
            if UIAccessibility.isVoiceOverRunning {
                switch newPhase {
                case .listening, .runningAgent, .error:
                    UIAccessibility.post(notification: .announcement, argument: newPhase.title)
                default:
                    break
                }
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            // 退出设置时智能保活：未修改连接关键参数（地址/密钥/模型/音色）且通话仍在进行的，零中断继续通话；
            // 仅当修改了关键连接参数，或在设置页中因录音/声纹测试主动挂断后才自动平滑重连
            let prev = settingsConnectionSnapshot
            settingsConnectionSnapshot = nil
            let wasActive = resumeAfterSettings
            resumeAfterSettings = false

            let cur = LiveConnectionSnapshot(
                baseURL: live.config.trimmedBaseURL,
                apiKey: live.apiKey,
                model: live.config.trimmedModel,
                voice: live.config.trimmedVoice
            )
            let connectionConfigChanged = (prev != nil && prev != cur)
            guard live.isConfigured else { return }

            if live.phase.isActiveSession {
                if connectionConfigChanged {
                    Task {
                        await live.startSession(
                            appState: state,
                            context: sessionContext,
                            overlayToken: overlayToken
                        )
                    }
                }
            } else if wasActive || connectionConfigChanged {
                Task {
                    await live.startSession(
                        appState: state,
                        context: sessionContext,
                        overlayToken: overlayToken
                    )
                }
            }
        }) {
            VoiceSettingsSheet(initialTab: settingsInitialTab)
                .environmentObject(state)
        }
        .sheet(isPresented: $showQuickModelSheet) {
            QuickLiveModelSheet(onApplyAndReconnect: {
                showQuickModelSheet = false
                if live.isConfigured {
                    Task {
                        await live.startSession(
                            appState: state,
                            context: sessionContext,
                            overlayToken: overlayToken
                        )
                    }
                }
            }, onOpenFullSettings: {
                showQuickModelSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    openLiveSettingsSafely()
                }
            })
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    /// 进入语音设置页时不主动断开通话，保持 WebSocket 与音频会话在线；
    /// 若用户在设置页主动触发录音/声纹测试，VoiceSettingsSheet 会弹窗确认并安全等待音频释放，返回时自动续连
    private func openLiveSettingsSafely(initialTab: Int = 0) {
        SpeakerVerificationManager.shared.requestSensitiveAccess(target: .voiceSettings) {
            settingsInitialTab = initialTab
            resumeAfterSettings = live.phase.isActiveSession
            settingsConnectionSnapshot = LiveConnectionSnapshot(
                baseURL: live.config.trimmedBaseURL,
                apiKey: live.apiKey,
                model: live.config.trimmedModel,
                voice: live.config.trimmedVoice
            )
            showSettings = true
        }
    }

    /// 顶部精简单行副状态条：将「会话上下文」与「瞬态声纹拦截提醒」合二为一，彻底消除三层堆叠感
    @ViewBuilder
    private var topSubStatusRow: some View {
        let showFilterBanner = speakerVerify.isEffectivelyActive && speakerVerify.showTransientFilteredAlert
        if showFilterBanner {
            let scoreText = speakerVerify.lastRealtimeScore.map { String(format: " · %.2f", $0) } ?? ""
            Button {
                openLiveSettingsSafely(initialTab: 3)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.orange)
                    Text("已过滤非机主人声\(scoreText)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.orange.opacity(0.95))
                        .lineLimit(1)
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.orange.opacity(0.70))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.16), in: Capsule())
                .overlay(Capsule().stroke(Color.orange.opacity(0.38), lineWidth: 0.6))
            }
            .buttonStyle(.plain)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
            .accessibilityLabel("已过滤非机主人声，点击调整声纹阈值")
        } else if let title = boundSessionDisplayTitle {
            Button {
                minimizeOrClose()
            } label: {
                HStack(spacing: 5.5) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(phaseColors[0])
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                    if live.isCallOngoing {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.42))
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 4.5)
                .background(.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.10), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .transition(.opacity)
            .accessibilityLabel("返回聊天页查看会话「\(title)」，通话保持在悬浮按钮中")
        }
    }

    // MARK: - 动态氛围背景

    private var phaseColors: [Color] {
        switch live.phase {
        case .idle, .connecting, .reconnecting:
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

    private func ambientBackdrop(centerY: CGFloat) -> some View {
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
                    phaseColors[0].opacity(0.28 + Double(live.audioLevel) * 0.16),
                    phaseColors[1].opacity(0.11),
                    .clear
                ],
                center: UnitPoint(x: 0.5, y: centerY),
                startRadius: 16,
                endRadius: 340
            )
            .animation(.easeOut(duration: 0.38), value: live.phase)
            .animation(.spring(response: 0.45, dampingFraction: 0.88), value: centerY)
        }
    }

    /// 最小化为全局悬浮按钮（通话不中断）；若当前尚未在通话中则直接关闭页面
    private func minimizeOrClose() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if live.isCallOngoing {
            live.minimizeToFloating()
            dismiss()
        } else {
            live.stopSession(ifMatching: overlayToken)
            dismiss()
        }
    }

    // MARK: - 顶部栏（左右对称玻璃图标 + 居中模型胶囊，内联声纹盾牌状态）

    private var topBar: some View {
        let isAlerting = speakerVerify.isEffectivelyActive && speakerVerify.showTransientFilteredAlert
        return HStack(spacing: 8) {
            HStack(spacing: 7) {
                Button {
                    minimizeOrClose()
                } label: {
                    Image(systemName: live.isCallOngoing ? "pip.enter" : "chevron.down")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(0.09), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.13), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(live.isCallOngoing ? "最小化为悬浮通话按钮，返回文本聊天" : "关闭实时语音页面")

                if speakerVerify.isEffectivelyActive {
                    Button {
                        openLiveSettingsSafely(initialTab: 3)
                    } label: {
                        Image(systemName: isAlerting ? "hand.raised.fill" : "checkmark.shield.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(isAlerting ? Color.orange : Color.mint)
                            .frame(width: 36, height: 36)
                            .background(
                                (isAlerting ? Color.orange.opacity(0.18) : Color.mint.opacity(0.12)),
                                in: Circle()
                            )
                            .overlay(
                                Circle().stroke(
                                    isAlerting ? Color.orange.opacity(0.42) : Color.mint.opacity(0.26),
                                    lineWidth: 0.6
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("端侧声纹门禁已开启，点击查看或调整阈值")
                }
            }

            Spacer(minLength: 4)

            Button {
                showQuickModelSheet = true
            } label: {
                VStack(spacing: 1.5) {
                    HStack(spacing: 5.5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        Text("实时语音")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Text("\(live.config.trimmedVoice) · \(live.config.routingMode.shortLabel)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.56))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.white.opacity(0.08), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.13), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("切换实时语音音色与模式")

            Spacer(minLength: 4)

            HStack(spacing: 7) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        live.toggleCaptions()
                    }
                } label: {
                    Image(systemName: live.showCaptions ? "captions.bubble.fill" : "captions.bubble")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(live.showCaptions ? .white : .white.opacity(0.55))
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(live.showCaptions ? 0.16 : 0.08), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(live.showCaptions ? "隐藏实时字幕" : "显示实时字幕")

                Button {
                    openLiveSettingsSafely()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 36, height: 36)
                        .background(.white.opacity(0.09), in: Circle())
                        .overlay(Circle().stroke(.white.opacity(0.13), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开实时语音设置")
            }
        }
        .animation(.easeInOut(duration: 0.22), value: isAlerting)
    }

    private var statusDotColor: Color {
        switch live.phase {
        case .listening, .speaking: return .green
        case .userSpeaking: return .cyan
        case .thinking, .connecting, .reconnecting: return .indigo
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
                openLiveSettingsSafely()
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
                live.stopSession(ifMatching: overlayToken)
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

    // MARK: - 字幕全屏阅读态紧凑顶部状态条

    private var compactLiveStatusBar: some View {
        let isPaused = !live.phase.isActiveSession || showSettings || showQuickModelSheet
        return HStack(spacing: 12) {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: isPaused)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let energy = Double(min(1.0, max(0.0, live.audioLevel)))
                let pulse = 1.0 + sin(t * 2.4) * 0.05 + energy * 0.18

                ZStack {
                    Circle()
                        .fill(phaseColors[0].opacity(0.32))
                        .frame(width: 36, height: 36)
                        .blur(radius: 6)
                        .scaleEffect(pulse)

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [phaseColors[0], phaseColors[1]],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 32, height: 32)
                        .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.8))

                    orbCenterGlyph(size: 13)
                        .foregroundStyle(.white)
                }
                .frame(width: 38, height: 38)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(live.isMuted ? "麦克风已静音" : live.phase.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    if let started = live.callStartedAt, live.phase.isActiveSession {
                        Text(started, style: .timer)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }

                if let step = live.activeAgentStep {
                    HStack(spacing: 5) {
                        ProgressView()
                            .tint(.orange)
                            .scaleEffect(0.62)
                        Text(step)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(red: 1.0, green: 0.74, blue: 0.34))
                            .lineLimit(1)
                    }
                } else if case .speaking = live.phase {
                    Text("轻点此处或直接开口打断播报")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.52))
                        .lineLimit(1)
                } else if case .listening = live.phase {
                    Text("免按直接说话 · 点击右侧收起字幕")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.52))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                isCaptionsExpanded = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.76))
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.10), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("恢复语音球视图")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [phaseColors[0].opacity(0.40), .white.opacity(0.10)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: 0.8
                        )
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onTapGesture {
            if case .speaking = live.phase {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                live.interruptNow()
            } else {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                isCaptionsExpanded = false
            }
        }
    }

    @ViewBuilder
    private func orbCenterGlyph(size: CGFloat) -> some View {
        if live.isMuted {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: size, weight: .semibold))
        } else if case .connecting = live.phase {
            ProgressView()
                .tint(.white)
                .scaleEffect(size < 16 ? 0.78 : 1.15)
        } else if case .reconnecting = live.phase {
            ProgressView()
                .tint(.white)
                .scaleEffect(size < 16 ? 0.78 : 1.15)
        } else if case .runningAgent = live.phase {
            Image(systemName: "sparkles")
                .font(.system(size: size, weight: .semibold))
        } else if case .speaking = live.phase {
            Image(systemName: "waveform")
                .font(.system(size: size, weight: .semibold))
        } else {
            Image(systemName: "waveform.and.mic")
                .font(.system(size: size, weight: .medium))
        }
    }

    // MARK: - 核心自适应流光语音球

    private func liveOrbSection(containerSize: CGFloat, compactLayout: Bool = false) -> some View {
        let coreSize = containerSize * 0.64
        let haloSize = containerSize * 0.82
        let ringBase = containerSize * 0.86
        let isPaused = !live.phase.isActiveSession || showSettings || showQuickModelSheet

        return VStack(spacing: compactLayout ? 8 : (containerSize < 190 ? 12 : 16)) {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: isPaused)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let energy = Double(min(1.0, max(0.0, live.audioLevel)))
                let breathe = sin(t * 2.2) * 0.045 + energy * 0.22
                let rotA = Angle.degrees(t * 28)
                let rotB = Angle.degrees(-t * 21)

                ZStack {
                    Circle()
                        .stroke(
                            AngularGradient(
                                colors: [phaseColors[0].opacity(0.55), phaseColors[1].opacity(0.12), phaseColors[0].opacity(0.55)],
                                center: .center
                            ),
                            lineWidth: compactLayout ? 1.8 : 2
                        )
                        .frame(width: ringBase + CGFloat(energy * (compactLayout ? 18 : 28)),
                               height: ringBase + CGFloat(energy * (compactLayout ? 18 : 28)))
                        .rotationEffect(rotA)
                        .opacity(live.phase.isActiveSession ? 0.8 : 0.25)

                    Circle()
                        .fill(phaseColors[0].opacity(0.28 + energy * 0.22))
                        .frame(width: haloSize, height: haloSize)
                        .blur(radius: compactLayout ? 22 : 30)
                        .scaleEffect(1.0 + breathe)

                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [phaseColors[0], phaseColors[1]],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: coreSize, height: coreSize)
                            .scaleEffect(x: 1.0 + CGFloat(sin(t * 3.1) * 0.04 + energy * 0.14),
                                         y: 1.0 + CGFloat(cos(t * 2.7) * 0.04 + energy * 0.14))
                            .rotationEffect(rotA)

                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [.white.opacity(0.65), phaseColors[1].opacity(0.45), .clear],
                                    center: UnitPoint(x: 0.35, y: 0.30),
                                    startRadius: 6,
                                    endRadius: coreSize * 0.54
                                )
                            )
                            .frame(width: coreSize * 0.96, height: coreSize * 0.96)
                            .rotationEffect(rotB)
                            .blendMode(.screen)
                    }
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(.white.opacity(0.28), lineWidth: 1)
                            .frame(width: coreSize, height: coreSize)
                    )
                    .shadow(color: phaseColors[0].opacity(0.52), radius: compactLayout ? 18 : 24, y: 4)

                    orbCenterGlyph(size: coreSize * 0.24)
                        .foregroundStyle(.white)
                }
                .frame(width: containerSize, height: containerSize)
                .contentShape(Circle())
                .onTapGesture {
                    if case .speaking = live.phase {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        live.interruptNow()
                    }
                }
                .accessibilityElement()
                .accessibilityAddTraits(live.phase == .speaking ? .isButton : [])
                .accessibilityLabel(live.isMuted ? "麦克风已静音" : live.phase.title)
                .accessibilityHint(live.phase == .speaking ? "轻点立即打断当前播报" : "")
            }

            VStack(spacing: 3) {
                Text(live.isMuted ? "麦克风已静音" : (live.isPreparingSessionContext ? "正在同步会话上下文…" : live.phase.title))
                    .font(.system(size: compactLayout ? 17 : 19, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let started = live.callStartedAt, live.phase.isActiveSession {
                        Text(started, style: .timer)
                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    if case .speaking = live.phase {
                        Text("· 轻点语音球或开口即可打断")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.54))
                            .lineLimit(1)
                    } else if case .listening = live.phase {
                        Text("· 免按直接说话")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.54))
                    }
                }
            }
        }
    }

    // MARK: - Antigravity 工具执行状态胶囊

    private func agentActivityPill(step: String) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 7) {
                ProgressView()
                    .tint(Color(red: 1.0, green: 0.72, blue: 0.28))
                    .scaleEffect(0.72)
                Text(step)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 6)
            .background(Color.orange.opacity(0.20), in: Capsule())
            .overlay(Capsule().stroke(Color.orange.opacity(0.48), lineWidth: 0.8))

            Text("随时开口插话可立即中止并调整")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.56))
        }
    }

    // MARK: - 错误提示与快速重试

    /// 派发任务给 Antigravity 前的双通道确认卡片（支持一键点击确认/取消，也支持直接口头回复“确认/取消”）
    private func pendingDispatchConfirmationCard(_ pending: PendingAgentDispatch) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(Color(red: 1.0, green: 0.74, blue: 0.28))
                Text("确认派发给 Antigravity？")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
                Text("可口头说“确认/取消”")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }

            Text(pending.prompt)
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button {
                    live.cancelPendingAgentDispatch()
                } label: {
                    Text("取消")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.84))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(.white.opacity(0.11), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.15), lineWidth: 0.6))
                }
                .buttonStyle(.plain)

                Button {
                    live.confirmPendingAgentDispatch()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("确认派发")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 1.0, green: 0.80, blue: 0.34), Color(red: 0.98, green: 0.58, blue: 0.22)],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.14, green: 0.11, blue: 0.08).opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.orange.opacity(0.45), lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(4)
            }
            HStack(spacing: 10) {
                Button {
                    Task {
                        await live.startSession(
                            appState: state,
                            context: sessionContext,
                            overlayToken: overlayToken
                        )
                    }
                } label: {
                    Label("重新连接", systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.white, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    openLiveSettingsSafely()
                } label: {
                    Text("检查接口配置")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.red.opacity(0.38), lineWidth: 0.8)
        )
    }

    // MARK: - 实时字幕面板（自适应高展示区 + 一键展开/收起阅读模式）

    private func captionsPanel(isExpanded: Bool, isSmallScreen: Bool) -> some View {
        let lastEntry = live.captions.last
        let scrollKey = "\(live.captions.count)-\(lastEntry?.id.uuidString ?? "")-\(lastEntry?.text.count ?? 0)"
        let bottomAnchorId = "live-captions-bottom-anchor"

        return VStack(spacing: 0) {
            // 顶部微透明标题栏
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6.5, height: 6.5)

                Text("实时字幕")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))

                Text("\(live.captions.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.54))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(.white.opacity(0.08), in: Capsule())

                Spacer(minLength: 8)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    isCaptionsExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .semibold))
                        Text(isExpanded ? "收起" : "展开")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.76))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.10), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起字幕面板" : "展开字幕面板")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 0.6)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 11) {
                        ForEach(live.captions) { item in
                            let isLatest = (item.id == lastEntry?.id)
                            captionRow(item: item, isLatest: isLatest)
                                .id(item.id)
                        }

                        Color.clear
                            .frame(height: 10)
                            .id(bottomAnchorId)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 12)
                    .padding(.bottom, 10)
                }
                .mask(
                    LinearGradient(
                        gradient: Gradient(stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.025),
                            .init(color: .black, location: 0.96),
                            .init(color: .clear, location: 1.0)
                        ]),
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .onAppear {
                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                }
                .onChange(of: scrollKey) { _ in
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                    }
                }
                .onChange(of: isExpanded) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: isSmallScreen ? 110 : 160, maxHeight: .infinity)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(red: 0.06, green: 0.07, blue: 0.12).opacity(0.62))
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.white.opacity(0.055))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [.white.opacity(0.20), .white.opacity(0.07)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
        )
        .shadow(color: .black.opacity(0.28), radius: 16, y: 6)
    }

    @ViewBuilder
    private func captionRow(item: LiveCaptionEntry, isLatest: Bool) -> some View {
        let tagColor = captionTagColor(item.role)
        let isAgent = (item.role == .agent)
        let isSystem = (item.role == .system)

        HStack(alignment: .top, spacing: 9) {
            Text(captionTag(item.role))
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(tagColor)
                .frame(minWidth: 32)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(tagColor.opacity(0.18), in: Capsule())
                .overlay(Capsule().stroke(tagColor.opacity(0.32), lineWidth: 0.6))
                .padding(.top, 2)

            Text(item.text)
                .font(.system(size: isAgent ? 13.8 : 14.5, weight: item.role == .user ? .medium : .regular))
                .lineSpacing(4.5)
                .foregroundStyle(.white.opacity(isLatest ? 0.96 : (isAgent ? 0.82 : 0.86)))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, (isAgent || isSystem) ? 8 : 3)
        .background {
            if isAgent {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.orange.opacity(0.085))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(Color.orange.opacity(0.22), lineWidth: 0.6)
                    )
            } else if isSystem {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(Color.red.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(Color.red.opacity(0.24), lineWidth: 0.6)
                    )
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
        case .user: return Color(red: 0.34, green: 0.86, blue: 1.0)
        case .assistant: return Color(red: 0.64, green: 0.70, blue: 1.0)
        case .agent: return Color(red: 1.0, green: 0.72, blue: 0.28)
        case .system: return Color(red: 1.0, green: 0.45, blue: 0.48)
        }
    }

    // MARK: - 底部控制栏

    private var audioOutputLabel: String {
        if let ext = live.externalAudioRouteName {
            return String(ext.prefix(6))
        }
        return live.preferSpeaker ? "扬声器" : "听筒"
    }

    private var audioOutputIcon: String {
        if live.externalAudioRouteName != nil {
            return "airpodspro"
        }
        return live.preferSpeaker ? "speaker.wave.2.fill" : "iphone.gen3"
    }

    private var bottomControlDock: some View {
        HStack(spacing: 0) {
            // 扬声器 / 听筒 / 外接耳机显示（P2-4）
            dockButton(
                icon: audioOutputIcon,
                label: audioOutputLabel,
                active: live.externalAudioRouteName != nil || live.preferSpeaker,
                activeBg: live.externalAudioRouteName != nil ? Color.cyan.opacity(0.30) : .white.opacity(0.16),
                fg: .white
            ) {
                if let ext = live.externalAudioRouteName {
                    state.showToast("当前音频由「\(ext)」接管")
                } else {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    live.toggleSpeaker()
                }
            }
            .frame(maxWidth: .infinity)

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
            .frame(maxWidth: .infinity)

            // P1-9: 按当前状态动态切换第 3 按钮：执行中 -> 停止任务；播报中 -> 打断；平时 -> 路由切换菜单
            Group {
                if case .runningAgent = live.phase {
                    dockButton(
                        icon: "stop.fill",
                        label: "停止任务",
                        active: true,
                        activeBg: Color.orange.opacity(0.92),
                        fg: .white
                    ) {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        live.stopRunningAgentTask()
                    }
                } else if case .speaking = live.phase {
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
                        if live.config.routingMode != .voiceOnly {
                            Divider()
                            Button {
                                live.setConfirmBeforeDispatch(!live.config.confirmBeforeDispatch)
                                state.showToast(live.config.confirmBeforeDispatch ? "已开启派发任务前确认" : "已关闭派发任务前确认")
                            } label: {
                                if live.config.confirmBeforeDispatch {
                                    Label("派发任务前先确认", systemImage: "checkmark.shield.fill")
                                } else {
                                    Label("派发任务前先确认", systemImage: "shield")
                                }
                            }
                        }
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .background(.white.opacity(0.13), in: Circle())
                                .overlay(Circle().stroke(.white.opacity(0.15), lineWidth: 0.7))
                            Text(live.config.routingMode.shortLabel)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.74))
                                .lineLimit(1)
                        }
                    }
                    .accessibilityLabel("切换 Antigravity 桥接模式，当前 \(live.config.routingMode.label)")
                }
            }
            .frame(maxWidth: .infinity)

            // 挂断退出（显式终止通话并收起悬浮按钮）
            dockButton(
                icon: "xmark",
                label: "挂断",
                active: true,
                activeBg: Color.red,
                fg: .white
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                live.stopSession(force: true)
                dismiss()
            }
            .frame(maxWidth: .infinity)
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
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(fg)
                    .frame(width: 56, height: 56)
                    .background(active ? activeBg : .white.opacity(0.12), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(active ? 0.26 : 0.14), lineWidth: 0.7))
                    .shadow(color: active ? activeBg.opacity(0.32) : .clear, radius: 10, y: 3)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.74))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - 通话中快捷切换模型与音色弹窗（P1-7: 全量检索不截断）

private struct QuickLiveModelSheet: View {
    @ObservedObject private var live = RealtimeVoiceManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Environment(\.dismiss) private var dismiss

    var onApplyAndReconnect: () -> Void
    var onOpenFullSettings: () -> Void

    @State private var selectedModel: String = ""
    @State private var selectedVoice: String = ""
    @State private var searchQuery: String = ""
    @State private var isLoadingModels = false
    @State private var fetchError: String? = nil

    private static let quickVoices = ["Ara", "Rex", "Sal", "Eve", "Leo", "Una", "alloy", "coral", "verse", "shimmer"]

    private var filteredModels: [String] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return live.config.cachedModels }
        return live.config.cachedModels.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("输入或选择实时语音模型 ID", text: $selectedModel)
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
                        .accessibilityLabel("刷新模型列表")
                    }

                    if let err = fetchError {
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                    }

                    if live.config.cachedModels.count > 6 {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                            TextField("筛选全部 \(live.config.cachedModels.count) 个模型…", text: $searchQuery)
                                .font(.system(size: 13.5))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if !searchQuery.isEmpty {
                                Button {
                                    searchQuery = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    ForEach(filteredModels, id: \.self) { m in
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
                } header: {
                    Text("实时语音模型（动态拉取，全量可选）")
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
            .scrollDismissesKeyboard(.interactively)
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
