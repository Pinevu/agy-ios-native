import SwiftUI
import UIKit

/// 全局悬浮实时语音通话胶囊：
/// - 承载于独立透传 UIWindow（仅胶囊区域响应点击与拖拽，其余区域 100% 透传给底层聊天/侧栏/弹层）
/// - 实时显示通话状态（通话中 / 回复中 / 执行中 / 已静音）、通话时长计时与音量律动
/// - 点击主体立即展开恢复全屏实时语音界面，支持任意拖拽并自动吸附屏幕左右边缘
struct FloatingVoiceCallView: View {
    @ObservedObject private var live = RealtimeVoiceManager.shared

    let onExpand: () -> Void
    let onFrameChanged: (CGRect) -> Void

    @State private var center: CGPoint = .zero
    @State private var dragOrigin: CGPoint? = nil
    @State private var didInitialize = false
    @State private var pillSize: CGSize = CGSize(width: 158, height: 46)

    private var accentColors: [Color] {
        if live.pendingAgentDispatch != nil {
            return [Color(red: 1.0, green: 0.74, blue: 0.24), Color(red: 0.96, green: 0.48, blue: 0.16)]
        }
        if live.isMuted {
            return [Color(red: 0.88, green: 0.24, blue: 0.28), Color(red: 0.62, green: 0.14, blue: 0.22)]
        }
        switch live.phase {
        case .listening:
            return [Color(red: 0.10, green: 0.72, blue: 0.45), Color(red: 0.06, green: 0.54, blue: 0.78)]
        case .userSpeaking:
            return [Color(red: 0.34, green: 0.42, blue: 1.0), Color(red: 0.14, green: 0.72, blue: 0.98)]
        case .thinking:
            return [Color(red: 0.44, green: 0.30, blue: 0.92), Color(red: 0.66, green: 0.38, blue: 0.98)]
        case .runningAgent:
            return [Color(red: 0.96, green: 0.54, blue: 0.14), Color(red: 0.92, green: 0.32, blue: 0.34)]
        case .speaking:
            return [Color(red: 0.06, green: 0.76, blue: 0.88), Color(red: 0.28, green: 0.46, blue: 0.98)]
        case .connecting, .reconnecting:
            return [Color(red: 0.22, green: 0.40, blue: 0.82), Color(red: 0.14, green: 0.24, blue: 0.52)]
        case .idle, .error:
            return [Color.gray, Color.secondary]
        }
    }

    private var statusDotColor: Color {
        if live.pendingAgentDispatch != nil { return Color(red: 1.0, green: 0.78, blue: 0.26) }
        if live.isMuted { return .red }
        switch live.phase {
        case .listening: return .green
        case .userSpeaking, .speaking: return .cyan
        case .runningAgent: return .orange
        case .thinking, .connecting, .reconnecting: return Color(red: 0.64, green: 0.70, blue: 1.0)
        case .idle, .error: return .gray
        }
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = max(geo.safeAreaInsets.top, 44)
            let safeBottom = max(geo.safeAreaInsets.bottom, 20)
            let screenW = max(320, geo.size.width)
            let screenH = max(560, geo.size.height)

            ZStack {
                Color.clear

                if live.shouldShowFloatingButton {
                    floatingPill
                        .background(
                            GeometryReader { proxy in
                                Color.clear
                                    .onAppear {
                                        let sz = proxy.size
                                        if sz.width > 40 && sz.height > 20 {
                                            pillSize = sz
                                        }
                                        reportHitRect(center: resolvedCenter(screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom))
                                    }
                                    .onChange(of: proxy.size) { newSize in
                                        if newSize.width > 40 && newSize.height > 20 {
                                            pillSize = newSize
                                            reportHitRect(center: resolvedCenter(screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom))
                                        }
                                    }
                            }
                        )
                        .position(resolvedCenter(screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom))
                        .gesture(
                            DragGesture(minimumDistance: 6, coordinateSpace: .global)
                                .onChanged { value in
                                    let start = dragOrigin ?? resolvedCenter(screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
                                    if dragOrigin == nil {
                                        dragOrigin = start
                                    }
                                    let proposed = CGPoint(
                                        x: start.x + value.translation.width,
                                        y: start.y + value.translation.height
                                    )
                                    let clamped = clampCenter(proposed, screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
                                    center = clamped
                                    didInitialize = true
                                    reportHitRect(center: clamped)
                                }
                                .onEnded { value in
                                    let start = dragOrigin ?? resolvedCenter(screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
                                    dragOrigin = nil
                                    let predicted = CGPoint(
                                        x: start.x + value.predictedEndTranslation.width * 0.35,
                                        y: start.y + value.translation.height
                                    )
                                    let snapped = snapToHorizontalEdge(predicted, screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
                                    withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                        center = snapped
                                        didInitialize = true
                                    }
                                    reportHitRect(center: snapped)
                                }
                        )
                        .transition(.scale(scale: 0.82).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                let initial = defaultCenter(screenW: screenW, safeTop: safeTop)
                if !didInitialize {
                    center = initial
                    didInitialize = true
                }
                if live.shouldShowFloatingButton {
                    reportHitRect(center: center)
                } else {
                    onFrameChanged(.zero)
                }
            }
            .onChange(of: live.shouldShowFloatingButton) { visible in
                if visible {
                    let pt = resolvedCenter(screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
                    reportHitRect(center: pt)
                } else {
                    onFrameChanged(.zero)
                }
            }
            .onChange(of: geo.size) { newSize in
                guard didInitialize else { return }
                let clamped = snapToHorizontalEdge(
                    center,
                    screenW: max(320, newSize.width),
                    screenH: max(560, newSize.height),
                    safeTop: max(geo.safeAreaInsets.top, 44),
                    safeBottom: max(geo.safeAreaInsets.bottom, 20)
                )
                center = clamped
                if live.shouldShowFloatingButton {
                    reportHitRect(center: clamped)
                }
            }
        }
        .ignoresSafeArea()
        .animation(.spring(response: 0.32, dampingFraction: 0.84), value: live.shouldShowFloatingButton)
    }

    private var floatingPill: some View {
        let energy = Double(min(1.0, max(0.0, live.audioLevel)))

        return HStack(spacing: 8) {
            // 主体点击区：展开恢复全屏实时语音界面
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onExpand()
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(accentColors[0].opacity(0.32))
                            .frame(width: 28, height: 28)
                            .scaleEffect(1.0 + CGFloat(energy * 0.28))
                            .animation(.easeOut(duration: 0.12), value: live.audioLevel)

                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: accentColors,
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 26, height: 26)
                            .overlay(Circle().stroke(.white.opacity(0.28), lineWidth: 0.7))

                        orbGlyph
                            .foregroundStyle(.white)
                    }
                    .frame(width: 28, height: 28)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(statusDotColor)
                                .frame(width: 5.5, height: 5.5)
                            Text(live.floatingStatusLabel)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }

                        if let started = live.callStartedAt {
                            Text(started, style: .timer)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(1)
                        } else {
                            Text("点击展开")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.66))
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开实时语音通话，当前\(live.floatingStatusLabel)")

            // 独立静音快捷切换键（兄弟按钮，不嵌套）
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                live.toggleMute()
            } label: {
                Image(systemName: live.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(live.isMuted ? Color.red.opacity(0.85) : .white.opacity(0.14), in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.18), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(live.isMuted ? "取消静音" : "静音麦克风")
        }
        .padding(.leading, 8)
        .padding(.trailing, 7)
        .padding(.vertical, 7)
        .background(
            ZStack {
                Capsule()
                    .fill(Color(red: 0.06, green: 0.08, blue: 0.14).opacity(0.92))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [accentColors[0].opacity(0.24), accentColors[1].opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
        )
        .overlay(
            Capsule()
                .stroke(
                    LinearGradient(
                        colors: [accentColors[0].opacity(0.68), .white.opacity(0.18)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.9
                )
        )
        .shadow(color: .black.opacity(0.36), radius: 14, y: 5)
        .shadow(color: accentColors[0].opacity(0.24), radius: 10, y: 2)
    }

    @ViewBuilder
    private var orbGlyph: some View {
        if live.pendingAgentDispatch != nil {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
        } else if live.isMuted {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 11.5, weight: .semibold))
        } else if case .connecting = live.phase {
            ProgressView()
                .tint(.white)
                .scaleEffect(0.62)
        } else if case .reconnecting = live.phase {
            ProgressView()
                .tint(.white)
                .scaleEffect(0.62)
        } else if case .runningAgent = live.phase {
            Image(systemName: "sparkles")
                .font(.system(size: 11.5, weight: .semibold))
        } else {
            Image(systemName: "waveform")
                .font(.system(size: 11.5, weight: .bold))
        }
    }

    private func defaultCenter(screenW: CGFloat, safeTop: CGFloat) -> CGPoint {
        let halfW = max(72, pillSize.width / 2)
        return CGPoint(
            x: screenW - halfW - 12,
            y: safeTop + 68
        )
    }

    private func resolvedCenter(screenW: CGFloat, screenH: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> CGPoint {
        let raw = didInitialize ? center : defaultCenter(screenW: screenW, safeTop: safeTop)
        return clampCenter(raw, screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
    }

    private func clampCenter(_ pt: CGPoint, screenW: CGFloat, screenH: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> CGPoint {
        let halfW = max(72, pillSize.width / 2)
        let halfH = max(22, pillSize.height / 2)
        let minX = halfW + 10
        let maxX = max(minX, screenW - halfW - 10)
        let minY = safeTop + halfH + 6
        let maxY = max(minY, screenH - safeBottom - halfH - 76)
        return CGPoint(
            x: min(maxX, max(minX, pt.x)),
            y: min(maxY, max(minY, pt.y))
        )
    }

    private func snapToHorizontalEdge(_ pt: CGPoint, screenW: CGFloat, screenH: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> CGPoint {
        let clamped = clampCenter(pt, screenW: screenW, screenH: screenH, safeTop: safeTop, safeBottom: safeBottom)
        let halfW = max(72, pillSize.width / 2)
        let snapRight = clamped.x >= screenW / 2
        return CGPoint(
            x: snapRight ? (screenW - halfW - 12) : (halfW + 12),
            y: clamped.y
        )
    }

    private func reportHitRect(center pt: CGPoint) {
        let w = max(140, pillSize.width)
        let h = max(44, pillSize.height)
        onFrameChanged(CGRect(x: pt.x - w / 2, y: pt.y - h / 2, width: w, height: h))
    }
}
