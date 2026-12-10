import Foundation
import LocalAuthentication

/// 可选生物识别应用锁（参考 OpenMinis AppLockOverlay；默认关闭，开启后切后台自动上锁）
@MainActor
final class AppLockManager: ObservableObject {
    static let shared = AppLockManager()

    private let enabledKey = "agy_app_lock_enabled"

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: enabledKey) }
    }
    @Published var isLocked: Bool = false
    @Published var isPrivacyShieldActive: Bool = false
    @Published var isAuthenticating: Bool = false
    @Published var errorText: String?

    private init() {
        let on = UserDefaults.standard.bool(forKey: enabledKey)
        isEnabled = on
        isLocked = on
    }

    var biometryTitle: String {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return "设备密码"
        }
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return "生物识别"
        }
    }

    var biometryIcon: String {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return "lock.fill"
        }
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        default: return "lock.fill"
        }
    }

    func activatePrivacyShieldIfNeeded() {
        if isEnabled && !isAuthenticating && !isLocked {
            isPrivacyShieldActive = true
        }
    }

    func clearPrivacyShield() {
        if isPrivacyShieldActive {
            isPrivacyShieldActive = false
        }
    }

    func lockIfNeeded() {
        if isEnabled {
            isLocked = true
            isPrivacyShieldActive = false
            errorText = nil
        }
    }

    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        errorText = nil
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "输入密码"
        var err: NSError?
        let policy: LAPolicy = ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err)
            ? .deviceOwnerAuthentication
            : .deviceOwnerAuthenticationWithBiometrics
        do {
            let ok = try await ctx.evaluatePolicy(policy, localizedReason: "解锁 Antigravity")
            if ok {
                isLocked = false
                isPrivacyShieldActive = false
                errorText = nil
            }
        } catch {
            errorText = "验证未通过，请重试"
        }
    }

    func setEnabled(_ on: Bool) async -> Bool {
        if !on {
            isEnabled = false
            isLocked = false
            isPrivacyShieldActive = false
            return true
        }
        guard !isAuthenticating else { return false }
        isAuthenticating = true
        defer { isAuthenticating = false }
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            errorText = "当前设备未设置密码或生物识别"
            return false
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "开启 Antigravity 应用锁")
            if ok {
                isEnabled = true
                isLocked = false
                isPrivacyShieldActive = false
                return true
            }
        } catch {
            errorText = "验证取消"
        }
        return false
    }

    /// 供声纹门禁验证失败或通话中场景调用的系统级备用验证（Face ID / Touch ID / 设备锁屏密码）
    func authenticateFallback(reason: String) async -> (ok: Bool, error: String?) {
        let ctx = LAContext()
        ctx.localizedFallbackTitle = "输入设备密码"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            return (false, "当前设备未设置生物识别或锁屏密码，请重试声纹验证")
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? (true, nil) : (false, "备用验证未通过")
        } catch let laErr as LAError where laErr.code == .userCancel || laErr.code == .systemCancel || laErr.code == .appCancel {
            return (false, "已取消备用验证")
        } catch {
            return (false, "备用验证未通过，请重试")
        }
    }
}
