import SwiftUI
import UIKit

final class AgyAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Task { @MainActor in
            LocalNotificationManager.shared.configureDelegate()
            if SpeakerVerificationManager.shared.isEffectivelyActive {
                SpeakerVerificationManager.shared.preloadModelInBackground(priority: .utility)
            }
        }
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        LiveActivityManager.terminateAllActivitiesSync()
    }
}

@main
struct AgyApp: App {
    @UIApplicationDelegateAdaptor(AgyAppDelegate.self) private var appDelegate
    @StateObject private var state = AppState()
    @StateObject private var router = DeepLinkRouter.shared
    @StateObject private var appLock = AppLockManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .environmentObject(router)
                .environmentObject(appLock)
                .preferredColorScheme(state.colorScheme)
                .tint(appearance.accentTheme.color)
                .onOpenURL { url in
                    router.handle(url: url)
                }
        }
    }
}

/// 隔离观察高频语音/声纹管理器，确保 audioLevel / recordingLevel 以 30Hz 刷新时绝不触发 RootView / ChatView 重绘
private struct GlobalOverlaySyncBridge: View {
    let isLoggedIn: Bool
    let appearanceMode: String
    let isLocked: Bool
    let isPrivacyShieldActive: Bool
    let appLock: AppLockManager

    @ObservedObject private var liveVoice = RealtimeVoiceManager.shared
    @ObservedObject private var speakerVerify = SpeakerVerificationManager.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onAppear { sync() }
            .onChange(of: isLoggedIn) { _ in sync() }
            .onChange(of: appearanceMode) { _ in sync() }
            .onChange(of: isLocked) { _ in sync() }
            .onChange(of: isPrivacyShieldActive) { _ in sync() }
            .onChange(of: liveVoice.shouldShowFloatingButton) { _ in sync() }
            .onChange(of: speakerVerify.sensitiveGateRequest?.id) { _ in sync() }
    }

    private func sync() {
        GlobalOverlayWindowManager.shared.updateInterfaceStyle(mode: appearanceMode)
        let showFloatingCall = isLoggedIn
            && !isLocked
            && !isPrivacyShieldActive
            && liveVoice.shouldShowFloatingButton
        GlobalOverlayWindowManager.shared.updateFloatingVoiceCall(visible: showFloatingCall) {
            RealtimeVoiceManager.shared.requestExpandOverlay()
        }
        let showVoiceprintGate = isLoggedIn
            && !isLocked
            && !isPrivacyShieldActive
            && (speakerVerify.sensitiveGateRequest != nil)
        GlobalOverlayWindowManager.shared.updateVoiceprintGate(
            speakerVerify: speakerVerify,
            appLock: appLock,
            visible: showVoiceprintGate
        )
        GlobalOverlayWindowManager.shared.updateLockOverlay(
            appLock: appLock,
            showLocked: isLocked,
            privacyShieldOnly: isPrivacyShieldActive
        )
    }
}

struct RootView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appLock: AppLockManager
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded = false

    var body: some View {
        ZStack {
            Group {
                if state.isBooting {
                    splash
                } else if state.isLoggedIn {
                    ChatView()
                } else {
                    LoginView()
                }
            }

            if appLock.isLocked || appLock.isPrivacyShieldActive {
                AppLockOverlay(privacyShieldOnly: !appLock.isLocked)
                    .transition(.opacity)
                    .zIndex(99)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: appLock.isLocked)
        .background {
            GlobalOverlaySyncBridge(
                isLoggedIn: state.isLoggedIn,
                appearanceMode: state.appearanceMode,
                isLocked: appLock.isLocked,
                isPrivacyShieldActive: appLock.isPrivacyShieldActive,
                appLock: appLock
            )
        }
        .task {
            guard !loaded else { return }
            loaded = true
            await state.bootstrap()
            state.startRunningPoller()
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .inactive:
                appLock.activatePrivacyShieldIfNeeded()
            case .background:
                RealtimeVoiceManager.shared.handleAppEnteredBackground(isAppLockEnabled: appLock.isEnabled)
                SpeakerVerificationManager.shared.handleAppEnteredBackground()
                appLock.lockIfNeeded()
                state.appEnteredBackground()
            case .active:
                appLock.clearPrivacyShield()
                if appLock.isLocked && !appLock.isAuthenticating {
                    Task { await appLock.unlock() }
                } else if state.isLoggedIn {
                    SpeakerVerificationManager.shared.triggerWakeVerificationIfNeeded(isAppLockActive: appLock.isLocked)
                }
                guard loaded, state.isLoggedIn else { return }
                Task { await state.appBecameActive() }
            @unknown default:
                break
            }
        }
    }

    private var splash: some View {
        VStack(spacing: 16) {
            Image("AppLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(AgyTheme.hairlineStrong, lineWidth: 0.8)
                )
            ProgressView()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AgyTheme.canvas.ignoresSafeArea())
    }
}
