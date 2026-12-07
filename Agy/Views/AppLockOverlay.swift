import SwiftUI

/// 可选生物识别解锁蒙层（支持独立高优先级 UIWindow 覆盖所有 .sheet 与多任务切屏隐私遮罩）
struct AppLockOverlay: View {
    @EnvironmentObject var appLock: AppLockManager
    @ObservedObject private var appearance = AppearanceSettings.shared

    /// 仅作为 .inactive 应用切换器隐私遮罩，不自动弹出生物识别验证框
    var privacyShieldOnly: Bool = false

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 20) {
                Image("AppLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.10), radius: 12, y: 3)

                Text(privacyShieldOnly ? "Antigravity 隐私保护中" : "Antigravity 已锁定")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.primary)

                if !privacyShieldOnly {
                    if let err = appLock.errorText {
                        Text(err)
                            .font(.system(size: 13))
                            .foregroundStyle(.red)
                    }

                    Button {
                        Task { await appLock.unlock() }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: appLock.biometryIcon)
                                .font(.system(size: 17, weight: .semibold))
                            Text("使用 \(appLock.biometryTitle) 解锁")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        .foregroundStyle(appearance.onAccent)
                        .padding(.horizontal, 26)
                        .frame(height: 48)
                        .background(appearance.accent, in: Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(appLock.isAuthenticating)
                    .padding(.top, 8)
                }
            }
            .padding(32)
        }
        .task(id: privacyShieldOnly) {
            guard !privacyShieldOnly, appLock.isLocked, !appLock.isAuthenticating else { return }
            await appLock.unlock()
        }
    }
}
