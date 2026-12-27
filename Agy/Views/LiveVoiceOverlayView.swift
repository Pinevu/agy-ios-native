import AVKit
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
    @State private var showAudioRouteSheet = false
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
            let hasCaptions = live.showCaptions && !live.captions.isEmpty
            let expanded = hasCaptions && isCaptionsExpanded
            let isTwoPaneActive = isLandscapeSplit && hasCaptions && !expanded
            let contentMaxW: CGFloat = isWideLayout ? (isLandscapeSplit ? 960 : 780) : .infinity
            let hasAgentPill = (live.activeAgentStep != nil)

            // 按是否展开字幕与屏幕尺寸自适应分配空间：iPad 横屏采用宽松双栏（左舞台 + 右字幕/确认区）
            let orbDiameter: CGFloat = {
                if isTwoPaneActive {
                    return min(236, max(168, min(availH * 0.36, availW * 0.21)))
                }
                if hasCaptions {
                    return isSmallScreen
                        ? min(114, max(96, availH * 0.175))
                        : (isWideLayout ? min(164, max(132, availH * 0.175)) : min(144, max(120, availH * 0.182)))
                } else {
                    return isSmallScreen
                        ? min(188, max(152, availH * 0.27))
                        : (isWideLayout ? min(260, max(200, min(availH, availW) * 0.32)) : min(232, max(176, availH * 0.29)))
                }
            }()
            let glowCenterX: CGFloat = isTwoPaneActive ? 0.21 : 0.5
            let glowCenterY: CGFloat = isTwoPaneActive ? 0.47 : (expanded ? 0.12 : (hasCaptions ? 0.23 : 0.44))

            ZStack {
                ambientBackdrop(centerX: glowCenterX, centerY: glowCenterY, isWide: isWideLayout)
                    .ignoresSafeArea()

                VStack(spacing: 0) {
                    if isWideLayout {
                        // iPad 宽屏单行一体化顶栏：统一 38pt 高度、左右与下方双栏边缘对齐，消除双排堆叠与居中偏斜
                        wideTopBar
                            .padding(.horizontal, 28)
                            .padding(.top, 12)
                            .padding(.bottom, 4)
                            .frame(maxWidth: 1380)
                            .layoutPriority(2)
                    } else {
                        compactTopBar
                            .padding(.horizontal, 16)
                            .padding(.top, 6)
                            .layoutPriority(2)

                        if live.isConfigured {
                            compactSubStatusRow
                                .padding(.horizontal, 18)
                                .padding(.top, 8)
                                .layoutPriority(2)
                        }
                    }

                    if !live.isConfigured {
                        unconfiguredView
                            .frame(maxWidth: isWideLayout ? 620 : .infinity)
                    } else if isTwoPaneActive {
                        // iPad 横屏专属宽屏双栏：左侧纯粹稳固的语音球舞台，右侧全宽字幕流 + 底部确认卡
                        HStack(alignment: .center, spacing: 28) {
                            VStack(spacing: 14) {
                                Spacer(minLength: 12)

                                liveOrbSection(containerSize: orbDiameter, compactLayout: false, isWide: true)
                                    .transition(.opacity.combined(with: .scale(scale: 0.94)))

                                if let step = live.activeAgentStep {
                                    agentActivityPill(step: step, isWide: true)
                                        .padding(.top, 4)
                                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                                }

                                if case .error(let msg) = live.phase {
                                    errorBanner(msg)
                                        .padding(.top, 4)
                                }

                                Spacer(minLength: 12)
                            }
                            .frame(width: min(420, max(310, availW * 0.35)))

                            VStack(spacing: 14) {
                                captionsPanel(
                                    isExpanded: false,
                                    isSmallScreen: false,
                                    isWide: true,
                                    isLandscapeSplit: true
                                )
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .layoutPriority(1)
                                .transition(.opacity.combined(with: .move(edge: .trailing)))

                                if let pending = live.pendingAgentDispatch {
                                    pendingDispatchConfirmationCard(pending, isWide: true)
                                        .layoutPriority(2)
                                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .padding(.horizontal, 28)
                        .padding(.top, 14)
                        .padding(.bottom, 16)
                        .frame(maxWidth: 1380, maxHeight: .infinity)
                        .layoutPriority(1)

                        bottomControlDock(isWide: true)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 18)
                            .layoutPriority(2)
                    } else {
                        if expanded {
                            compactLiveStatusBar
                                .padding(.horizontal, isWideLayout ? 28 : 16)
                                .padding(.top, 10)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        } else {
                            if !hasCaptions {
                                Spacer(minLength: 12)
                            } else {
                                Spacer()
                                    .frame(height: isSmallScreen ? 6 : 12)
                            }

                            liveOrbSection(containerSize: orbDiameter, compactLayout: hasCaptions, isWide: isWideLayout)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .scale(scale: 0.94)))

                            if let step = live.activeAgentStep {
                                agentActivityPill(step: step, isWide: isWideLayout)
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
                                .padding(.horizontal, isWideLayout ? 24 : 16)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                        }

                        if !isWideLayout, let pending = live.pendingAgentDispatch {
                            pendingDispatchConfirmationCard(pending, isWide: false)
                                .padding(.top, hasCaptions ? 8 : 12)
                                .padding(.horizontal, 14)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }

                        if hasCaptions {
                            captionsPanel(
                                isExpanded: expanded,
                                isSmallScreen: isSmallScreen,
                                isWide: isWideLayout,
                                isLandscapeSplit: isLandscapeSplit
                            )
                            .padding(.horizontal, isWideLayout ? 24 : 14)
                            .padding(.top, expanded ? 10 : (isSmallScreen ? 10 : 14))
                            .padding(.bottom, 12)
                            .frame(maxWidth: contentMaxW, maxHeight: .infinity)
                            .layoutPriority(1)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        } else {
                            Spacer(minLength: 12)
                        }

                        if isWideLayout, let pending = live.pendingAgentDispatch {
                            pendingDispatchConfirmationCard(pending, isWide: true)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 12)
                                .frame(maxWidth: contentMaxW)
                                .layoutPriority(2)
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }

                        bottomControlDock(isWide: isWideLayout)
                            .padding(.horizontal, isWideLayout ? 24 : 16)
                            .padding(.bottom, isSmallScreen ? 10 : (isWideLayout ? 18 : 14))
                            .layoutPriority(2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.spring(response: 0.40, dampingFraction: 0.86), value: hasCaptions)
                .animation(.spring(response: 0.38, dampingFraction: 0.86), value: expanded)
                .animation(.easeOut(duration: 0.22), value: hasAgentPill)
                .animation(.spring(response: 0.34, dampingFraction: 0.86), value: live.pendingAgentDispatch?.id)
                .animation(.easeInOut(duration: 0.24), value: speakerVerify.showTransientFilteredAlert)
                .background {
                    // iPad 外接键盘快捷操作（⌘↩ 确认派发、Esc 取消确认/打断播报、⌘M 静音切换）
                    Group {
                        Button("") {
                            if live.pendingAgentDispatch != nil {
                                live.confirmPendingAgentDispatch()
                            }
                        }
                        .keyboardShortcut(.return, modifiers: .command)

                        Button("") {
                            if live.pendingAgentDispatch != nil {
                                live.cancelPendingAgentDispatch()
                            } else if case .speaking = live.phase {
                                live.interruptNow()
                            }
                        }
                        .keyboardShortcut(.escape, modifiers: [])

                        Button("") {
                            live.toggleMute()
                        }
                        .keyboardShortcut("m", modifiers: .command)
                    }
                    .frame(width: 0, height: 0)
                    .opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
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
        .sheet(isPresented: $showAudioRouteSheet) {
            LiveAudioRouteSheet(
                live: live,
                isPadDevice: isPadDevice,
                onSelect: { option in
                    live.selectAudioRoute(option)
                    showAudioRouteSheet = false
                }
            )
            .preferredColorScheme(.dark)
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
            .agyPresentationDetents([.medium, .large])
            .agyDragIndicatorVisible()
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

    /// iPhone 窄屏单行副状态条：将「会话上下文」与「瞬态声纹拦截提醒」合二为一
    @ViewBuilder
    private var compactSubStatusRow: some View {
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
                        .foregroundStyle(.white.opacity(0.74))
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

    private func ambientBackdrop(centerX: CGFloat, centerY: CGFloat, isWide: Bool) -> some View {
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
                center: UnitPoint(x: centerX, y: centerY),
                startRadius: 16,
                endRadius: isWide ? 440 : 340
            )
            .animation(.easeOut(duration: 0.38), value: live.phase)
            .animation(.spring(response: 0.45, dampingFraction: 0.88), value: centerX)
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

    // MARK: - 顶部栏（iPad 单行一体化工具栏 / iPhone 极简圆钮）

    /// iPad 宽屏单行一体化顶栏：左（浮窗返回 | 会话上下文/声纹提醒）+ 右（单行音色模式胶囊 + 双联「字幕 | 设置」胶囊）
    private var wideTopBar: some View {
        let showFilterBanner = speakerVerify.isEffectivelyActive && speakerVerify.showTransientFilteredAlert
        let scoreText = speakerVerify.lastRealtimeScore.map { String(format: " · %.2f", $0) } ?? ""
        let barH: CGFloat = 38

        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    minimizeOrClose()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: live.isCallOngoing ? "pip.enter" : "chevron.down")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(live.isCallOngoing ? "浮窗返回" : "关闭")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 14)
                    .frame(height: barH)
                    .background(.white.opacity(0.09), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.6))
                }
                .buttonStyle(.plain)
                .layoutPriority(2)
                .accessibilityLabel(live.isCallOngoing ? "最小化为悬浮通话按钮，返回文本聊天" : "关闭实时语音页面")

                if speakerVerify.isEffectivelyActive && !showFilterBanner {
                    Button {
                        openLiveSettingsSafely(initialTab: 3)
                    } label: {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.mint)
                            .frame(width: barH, height: barH)
                            .background(Color.mint.opacity(0.12), in: Circle())
                            .overlay(Circle().stroke(Color.mint.opacity(0.28), lineWidth: 0.6))
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(2)
                    .accessibilityLabel("端侧声纹门禁已开启，点击查看或调整阈值")
                }

                if live.isConfigured {
                    if showFilterBanner {
                        Button {
                            openLiveSettingsSafely(initialTab: 3)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "hand.raised.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Color.orange)
                                Text("已过滤非机主人声\(scoreText)")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(Color.orange.opacity(0.95))
                                    .lineLimit(1)
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.orange.opacity(0.72))
                            }
                            .padding(.horizontal, 13)
                            .frame(height: barH)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .overlay(Capsule().stroke(Color.orange.opacity(0.40), lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .accessibilityLabel("已过滤非机主人声，点击调整声纹阈值")
                    } else if let title = boundSessionDisplayTitle {
                        Rectangle()
                            .fill(.white.opacity(0.14))
                            .frame(width: 1, height: 18)

                        Button {
                            minimizeOrClose()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "bubble.left.and.bubble.right.fill")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(phaseColors[0])
                                Text(title)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.80))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if live.isCallOngoing {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.42))
                                }
                            }
                            .padding(.horizontal, 12)
                            .frame(height: barH)
                            .background(.white.opacity(0.05), in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.09), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: 420, alignment: .leading)
                        .accessibilityLabel("返回聊天页查看会话「\(title)」，通话保持在悬浮按钮中")
                    }
                }
            }

            Spacer(minLength: 16)

            HStack(spacing: 10) {
                Button {
                    showQuickModelSheet = true
                } label: {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7.5, height: 7.5)
                        Text(live.config.trimmedVoice)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("·")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white.opacity(0.35))
                        Text(live.config.routingMode.shortLabel)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.74))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: barH)
                    .background(.white.opacity(0.09), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.6))
                }
                .buttonStyle(.plain)
                .layoutPriority(2)
                .accessibilityLabel("切换实时语音音色与模式，当前 \(live.config.trimmedVoice)，\(live.config.routingMode.label)")

                // 双联毛玻璃工具胶囊（字幕 | 设置）
                HStack(spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            live.toggleCaptions()
                        }
                    } label: {
                        HStack(spacing: 5.5) {
                            Image(systemName: live.showCaptions ? "captions.bubble.fill" : "captions.bubble")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("字幕")
                                .font(.system(size: 13.5, weight: .medium))
                        }
                        .foregroundStyle(live.showCaptions ? .white : .white.opacity(0.54))
                        .padding(.horizontal, 13)
                        .frame(height: barH)
                        .background(live.showCaptions ? .white.opacity(0.10) : .clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(live.showCaptions ? "隐藏实时字幕" : "显示实时字幕")

                    Rectangle()
                        .fill(.white.opacity(0.14))
                        .frame(width: 0.6, height: 18)

                    Button {
                        openLiveSettingsSafely()
                    } label: {
                        HStack(spacing: 5.5) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 13.5, weight: .medium))
                            Text("设置")
                                .font(.system(size: 13.5, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 13)
                        .frame(height: barH)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开实时语音设置")
                }
                .background(.white.opacity(0.09))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.6))
                .layoutPriority(2)
            }
        }
        .frame(height: barH)
        .animation(.easeInOut(duration: 0.22), value: showFilterBanner)
    }

    private var compactTopBar: some View {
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
        let fpsInterval: TimeInterval = {
            if #available(iOS 16.0, *) { return 1.0 / 24.0 }
            return 1.0 / 16.0
        }()
        return HStack(spacing: 12) {
            TimelineView(.animation(minimumInterval: fpsInterval, paused: isPaused)) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let energy = Double(min(1.0, max(0.0, live.audioLevel)))
                let pulse = 1.0 + sin(t * 2.4) * 0.05 + energy * 0.18

                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [phaseColors[0].opacity(0.36), phaseColors[0].opacity(0.0)],
                                center: .center,
                                startRadius: 8,
                                endRadius: 20
                            )
                        )
                        .frame(width: 40, height: 40)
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

    private func liveOrbSection(containerSize: CGFloat, compactLayout: Bool = false, isWide: Bool = false) -> some View {
        let coreSize = containerSize * 0.64
        let haloSize = containerSize * 0.82
        let ringBase = containerSize * 0.86
        let isPaused = !live.phase.isActiveSession || showSettings || showQuickModelSheet
        let orbInterval: TimeInterval = {
            if #available(iOS 16.0, *) { return 1.0 / 30.0 }
            return 1.0 / 20.0
        }()

        return VStack(spacing: compactLayout ? 8 : (containerSize < 190 ? 12 : 18)) {
            TimelineView(.animation(minimumInterval: orbInterval, paused: isPaused)) { timeline in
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
                        .fill(
                            RadialGradient(
                                colors: [
                                    phaseColors[0].opacity(0.34 + energy * 0.20),
                                    phaseColors[0].opacity(0.12 + energy * 0.08),
                                    phaseColors[0].opacity(0.0)
                                ],
                                center: .center,
                                startRadius: coreSize * 0.28,
                                endRadius: haloSize * 0.62
                            )
                        )
                        .frame(width: haloSize * 1.24, height: haloSize * 1.24)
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
                    .shadow(color: phaseColors[0].opacity(0.38), radius: compactLayout ? 10 : 14, y: 3)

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

            VStack(spacing: isWide ? 5 : 3) {
                Text(live.isMuted ? "麦克风已静音" : (live.isPreparingSessionContext ? "正在同步会话上下文…" : live.phase.title))
                    .font(.system(size: isWide ? (compactLayout ? 19 : 22) : (compactLayout ? 17 : 19), weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if let started = live.callStartedAt, live.phase.isActiveSession {
                        Text(started, style: .timer)
                            .font(.system(size: isWide ? 13.5 : 12.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.64))
                    }
                    if case .speaking = live.phase {
                        Text("· 轻点语音球或开口即可打断")
                            .font(.system(size: isWide ? 13 : 12))
                            .foregroundStyle(.white.opacity(0.56))
                            .lineLimit(1)
                    } else if case .listening = live.phase {
                        Text("· 免按直接说话")
                            .font(.system(size: isWide ? 13 : 12))
                            .foregroundStyle(.white.opacity(0.56))
                    }
                }
            }
        }
    }

    // MARK: - Antigravity 工具执行状态胶囊

    private func agentActivityPill(step: String, isWide: Bool = false) -> some View {
        VStack(spacing: isWide ? 6 : 4) {
            HStack(spacing: 8) {
                ProgressView()
                    .tint(Color(red: 1.0, green: 0.72, blue: 0.28))
                    .scaleEffect(isWide ? 0.78 : 0.72)
                Text(step)
                    .font(.system(size: isWide ? 13.5 : 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
            }
            .padding(.horizontal, isWide ? 16 : 13)
            .padding(.vertical, isWide ? 7.5 : 6)
            .background(Color.orange.opacity(0.20), in: Capsule())
            .overlay(Capsule().stroke(Color.orange.opacity(0.48), lineWidth: 0.8))

            Text("随时开口插话可立即中止并调整")
                .font(.system(size: isWide ? 11.5 : 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
        }
    }

    // MARK: - 错误提示与快速重试

    /// 派发任务给 Antigravity 前的双通道确认卡片（iPad 宽屏完整展示不截断，支持滚览与键盘 ⌘↩ / Esc）
    private func pendingDispatchConfirmationCard(_ pending: PendingAgentDispatch, isWide: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: isWide ? 12 : 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: isWide ? 14 : 12.5, weight: .bold))
                    .foregroundStyle(Color(red: 1.0, green: 0.74, blue: 0.28))
                Text("确认派发给 Antigravity？")
                    .font(.system(size: isWide ? 15 : 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 6)
                Text(isWide ? "可口头说“确认/取消” · ⌘↩ 确认" : "可口头说“确认/取消”")
                    .font(.system(size: isWide ? 11.5 : 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.56))
            }

            if isWide {
                ScrollView(.vertical, showsIndicators: true) {
                    Text(pending.prompt)
                        .font(.system(size: 14.5))
                        .lineSpacing(4.5)
                        .foregroundStyle(.white.opacity(0.90))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 124)
            } else {
                Text(pending.prompt)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: isWide ? 14 : 10) {
                Button {
                    live.cancelPendingAgentDispatch()
                } label: {
                    Text("取消")
                        .font(.system(size: isWide ? 15 : 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, isWide ? 11.5 : 9)
                        .background(.white.opacity(0.11), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.7))
                }
                .buttonStyle(.plain)

                Button {
                    live.confirmPendingAgentDispatch()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: isWide ? 15 : 13.5, weight: .semibold))
                        Text("确认派发")
                            .font(.system(size: isWide ? 15 : 13.5, weight: .semibold))
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, isWide ? 11.5 : 9)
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
        .padding(.horizontal, isWide ? 18 : 14)
        .padding(.vertical, isWide ? 15 : 12)
        .background(
            RoundedRectangle(cornerRadius: isWide ? 22 : 18, style: .continuous)
                .fill(Color(red: 0.14, green: 0.11, blue: 0.08).opacity(0.94))
                .overlay(
                    RoundedRectangle(cornerRadius: isWide ? 22 : 18, style: .continuous)
                        .stroke(Color.orange.opacity(0.48), lineWidth: 0.9)
                )
        )
        .shadow(color: .black.opacity(0.32), radius: 16, y: 6)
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

    private func captionsPanel(
        isExpanded: Bool,
        isSmallScreen: Bool,
        isWide: Bool = false,
        isLandscapeSplit: Bool = false
    ) -> some View {
        let lastEntry = live.captions.last
        let scrollKey = "\(live.captions.count)-\(lastEntry?.id.uuidString ?? "")-\(lastEntry?.text.count ?? 0)"
        let bottomAnchorId = "live-captions-bottom-anchor"
        let expandLabel: String = {
            if isLandscapeSplit {
                return isExpanded ? "双栏" : "全宽"
            }
            return isExpanded ? "收起" : "展开"
        }()

        return VStack(spacing: 0) {
            // 顶部微透明标题栏
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)

                Text("实时字幕")
                    .font(.system(size: isWide ? 13.5 : 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.84))

                Text("\(live.captions.count)")
                    .font(.system(size: isWide ? 11.5 : 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.58))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.white.opacity(0.08), in: Capsule())

                Spacer(minLength: 8)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    isCaptionsExpanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: isWide ? 11 : 10, weight: .semibold))
                        Text(expandLabel)
                            .font(.system(size: isWide ? 12.5 : 11, weight: .medium))
                    }
                    .foregroundStyle(.white.opacity(0.82))
                    .padding(.horizontal, isWide ? 12 : 9)
                    .padding(.vertical, isWide ? 5.5 : 4)
                    .background(.white.opacity(0.11), in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "恢复分栏语音视图" : "切换全宽字幕阅读模式")
            }
            .padding(.horizontal, isWide ? 18 : 14)
            .padding(.vertical, isWide ? 11 : 9)

            Rectangle()
                .fill(.white.opacity(0.08))
                .frame(height: 0.6)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: isWide ? 14 : 11) {
                        ForEach(live.captions) { item in
                            let isLatest = (item.id == lastEntry?.id)
                            captionRow(item: item, isLatest: isLatest, isWide: isWide)
                                .id(item.id)
                        }

                        Color.clear
                            .frame(height: 10)
                            .id(bottomAnchorId)
                    }
                    .padding(.horizontal, isWide ? 16 : 10)
                    .padding(.top, isWide ? 14 : 12)
                    .padding(.bottom, 12)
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
    private func captionRow(item: LiveCaptionEntry, isLatest: Bool, isWide: Bool = false) -> some View {
        let isPendingTaskNote = (item.role == .system && item.text.hasPrefix("待确认任务："))
        let tagColor = isPendingTaskNote ? Color(red: 1.0, green: 0.74, blue: 0.28) : captionTagColor(item.role)
        let isAgent = (item.role == .agent)
        let isSystem = (item.role == .system)
        let bodySize: CGFloat = isWide ? (isAgent ? 14.5 : 15.5) : (isAgent ? 13.8 : 14.5)

        HStack(alignment: .top, spacing: isWide ? 11 : 9) {
            Text(isPendingTaskNote ? "待确认" : captionTag(item.role))
                .font(.system(size: isWide ? 11 : 10.5, weight: .bold))
                .foregroundStyle(tagColor)
                .frame(minWidth: isWide ? 38 : 32)
                .padding(.horizontal, isWide ? 7 : 6)
                .padding(.vertical, isWide ? 3 : 2.5)
                .background(tagColor.opacity(0.18), in: Capsule())
                .overlay(Capsule().stroke(tagColor.opacity(0.32), lineWidth: 0.6))
                .padding(.top, 2)

            Text(item.text)
                .font(.system(size: bodySize, weight: item.role == .user ? .medium : .regular))
                .lineSpacing(isWide ? 5.5 : 4.5)
                .foregroundStyle(.white.opacity(isLatest ? 0.96 : (isAgent ? 0.82 : 0.88)))
                .lineLimit(isPendingTaskNote ? 2 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(.horizontal, isWide ? 11 : 8)
        .padding(.vertical, (isAgent || isSystem) ? (isWide ? 10 : 8) : (isWide ? 4 : 3))
        .background {
            if isAgent || isPendingTaskNote {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.orange.opacity(0.085))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.orange.opacity(0.24), lineWidth: 0.6)
                    )
            } else if isSystem {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.red.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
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

    // MARK: - 底部控制栏（iPhone 均分底栏 / iPad 毛玻璃悬浮胶囊底座）

    private var isPadDevice: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    private var audioOutputLabel: String {
        let active = live.activeAudioRoute
        if active.isExternal {
            return String(active.name.prefix(6))
        }
        if isPadDevice {
            return "扬声器"
        }
        return active.kind == .receiver ? "听筒" : "扬声器"
    }

    private var audioOutputIcon: String {
        let active = live.activeAudioRoute
        if active.isExternal {
            return active.systemImage
        }
        if isPadDevice {
            return "speaker.wave.2.fill"
        }
        return active.kind == .receiver ? "iphone.gen3" : "speaker.wave.2.fill"
    }

    @ViewBuilder
    private func bottomControlDock(isWide: Bool) -> some View {
        let btnSize: CGFloat = isWide ? 58 : 56
        let activeRoute = live.activeAudioRoute
        let controls = HStack(spacing: isWide ? 24 : 0) {
            // 音频输出设备切换（扬声器 / 听筒 / 蓝牙耳机 / 车载蓝牙 / 有线耳机 / AirPlay）
            dockButton(
                icon: audioOutputIcon,
                label: audioOutputLabel,
                active: activeRoute.isExternal || activeRoute.kind == .speaker || isPadDevice,
                activeBg: activeRoute.isExternal ? Color.cyan.opacity(0.30) : .white.opacity(0.16),
                fg: .white,
                size: btnSize
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                live.refreshAvailableAudioRoutes()
                showAudioRouteSheet = true
            }
            .frame(maxWidth: isWide ? nil : .infinity)

            // 静音麦克风
            dockButton(
                icon: live.isMuted ? "mic.slash.fill" : "mic.fill",
                label: live.isMuted ? "已静音" : "麦克风",
                active: live.isMuted,
                activeBg: Color.red.opacity(0.85),
                fg: .white,
                size: btnSize
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                live.toggleMute()
            }
            .frame(maxWidth: isWide ? nil : .infinity)

            // P1-9: 按当前状态动态切换第 3 按钮：执行中 -> 停止任务；播报中 -> 打断；平时 -> 路由切换菜单
            Group {
                if case .runningAgent = live.phase {
                    dockButton(
                        icon: "stop.fill",
                        label: "停止任务",
                        active: true,
                        activeBg: Color.orange.opacity(0.92),
                        fg: .white,
                        size: btnSize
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
                        fg: .white,
                        size: btnSize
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
                                .font(.system(size: isWide ? 21 : 20, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: btnSize, height: btnSize)
                                .background(.white.opacity(0.13), in: Circle())
                                .overlay(Circle().stroke(.white.opacity(0.15), lineWidth: 0.7))
                            Text(live.config.routingMode.shortLabel)
                                .font(.system(size: isWide ? 12 : 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                    }
                    .accessibilityLabel("切换 Antigravity 桥接模式，当前 \(live.config.routingMode.label)")
                }
            }
            .frame(maxWidth: isWide ? nil : .infinity)

            // 挂断退出（显式终止通话并收起悬浮按钮）
            dockButton(
                icon: "xmark",
                label: "挂断",
                active: true,
                activeBg: Color.red,
                fg: .white,
                size: btnSize
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                live.stopSession(force: true)
                dismiss()
            }
            .frame(maxWidth: isWide ? nil : .infinity)
        }

        if isWide {
            controls
                .padding(.horizontal, 28)
                .padding(.vertical, 12)
                .background(
                    ZStack {
                        Capsule()
                            .fill(Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.78))
                        Capsule()
                            .fill(.white.opacity(0.06))
                    }
                )
                .overlay(
                    Capsule()
                        .stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.22), .white.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.8
                        )
                )
                .shadow(color: .black.opacity(0.38), radius: 20, y: 8)
        } else {
            controls
        }
    }

    private func dockButton(
        icon: String,
        label: String,
        active: Bool,
        activeBg: Color,
        fg: Color,
        size: CGFloat = 56,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: size >= 58 ? 21 : 20, weight: .semibold))
                    .foregroundStyle(fg)
                    .frame(width: size, height: size)
                    .background(active ? activeBg : .white.opacity(0.12), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(active ? 0.26 : 0.14), lineWidth: 0.7))
                    .shadow(color: active ? activeBg.opacity(0.32) : .clear, radius: 10, y: 3)
                Text(label)
                    .font(.system(size: size >= 58 ? 12 : 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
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
        AgyNavStack {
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
            .agyScrollDismissesKeyboardInteractively()
            .navigationTitle("切换语音模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        live.config.model = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
                        live.config.voice = selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines)
                        onApplyAndReconnect()
                    } label: {
                        Text("应用并重连")
                            .fontWeight(.semibold)
                    }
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

// MARK: - 通话音频输出设备切换面板（扬声器 / 听筒 / 蓝牙 / 车载 / AirPlay）

private struct LiveAudioRouteSheet: View {
    @ObservedObject var live: RealtimeVoiceManager
    let isPadDevice: Bool
    let onSelect: (LiveAudioRouteOption) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var systemPickerTriggerSeq: Int = 0

    private var displayedRoutes: [LiveAudioRouteOption] {
        if !live.availableAudioRoutes.isEmpty {
            return live.availableAudioRoutes
        }
        return isPadDevice ? [.builtInSpeaker] : [.builtInSpeaker, .builtInReceiver]
    }

    private var sheetHeight: CGFloat {
        // 标题区 + 每行设备约 62pt + 底部系统 AirPlay/蓝牙行 + 底部留白
        let rows = CGFloat(max(2, displayedRoutes.count))
        return min(520, max(270, 152 + rows * 62))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("选择音频输出")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 30, height: 30)
                        .background(.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 8) {
                    ForEach(displayedRoutes) { option in
                        let isActive = (live.activeAudioRoute.id == option.id)
                            || (!option.isExternal && live.activeAudioRoute.kind == option.kind)
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            onSelect(option)
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: option.systemImage)
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(isActive ? Color.cyan : .white.opacity(0.88))
                                    .frame(width: 38, height: 38)
                                    .background(
                                        (isActive ? Color.cyan.opacity(0.20) : Color.white.opacity(0.09)),
                                        in: Circle()
                                    )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.name)
                                        .font(.system(size: 15.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(isActive ? "当前输出 · \(option.subtitle)" : option.subtitle)
                                        .font(.system(size: 12))
                                        .foregroundStyle(isActive ? Color.cyan.opacity(0.92) : .white.opacity(0.56))
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 8)

                                if isActive {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 20))
                                        .foregroundStyle(Color.cyan)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(isActive ? Color.cyan.opacity(0.12) : Color.white.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(isActive ? Color.cyan.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 0.8)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    // 呼出系统级 AirPlay / A2DP 蓝牙音箱路由选择器（发现未在 availableInputs 中的纯输出外设）
                    HStack(spacing: 14) {
                        Image(systemName: "airplayaudio")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(width: 38, height: 38)
                            .background(Color.white.opacity(0.09), in: Circle())

                        VStack(alignment: .leading, spacing: 2) {
                            Text("更多蓝牙 / AirPlay 设备")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white)
                            Text("打开系统音频路由选择纯蓝牙音箱或隔空播放")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.54))
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        LiveSystemRoutePickerView(
                            triggerSeq: systemPickerTriggerSeq,
                            onWillPresent: {
                                live.prepareForSystemRoutePicker()
                            },
                            onDidDismiss: {
                                live.didDismissSystemRoutePicker()
                            }
                        )
                        .frame(width: 36, height: 36)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color.white.opacity(0.08), lineWidth: 0.8)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        live.prepareForSystemRoutePicker()
                        systemPickerTriggerSeq &+= 1
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 18)
            }
        }
        .background(Color(red: 0.08, green: 0.09, blue: 0.12).ignoresSafeArea())
        .agyPresentationDetents([.height(sheetHeight), .medium])
        .agyDragIndicatorVisible()
        .onAppear {
            live.refreshAvailableAudioRoutes()
        }
    }
}

private struct LiveSystemRoutePickerView: UIViewRepresentable {
    let triggerSeq: Int
    let onWillPresent: () -> Void
    let onDidDismiss: () -> Void

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var lastTriggerSeq: Int = 0
        let onWillPresent: () -> Void
        let onDidDismiss: () -> Void

        init(onWillPresent: @escaping () -> Void, onDidDismiss: @escaping () -> Void) {
            self.onWillPresent = onWillPresent
            self.onDidDismiss = onDidDismiss
        }

        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            onWillPresent()
        }

        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            onDidDismiss()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onWillPresent: onWillPresent, onDidDismiss: onDidDismiss)
    }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = UIColor.white.withAlphaComponent(0.9)
        picker.activeTintColor = UIColor.systemCyan
        picker.prioritizesVideoDevices = false
        picker.delegate = context.coordinator
        context.coordinator.lastTriggerSeq = triggerSeq
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        guard context.coordinator.lastTriggerSeq != triggerSeq else { return }
        context.coordinator.lastTriggerSeq = triggerSeq
        DispatchQueue.main.async {
            if let btn = uiView.subviews.compactMap({ $0 as? UIButton }).first {
                btn.sendActions(for: .touchUpInside)
            }
        }
    }
}
