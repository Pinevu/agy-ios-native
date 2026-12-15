import SwiftUI

struct LoginView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var password = ""
    @State private var showPassword = false
    @FocusState private var focused: Bool
    @State private var showInstances = false

    var body: some View {
        ZStack {
            AgyTheme.canvas.ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 64)

                    // 极简 Stitch 徽标框（零模糊光晕与重阴影）
                    Image("AppLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 66, height: 66)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(AgyTheme.hairlineStrong, lineWidth: 0.9)
                        )
                        .padding(.bottom, 16)

                    Text("Antigravity")
                        .font(.system(size: 25, weight: .bold))
                        .tracking(-0.4)
                        .foregroundStyle(AgyTheme.textPrimary)
                        .padding(.bottom, 5)

                    Text("连接你的专属 AI Agent 工作台")
                        .font(.system(size: 13.5))
                        .foregroundStyle(AgyTheme.textSecondary)
                        .padding(.bottom, 28)

                    // 登录卡片
                    VStack(spacing: 14) {
                        HStack(spacing: 9) {
                            Image(systemName: "lock")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(AgyTheme.textTertiary)

                            Group {
                                if showPassword {
                                    TextField("请输入访问密码", text: $password)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                } else {
                                    SecureField("请输入访问密码", text: $password)
                                }
                            }
                            .font(.system(size: 15.5))
                            .foregroundStyle(AgyTheme.textPrimary)
                            .focused($focused)
                            .submitLabel(.go)
                            .onSubmit { submit() }

                            Button {
                                showPassword.toggle()
                            } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                                    .font(.system(size: 14))
                                    .foregroundStyle(AgyTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 48)
                        .background(AgyTheme.surfaceCodeBody, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(focused ? appearance.accent.opacity(0.75) : AgyTheme.hairline, lineWidth: focused ? 1.15 : 0.75)
                        )

                        if let err = state.loginError {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 12))
                                Text(err)
                                    .font(.footnote)
                            }
                            .foregroundStyle(AgyTheme.crimson)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Button(action: submit) {
                            ZStack {
                                if state.isLoggingIn {
                                    ProgressView().tint(appearance.onAccent)
                                } else {
                                    Text("登 录")
                                        .font(.system(size: 15.5, weight: .semibold))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(
                                (state.isLoggingIn || password.isEmpty)
                                    ? appearance.accent.opacity(0.42)
                                    : appearance.accent,
                                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                            )
                            .foregroundStyle(appearance.onAccent)
                        }
                        .buttonStyle(PressableButtonStyle())
                        .disabled(state.isLoggingIn || password.isEmpty)
                    }
                    .padding(18)
                    .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(AgyTheme.hairline, lineWidth: 0.75)
                    )

                    // 当前实例 + 切换微胶囊
                    Button {
                        focused = false
                        showInstances = true
                    } label: {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(AgyTheme.mint)
                                .frame(width: 6.5, height: 6.5)
                            Text(state.currentInstance.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .lineLimit(1)
                            Text("·")
                                .foregroundStyle(AgyTheme.textTertiary)
                            Text("切换服务器")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(appearance.accent)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8.5)
                        .background(AgyTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.75))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .padding(.top, 20)

                    Spacer(minLength: 40)
                }
                .padding(.horizontal, 22)
                .frame(maxWidth: 400)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear { focused = true }
        .sheet(isPresented: $showInstances) {
            InstancesSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    private func submit() {
        guard !password.isEmpty, !state.isLoggingIn else { return }
        focused = false
        Task { await state.login(password) }
    }
}
