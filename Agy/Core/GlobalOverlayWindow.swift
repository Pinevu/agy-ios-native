import SwiftUI
import UIKit

/// 透传事件窗口：永远返回 nil，保证 Toast 悬浮在所有 .sheet / .fullScreenCover 之上且绝不阻挡点击或抢占键盘焦点
private final class PassThroughOverlayWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }
}

/// 区域选择性透传窗口：仅当触点落在悬浮通话胶囊区域内时拦截响应，其余区域 100% 透传给底层聊天、侧栏、键盘与弹层
private final class FloatingCallPassThroughWindow: UIWindow {
    var interactiveFrame: CGRect = .zero

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden,
              !interactiveFrame.isEmpty,
              interactiveFrame.insetBy(dx: -8, dy: -8).contains(point) else {
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

private struct GlobalToastWindowView: View {
    let text: String?

    private var isErrorToast: Bool {
        guard let text else { return false }
        return text.contains("失败") || text.contains("错误") || text.contains("无法") || text.contains("无效")
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            if let text, !text.isEmpty {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isErrorToast ? AgyTheme.crimson : AgyTheme.mint)
                        .frame(width: 7, height: 7)
                    Text(text)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(AgyTheme.textPrimary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(AgyTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isErrorToast ? AgyTheme.crimson.opacity(0.35) : AgyTheme.hairlineStrong, lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.10), radius: 8, y: 3)
                .padding(.horizontal, 20)
                .padding(.top, 56)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: text)
    }
}

/// 顶层全局覆盖窗口管理器：
/// 1. 悬浮实时语音通话按钮独立挂在 alert+5 级区域透传 UIWindow，跨越聊天页、侧边栏历史会话与各类 Sheet 全程可见
/// 2. 应用锁与后台隐私遮罩独立挂在 alert+10 级 UIWindow，彻底覆盖任何打开的 .sheet / .fullScreenCover 与悬浮通话胶囊
/// 3. Toast 独立挂在 alert+20 级透传 UIWindow，保证在任意界面触发提示始终可见
@MainActor
final class GlobalOverlayWindowManager {
    static let shared = GlobalOverlayWindowManager()

    private var floatingVoiceWindow: FloatingCallPassThroughWindow?
    private var floatingVoiceHost: UIHostingController<FloatingVoiceCallView>?
    private var voiceprintGateWindow: UIWindow?
    private var voiceprintGateHost: UIHostingController<AnyView>?
    private var lockWindow: UIWindow?
    private var lockHost: UIHostingController<AnyView>?
    private var toastWindow: PassThroughOverlayWindow?
    private var toastHost: UIHostingController<GlobalToastWindowView>?
    private var hideToastTask: Task<Void, Never>?
    private var currentStyle: UIUserInterfaceStyle = .unspecified

    private init() {}

    private var activeWindowScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
    }

    func updateInterfaceStyle(mode: String) {
        let style: UIUserInterfaceStyle
        switch mode {
        case "light": style = .light
        case "dark": style = .dark
        default: style = .unspecified
        }
        currentStyle = style
        floatingVoiceWindow?.overrideUserInterfaceStyle = style
        voiceprintGateWindow?.overrideUserInterfaceStyle = style
        lockWindow?.overrideUserInterfaceStyle = style
        toastWindow?.overrideUserInterfaceStyle = style
    }

    /// 同步全局悬浮实时语音通话按钮窗口（绝不调用 makeKey，不抢占文本聊天键盘焦点；隐藏再恢复时保留用户拖拽后的位置）
    func updateFloatingVoiceCall(visible: Bool, onExpand: @escaping () -> Void) {
        guard visible else {
            floatingVoiceWindow?.isHidden = true
            return
        }

        if let win = floatingVoiceWindow {
            win.overrideUserInterfaceStyle = currentStyle
            if win.isHidden {
                win.isHidden = false
            }
            return
        }

        guard let scene = activeWindowScene else { return }
        let win = FloatingCallPassThroughWindow(windowScene: scene)
        win.windowLevel = .alert + 5
        win.overrideUserInterfaceStyle = currentStyle
        win.backgroundColor = .clear
        let root = FloatingVoiceCallView(
            onExpand: onExpand,
            onFrameChanged: { [weak win] rect in
                if !rect.isEmpty {
                    win?.interactiveFrame = rect
                }
            }
        )
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        win.rootViewController = host
        win.isHidden = false

        self.floatingVoiceWindow = win
        self.floatingVoiceHost = host
    }

    private func restoreMainAppKeyWindow() {
        guard let scene = activeWindowScene else { return }
        if let mainWin = scene.windows.first(where: { $0.windowLevel == .normal && !$0.isHidden }) {
            if !mainWin.isKeyWindow {
                mainWin.makeKey()
            }
        }
    }

    /// 同步敏感功能与唤醒声纹门禁顶层窗口（alert+8，覆盖所有 .sheet / 全屏通话，支持备用验证且不冲突）
    func updateVoiceprintGate(speakerVerify: SpeakerVerificationManager, appLock: AppLockManager, visible: Bool) {
        guard visible else {
            let hadWindow = voiceprintGateWindow != nil
            voiceprintGateWindow?.isHidden = true
            voiceprintGateWindow = nil
            voiceprintGateHost = nil
            if hadWindow { restoreMainAppKeyWindow() }
            return
        }

        let root = AnyView(
            VoiceprintGateOverlayView(speakerVerify: speakerVerify, appLock: appLock)
        )

        if let host = voiceprintGateHost, let win = voiceprintGateWindow {
            host.rootView = root
            win.overrideUserInterfaceStyle = currentStyle
            if win.isHidden {
                win.isHidden = false
                win.makeKeyAndVisible()
            }
            return
        }

        guard let scene = activeWindowScene else { return }
        let win = UIWindow(windowScene: scene)
        win.windowLevel = .alert + 8
        win.overrideUserInterfaceStyle = currentStyle
        win.backgroundColor = .clear
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        win.rootViewController = host
        win.makeKeyAndVisible()
        self.voiceprintGateWindow = win
        self.voiceprintGateHost = host
    }

    /// 同步应用锁或 .inactive 隐私遮罩窗口
    func updateLockOverlay(appLock: AppLockManager, showLocked: Bool, privacyShieldOnly: Bool) {
        let shouldShow = showLocked || privacyShieldOnly
        guard shouldShow else {
            let hadWindow = lockWindow != nil
            lockWindow?.isHidden = true
            lockWindow = nil
            lockHost = nil
            if hadWindow { restoreMainAppKeyWindow() }
            return
        }

        let root = AnyView(
            AppLockOverlay(privacyShieldOnly: !showLocked)
                .environmentObject(appLock)
        )

        if let host = lockHost, let win = lockWindow {
            host.rootView = root
            win.overrideUserInterfaceStyle = currentStyle
            if win.isHidden {
                win.isHidden = false
                win.makeKeyAndVisible()
            }
            return
        }

        guard let scene = activeWindowScene else { return }
        let win = UIWindow(windowScene: scene)
        win.windowLevel = .alert + 10
        win.overrideUserInterfaceStyle = currentStyle
        win.backgroundColor = .systemBackground
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .systemBackground
        win.rootViewController = host
        win.makeKeyAndVisible()
        self.lockWindow = win
        self.lockHost = host
    }

    /// 同步顶层透传 Toast 窗口（绝不调用 makeKey，避免抢占 Sheet 内的输入框焦点）
    func updateToast(_ text: String?) {
        hideToastTask?.cancel()
        hideToastTask = nil

        guard let text, !text.isEmpty else {
            if let host = toastHost {
                host.rootView = GlobalToastWindowView(text: nil)
                hideToastTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 240_000_000)
                    guard !Task.isCancelled else { return }
                    self?.toastWindow?.isHidden = true
                }
            }
            return
        }

        if let host = toastHost, let win = toastWindow {
            host.rootView = GlobalToastWindowView(text: text)
            win.overrideUserInterfaceStyle = currentStyle
            win.isHidden = false
            return
        }

        guard let scene = activeWindowScene else { return }
        let win = PassThroughOverlayWindow(windowScene: scene)
        win.windowLevel = .alert + 20
        win.overrideUserInterfaceStyle = currentStyle
        win.backgroundColor = .clear
        win.isUserInteractionEnabled = false

        let host = UIHostingController(rootView: GlobalToastWindowView(text: text))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        win.rootViewController = host
        win.isHidden = false

        self.toastWindow = win
        self.toastHost = host
    }
}
