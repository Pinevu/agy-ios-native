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

struct RootView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appLock: AppLockManager
    @ObservedObject private var liveVoice = RealtimeVoiceManager.shared
    @ObservedObject private var speakerVerify = SpeakerVerificationManager.shared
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
        .onAppear {
            syncGlobalOverlays()
        }
        .onChange(of: appLock.isLocked) { _ in
            syncGlobalOverlays()
        }
        .onChange(of: appLock.isPrivacyShieldActive) { _ in
            syncGlobalOverlays()
        }
        .onChange(of: state.appearanceMode) { mode in
            GlobalOverlayWindowManager.shared.updateInterfaceStyle(mode: mode)
        }
        .onChange(of: state.toast) { text in
            GlobalOverlayWindowManager.shared.updateToast(text)
        }
        .onChange(of: state.isLoggedIn) { _ in
            syncGlobalOverlays()
        }
        .onChange(of: liveVoice.shouldShowFloatingButton) { _ in
            syncGlobalOverlays()
        }
        .onChange(of: speakerVerify.sensitiveGateRequest?.id) { _ in
            syncGlobalOverlays()
        }
        .task {
            guard !loaded else { return }
            loaded = true
            syncGlobalOverlays()
            await state.bootstrap()
            state.startRunningPoller()
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .inactive:
                appLock.activatePrivacyShieldIfNeeded()
                syncGlobalOverlays()
            case .background:
                RealtimeVoiceManager.shared.handleAppEnteredBackground(isAppLockEnabled: appLock.isEnabled)
                SpeakerVerificationManager.shared.handleAppEnteredBackground()
                appLock.lockIfNeeded()
                syncGlobalOverlays()
                state.appEnteredBackground()
            case .active:
                appLock.clearPrivacyShield()
                if appLock.isLocked && !appLock.isAuthenticating {
                    Task { await appLock.unlock() }
                } else if state.isLoggedIn {
                    SpeakerVerificationManager.shared.triggerWakeVerificationIfNeeded(isAppLockActive: appLock.isLocked)
                }
                syncGlobalOverlays()
                guard loaded, state.isLoggedIn else { return }
                Task { await state.appBecameActive() }
            @unknown default:
                break
            }
        }
    }

    private func syncGlobalOverlays() {
        GlobalOverlayWindowManager.shared.updateInterfaceStyle(mode: state.appearanceMode)
        let showFloatingCall = state.isLoggedIn
            && !appLock.isLocked
            && !appLock.isPrivacyShieldActive
            && liveVoice.shouldShowFloatingButton
        GlobalOverlayWindowManager.shared.updateFloatingVoiceCall(visible: showFloatingCall) {
            RealtimeVoiceManager.shared.requestExpandOverlay()
        }
        let showVoiceprintGate = state.isLoggedIn
            && !appLock.isLocked
            && !appLock.isPrivacyShieldActive
            && (speakerVerify.sensitiveGateRequest != nil)
        GlobalOverlayWindowManager.shared.updateVoiceprintGate(
            speakerVerify: speakerVerify,
            appLock: appLock,
            visible: showVoiceprintGate
        )
        GlobalOverlayWindowManager.shared.updateLockOverlay(
            appLock: appLock,
            showLocked: appLock.isLocked,
            privacyShieldOnly: appLock.isPrivacyShieldActive
        )
        GlobalOverlayWindowManager.shared.updateToast(state.toast)
    }

    private var splash: some View {
        VStack(spacing: 14) {
            Image("AppLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            ProgressView()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
