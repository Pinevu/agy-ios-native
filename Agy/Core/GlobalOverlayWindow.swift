import SwiftUI
import UIKit

/// 透传事件窗口：永远返回 nil，保证 Toast 悬浮在所有 .sheet / .fullScreenCover 之上且绝不阻挡点击或抢占键盘焦点
private final class PassThroughOverlayWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }
}

private struct GlobalToastWindowView: View {
    let text: String?

    var body: some View {
        ZStack {
            Color.clear
            if let text, !text.isEmpty {
                VStack {
                    Spacer()
                    Text(text)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color(.separator).opacity(0.30), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 96)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.2), value: text)
    }
}

/// 顶层全局覆盖窗口管理器：
/// 1. 应用锁与后台隐私遮罩独立挂在 alert+10 级 UIWindow，彻底覆盖任何打开的 .sheet / .fullScreenCover（防止绕过锁屏或切后台泄密）
/// 2. Toast 独立挂在 alert+20 级透传 UIWindow，保证在文件编辑器 / 终端 / 分享海报 / 账号页等任意 Sheet 内部触发提示始终可见
@MainActor
final class GlobalOverlayWindowManager {
    static let shared = GlobalOverlayWindowManager()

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
        lockWindow?.overrideUserInterfaceStyle = style
        toastWindow?.overrideUserInterfaceStyle = style
    }

    /// 同步应用锁或 .inactive 隐私遮罩窗口
    func updateLockOverlay(appLock: AppLockManager, showLocked: Bool, privacyShieldOnly: Bool) {
        let shouldShow = showLocked || privacyShieldOnly
        guard shouldShow else {
            lockWindow?.isHidden = true
            lockWindow = nil
            lockHost = nil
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
