import SwiftUI

/// 敏感功能与唤醒声纹门禁认证层（挂在独立顶层 UIWindow，跨越任意 Sheet / 全屏通话界面生效；
/// 支持端侧 ERes2NetV2 声纹验证，验证失败或通话中可一键切换 Face ID / Touch ID / 设备密码备用验证）
struct VoiceprintGateOverlayView: View {
    @ObservedObject var speakerVerify: SpeakerVerificationManager
    @ObservedObject var appLock: AppLockManager
    @ObservedObject private var liveVoice = RealtimeVoiceManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared

    @State private var isFallbackAuthenticating = false

    private var request: SensitiveAccessGateRequest? {
        speakerVerify.sensitiveGateRequest
    }

    private var isWakeMode: Bool {
        request?.target.isBlockingWake == true
    }

    private var shouldHighlightFallback: Bool {
        liveVoice.isCallOngoing || speakerVerify.gateFailureCount > 0 || (speakerVerify.gateVerifyResult?.passed == false)
    }

    var body: some View {
        ZStack {
            if isWakeMode {
                Color(.systemBackground).ignoresSafeArea()
            } else {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .onTapGesture {
                        if !speakerVerify.isRecordingGateVerify && !speakerVerify.isProcessingEmbedding && !isFallbackAuthenticating {
                            speakerVerify.cancelSensitiveGate()
                        }
                    }
            }

            if let req = request {
                gateCard(for: req)
                    .padding(.horizontal, 24)
                    .transition(.scale(scale: 0.95).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: speakerVerify.sensitiveGateRequest?.id)
    }

    private func gateCard(for req: SensitiveAccessGateRequest) -> some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(statusTint.opacity(0.14))
                    .frame(width: 68, height: 68)
                Image(systemName: statusIcon)
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(statusTint)
            }
            .padding(.top, 4)

            VStack(spacing: 6) {
                Text(req.target.isBlockingWake ? "机主声纹唤醒门禁" : "机主声纹验证")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.primary)

                Text(
                    req.target.isBlockingWake
                        ? "重新进入 Antigravity 需要验证机主身份"
                        : "访问「\(req.target.displayName)」前需验证机主声纹"
                )
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }

            if liveVoice.isCallOngoing {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(appearance.accent)
                        .padding(.top, 1)
                    Text("实时语音通话进行中，为避免中断通话，请直接使用下方「\(appLock.biometryTitle) 备用验证」放行。")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    Text("请点击下方按钮并自然说出：")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("「\(req.target.promptPhrase)」")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if speakerVerify.isRecordingGateVerify {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                            Text(String(format: "正在采集声纹… %.1fs / 3.5s", speakerVerify.recordingElapsedSeconds))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.red)
                            Spacer()
                            Capsule()
                                .fill(Color.red.opacity(0.2))
                                .frame(width: 68, height: 7)
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.red)
                                        .frame(width: max(6, 68 * speakerVerify.recordingLevel), height: 7)
                                }
                                .animation(.easeOut(duration: 0.08), value: speakerVerify.recordingLevel)
                        }
                        .padding(.top, 4)
                    } else if speakerVerify.isProcessingEmbedding {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.8)
                            Text("正在比对端侧 192 维机主声纹…")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            if let res = speakerVerify.gateVerifyResult {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: res.passed ? "checkmark.circle.fill" : "xmark.shield.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(res.passed ? Color.green : Color.red)
                        .padding(.top, 1)
                    Text(res.message)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(res.passed ? Color.green : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
            }

            VStack(spacing: 10) {
                if !liveVoice.isCallOngoing {
                    Button {
                        if speakerVerify.isRecordingGateVerify {
                            speakerVerify.stopGateVerifyAndEvaluate()
                        } else {
                            Task { await speakerVerify.startGateVerifyRecording() }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: speakerVerify.isRecordingGateVerify ? "stop.circle.fill" : "waveform.circle.fill")
                                .font(.system(size: 17, weight: .semibold))
                            Text(
                                speakerVerify.isRecordingGateVerify
                                    ? "说完了，立即验证"
                                    : (speakerVerify.gateFailureCount > 0 ? "重新进行声纹验证" : "开始声纹验证")
                            )
                            .font(.system(size: 15.5, weight: .semibold))
                        }
                        .foregroundStyle(speakerVerify.isRecordingGateVerify ? .white : appearance.onAccent)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            speakerVerify.isRecordingGateVerify ? Color.red : appearance.accent,
                            in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                        )
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(speakerVerify.isProcessingEmbedding || isFallbackAuthenticating)
                }

                Button {
                    Task {
                        isFallbackAuthenticating = true
                        _ = await speakerVerify.verifySensitiveGateWithFallback()
                        isFallbackAuthenticating = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if isFallbackAuthenticating {
                            ProgressView().scaleEffect(0.85)
                        } else {
                            Image(systemName: appLock.biometryIcon)
                                .font(.system(size: 16, weight: .semibold))
                        }
                        Text("使用 \(appLock.biometryTitle) 备用验证")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(shouldHighlightFallback ? appearance.onAccent : .primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        shouldHighlightFallback ? appearance.accent : Color(.tertiarySystemFill),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(speakerVerify.isProcessingEmbedding || isFallbackAuthenticating)

                if !req.target.isBlockingWake {
                    Button {
                        speakerVerify.cancelSensitiveGate()
                    } label: {
                        Text("取消访问")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isFallbackAuthenticating)
                }
            }
        }
        .padding(22)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(.systemBackground))
                .shadow(color: .black.opacity(isWakeMode ? 0.06 : 0.20), radius: 24, y: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color(.separator).opacity(0.28), lineWidth: 0.6)
        )
    }

    private var statusIcon: String {
        if speakerVerify.gateVerifyResult?.passed == true {
            return "checkmark.shield.fill"
        }
        if speakerVerify.gateVerifyResult?.passed == false {
            return "exclamationmark.shield.fill"
        }
        if speakerVerify.isRecordingGateVerify {
            return "waveform"
        }
        return "person.wave.2.fill"
    }

    private var statusTint: Color {
        if speakerVerify.gateVerifyResult?.passed == true {
            return .green
        }
        if speakerVerify.gateVerifyResult?.passed == false {
            return .orange
        }
        if speakerVerify.isRecordingGateVerify {
            return .red
        }
        return appearance.accent
    }
}
