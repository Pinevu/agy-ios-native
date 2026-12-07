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
            Color(.systemGroupedBackground).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 56)

                    // Logo 与柔和光晕
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [appearance.accent.opacity(0.18), appearance.accent.opacity(0.0)],
                                    center: .center,
                                    startRadius: 12,
                                    endRadius: 62
                                )
                            )
                            .frame(width: 120, height: 120)

                        Image("AppLogo")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.6)
                            )
                            .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
                    }
                    .padding(.bottom, 10)

                    Text("Antigravity")
                        .font(.system(size: 24, weight: .bold))
                        .padding(.bottom, 4)

                    Text("连接你的专属 AI Agent 工作台")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 26)

                    // 登录卡片
                    VStack(spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "lock")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.tertiary)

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
                            .focused($focused)
                            .submitLabel(.go)
                            .onSubmit { submit() }

                            Button {
                                showPassword.toggle()
                            } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 48)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .stroke(focused ? appearance.accent.opacity(0.75) : Color(.separator).opacity(0.35), lineWidth: focused ? 1.2 : 0.6)
                        )

                        if let err = state.loginError {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 12))
                                Text(err)
                                    .font(.footnote)
                            }
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Button(action: submit) {
                            ZStack {
                                if state.isLoggingIn {
                                    ProgressView().tint(appearance.onAccent)
                                } else {
                                    Text("登 录")
                                        .font(.system(size: 16, weight: .semibold))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(
                                (state.isLoggingIn || password.isEmpty)
                                    ? appearance.accent.opacity(0.45)
                                    : appearance.accent
                            )
                            .foregroundStyle(appearance.onAccent)
                            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                        }
                        .buttonStyle(PressableButtonStyle())
                        .disabled(state.isLoggingIn || password.isEmpty)
                    }
                    .padding(18)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Color(.separator).opacity(0.20), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.04), radius: 14, y: 4)

                    // 当前实例 + 切换微胶囊
                    Button {
                        focused = false
                        showInstances = true
                    } label: {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(Color.green.opacity(0.8))
                                .frame(width: 6.5, height: 6.5)
                            Text(state.currentInstance.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text("切换服务器")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(appearance.accent)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                        .overlay(Capsule().stroke(Color(.separator).opacity(0.22), lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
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
