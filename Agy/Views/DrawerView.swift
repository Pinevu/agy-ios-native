import SwiftUI
import UIKit
import Combine

enum FullScreenSubpage: Equatable {
    case settings
    case jobs
    case skills
    case mcp
    case env
    case memory
    case voice
    case usage
    case music
}

/// 稳定的关闭句柄：让子页面只构建一次，彻底杜绝侧滑过程中每帧重建 SettingsSheet / MusicPlayerView 等重视图
@MainActor
private final class SideSlideDismissBox: ObservableObject {
    var closeHandler: (() -> Void)?
}

/// 原生全屏右侧滑入 + 左边缘 1:1 跟手右滑返回容器：
/// 1. 外层仅构建一次子视图并作为稳定值传入内层 MotionShell，滑动 120 帧期间子页面 body 零重算；
/// 2. 左边缘独立 28pt 捕获条（避开顶栏返回键）专享 DragGesture，不与页面内 ScrollView / List / 点击争抢手势；
/// 3. 零动态阴影、零逐帧渐变重建，纯 GPU offset 合成锁定满帧。
struct SideSlideFullScreenContainer<Content: View>: View {
    var swipeBackEnabled: Bool = true
    let onDismissed: () -> Void
    @ViewBuilder let content: (@escaping () -> Void) -> Content

    @StateObject private var dismissBox = SideSlideDismissBox()

    var body: some View {
        let built = content {
            dismissBox.closeHandler?()
        }
        SideSlideMotionShell(
            swipeBackEnabled: swipeBackEnabled,
            dismissBox: dismissBox,
            onDismissed: onDismissed,
            inner: built
        )
    }
}

@MainActor
private struct SideSlideMotionShell<Inner: View>: View {
    let swipeBackEnabled: Bool
    let dismissBox: SideSlideDismissBox
    let onDismissed: () -> Void
    let inner: Inner

    @State private var offsetX: CGFloat = 0
    @State private var didSlideIn: Bool = false
    @State private var isClosing: Bool = false
    @State private var isEdgeDragging: Bool = false
    @State private var openTask: Task<Void, Never>? = nil
    @State private var closeTask: Task<Void, Never>? = nil

    private func smoothCurve(duration: Double) -> Animation {
        .timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
    }

    private func triggerClose(width: CGFloat, duration customDuration: Double? = nil) {
        guard !isClosing else { return }
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        isClosing = true
        isEdgeDragging = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        let remainingFrac = max(0.0, min(1.0, Double((width - offsetX) / max(1, width))))
        let dur = customDuration ?? max(0.16, min(0.28, 0.28 * remainingFrac))
        withAnimation(smoothCurve(duration: dur)) {
            offsetX = width
        }
        // 等减速曲线 100% 滑出右边界后再无动画卸载，彻底杜绝滑到 85% 突然消失的截断感
        let waitNs = UInt64((dur + 0.035) * 1_000_000_000)
        closeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled else { return }
            closeTask = nil
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                onDismissed()
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let containerWidth = max(320, geo.size.width)
            let effectiveOffsetX = didSlideIn ? offsetX : containerWidth
            let progress = max(0.0, min(1.0, 1.0 - Double(effectiveOffsetX / containerWidth)))

            ZStack(alignment: .leading) {
                Color.black.opacity(0.24 * progress)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                ZStack(alignment: .leading) {
                    inner
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(AgyTheme.canvasGrouped.ignoresSafeArea())
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(AgyTheme.hairlineStrong)
                                .frame(width: 0.6)
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                        }

                    // 独立左边缘返回手势条：避开顶部导航栏返回按钮，且仅在允许侧滑返回时启用
                    if swipeBackEnabled && !isClosing {
                        Color.clear
                            .frame(width: 28)
                            .frame(maxHeight: .infinity)
                            .padding(.top, 56)
                            .contentShape(Rectangle())
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                                    .onChanged { v in
                                        guard !isClosing else { return }
                                        if !isEdgeDragging {
                                            guard v.translation.width > 4,
                                                  abs(v.translation.width) >= abs(v.translation.height) * 0.9 else { return }
                                            openTask?.cancel()
                                            openTask = nil
                                            isEdgeDragging = true
                                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                        }
                                        offsetX = max(0, v.translation.width)
                                    }
                                    .onEnded { v in
                                        guard !isClosing, isEdgeDragging || offsetX > 0 else { return }
                                        isEdgeDragging = false
                                        let flickVelocity = max(0, v.predictedEndTranslation.width - v.translation.width)
                                        if v.translation.width > 78 || v.predictedEndTranslation.width > 165 {
                                            let rem = max(0.05, Double((containerWidth - offsetX) / containerWidth))
                                            let dur = max(0.14, min(0.28, rem * 0.30 - min(0.08, Double(flickVelocity) / 4500.0)))
                                            triggerClose(width: containerWidth, duration: dur)
                                        } else {
                                            let rem = max(0.05, Double(offsetX / containerWidth))
                                            withAnimation(smoothCurve(duration: max(0.16, min(0.26, rem * 0.28)))) {
                                                offsetX = 0
                                            }
                                        }
                                    }
                            )
                    }
                }
                .offset(x: effectiveOffsetX)
                .allowsHitTesting(!isClosing)
            }
            .onAppear {
                dismissBox.closeHandler = {
                    triggerClose(width: containerWidth)
                }
                offsetX = containerWidth
                didSlideIn = true
                // 等首帧布局在屏外落稳后再推入，避免重子页（设置/音乐/用量）入场前 2 帧掉帧
                openTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    guard !Task.isCancelled, !isClosing else { return }
                    withAnimation(smoothCurve(duration: 0.32)) {
                        offsetX = 0
                    }
                    openTask = nil
                }
            }
            .onDisappear {
                openTask?.cancel()
                openTask = nil
                closeTask?.cancel()
                closeTask = nil
            }
            .onChange(of: containerWidth) { newWidth in
                dismissBox.closeHandler = {
                    triggerClose(width: newWidth)
                }
            }
        }
    }
}

/// 统一全屏子页侧滑路由宿主，消除 ChatView 与 DrawerView 之间的重复分发代码
struct FullScreenSubpageHost: View {
    let page: FullScreenSubpage
    let swipeBackEnabled: Bool
    let onDismissed: () -> Void
    let onSettingsNestedChanged: (Bool) -> Void
    let onOpenSession: (String) -> Void
    let onLogout: () -> Void

    var body: some View {
        SideSlideFullScreenContainer(
            swipeBackEnabled: swipeBackEnabled,
            onDismissed: onDismissed
        ) { closeSlide in
            switch page {
            case .settings:
                SettingsSheet(
                    onClose: closeSlide,
                    onNestedChanged: onSettingsNestedChanged,
                    onOpenSession: onOpenSession,
                    onLogout: onLogout
                )
            case .jobs:
                JobsSheet(onClose: closeSlide, onOpenSession: onOpenSession)
            case .skills:
                SkillsSheet(onClose: closeSlide)
            case .mcp:
                MCPSheet(onClose: closeSlide)
            case .env:
                EnvVarsSheet(onClose: closeSlide)
            case .memory:
                AgentMemorySheet(onClose: closeSlide)
            case .voice:
                VoiceSettingsSheet(onClose: closeSlide)
            case .usage:
                QuotaSheet(onClose: closeSlide)
            case .music:
                MusicPlayerView(onClose: closeSlide)
            }
        }
        .id(page)
        .zIndex(10)
    }
}

// MARK: - 侧边栏单行 Equatable 记忆化视图（避免轮询与点选时整表重绘）

private struct DrawerSessionRowView: View, Equatable {
    let sessionId: String
    let title: String
    let dateText: String
    let groupColorHex: String?
    let groupName: String?
    let isCurrent: Bool
    let isPinned: Bool
    let isRunning: Bool
    let isUnread: Bool
    let batchMode: Bool
    let isSelected: Bool
    let accent: Color
    let showLiveVoiceButton: Bool
    let onTap: () -> Void
    let onStartLiveVoice: (() -> Void)?

    static func == (lhs: DrawerSessionRowView, rhs: DrawerSessionRowView) -> Bool {
        lhs.sessionId == rhs.sessionId
            && lhs.title == rhs.title
            && lhs.dateText == rhs.dateText
            && lhs.groupColorHex == rhs.groupColorHex
            && lhs.groupName == rhs.groupName
            && lhs.isCurrent == rhs.isCurrent
            && lhs.isPinned == rhs.isPinned
            && lhs.isRunning == rhs.isRunning
            && lhs.isUnread == rhs.isUnread
            && lhs.batchMode == rhs.batchMode
            && lhs.isSelected == rhs.isSelected
            && lhs.accent == rhs.accent
            && lhs.showLiveVoiceButton == rhs.showLiveVoiceButton
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onTap) {
                HStack(spacing: 9) {
                    if batchMode {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 18))
                            .foregroundStyle(isSelected ? accent : AgyTheme.textTertiary)
                    } else if isRunning {
                        ZStack {
                            Circle()
                                .fill(AgyTheme.emberCoral.opacity(0.18))
                                .frame(width: 11, height: 11)
                            Circle()
                                .fill(AgyTheme.emberCoral)
                                .frame(width: 6, height: 6)
                        }
                    } else if isUnread {
                        Circle()
                            .fill(accent)
                            .frame(width: 6.5, height: 6.5)
                    } else if let hex = groupColorHex {
                        Circle()
                            .fill(Color(agyHex: hex))
                            .frame(width: 6.5, height: 6.5)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 15, weight: isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? AgyTheme.textPrimary : AgyTheme.textPrimary.opacity(0.92))
                            .lineLimit(1)

                        if let gName = groupName, !gName.isEmpty {
                            HStack(spacing: 5) {
                                Text(gName)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(AgyTheme.textTertiary)
                                    .lineLimit(1)
                                Text("·")
                                    .foregroundStyle(AgyTheme.textTertiary)
                                Text(dateText)
                                    .font(.system(size: 11, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(AgyTheme.textTertiary)
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    if isPinned && !batchMode {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(AgyTheme.textTertiary)
                    }

                    if groupName == nil || groupName?.isEmpty == true {
                        Text(dateText)
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AgyTheme.textTertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showLiveVoiceButton, let onStartLiveVoice {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onStartLiveVoice()
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 30, height: 30)
                        .background(accent.opacity(0.14), in: Circle())
                        .overlay(Circle().stroke(accent.opacity(0.32), lineWidth: 0.7))
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("使用实时语音续聊此会话")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 11)
        .frame(minHeight: 46)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isCurrent ? AgyTheme.surfaceElevated : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isCurrent ? accent.opacity(0.24) : Color.clear, lineWidth: 0.8)
        )
        .padding(.horizontal, 10)
        .padding(.vertical, 1.5)
    }
}

/// 增强版 Stitch Obsidian Studio 侧边栏：单遍 O(N) 分组过滤、Equatable 会话行、流畅多选与全屏侧滑子页
struct DrawerView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var appLock: AppLockManager
    @ObservedObject private var appearance = AppearanceSettings.shared
    @Binding var isPresented: Bool
    @Binding var subpageOpen: Bool
    /// iPad 宽屏双栏常驻侧边栏模式：切换会话不收起侧栏，子页面委托给外层全窗展示
    var isSidebarEmbedded: Bool = false
    var onRequestClose: (() -> Void)? = nil
    var onOpenExternalSubpage: ((FullScreenSubpage) -> Void)? = nil
    var onStartLiveVoice: ((Session) -> Void)? = nil

    @State private var query = ""
    @State private var showSearch = false
    @State private var fullTextMode = false
    @State private var searchDebounce: Task<Void, Never>?

    @State private var selectedGroupId: String? = nil
    @State private var batchMode = false
    @State private var selectedIds: Set<String> = []
    @State private var showBatchGroupPicker = false

    @State private var activeSubpage: FullScreenSubpage? = nil
    @State private var settingsNested = false
    @State private var showAccounts = false
    @State private var showNewGroup = false
    @State private var newGroupName = ""
    @State private var renaming: Session?
    @State private var renameText = ""
    @State private var exportURL: URL?

    private func dismissDrawer() {
        if let onRequestClose {
            onRequestClose()
        } else {
            withAnimation(.easeOut(duration: 0.22)) {
                isPresented = false
            }
        }
    }

    // MARK: - 单遍 O(N) 过滤与分组快照

    private struct DrawerBuckets {
        let recentActive: [Session]
        let pinned: [Session]
        let others: [Session]
        let pinnedSet: Set<String>
        let groupMap: [String: SessionGroup]
        let todayStart: TimeInterval
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M/d HH:mm"
        return f
    }()

    private func formattedDate(for s: Session, todayStart: TimeInterval) -> String {
        let ts = s.updated ?? s.started
        let d = Date(timeIntervalSince1970: ts)
        return (ts >= todayStart ? Self.timeFmt : Self.dayTimeFmt).string(from: d)
    }

    private func buildBuckets() -> DrawerBuckets {
        let pinnedSet = Set(state.pinnedIds)
        var groupMap: [String: SessionGroup] = [:]
        groupMap.reserveCapacity(state.sessionMeta.groups.count)
        for g in state.sessionMeta.groups { groupMap[g.id] = g }

        let kw = query.trimmingCharacters(in: .whitespaces).lowercased()
        let cutoff = Date().timeIntervalSince1970 - 3600
        let todayStart = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        let allowRecent = kw.isEmpty && selectedGroupId == nil && !batchMode

        var recentCandidates: [Session] = []
        var pinnedList: [Session] = []
        var unpinnedFiltered: [Session] = []
        pinnedList.reserveCapacity(pinnedSet.count)
        unpinnedFiltered.reserveCapacity(state.sessions.count)

        for s in state.sessions {
            let isPin = pinnedSet.contains(s.id) || (s.pinned == true)
            let stamp = s.updated ?? s.started

            if allowRecent && !isPin && (state.isSessionRunning(s) || state.isUnread(s) || stamp > cutoff) {
                recentCandidates.append(s)
            }

            if let gid = selectedGroupId, state.groupId(for: s) != gid { continue }
            if !fullTextMode && !kw.isEmpty {
                if !state.title(of: s).lowercased().contains(kw) { continue }
            }

            if isPin {
                pinnedList.append(s)
            } else {
                unpinnedFiltered.append(s)
            }
        }

        pinnedList.sort { ($0.updated ?? $0.started) > ($1.updated ?? $1.started) }
        recentCandidates.sort { ($0.updated ?? $0.started) > ($1.updated ?? $1.started) }
        let recent = Array(recentCandidates.prefix(5))
        let recentIds = Set(recent.map(\.id))

        unpinnedFiltered.sort { ($0.updated ?? $0.started) > ($1.updated ?? $1.started) }
        let others = recentIds.isEmpty
            ? unpinnedFiltered
            : unpinnedFiltered.filter { !recentIds.contains($0.id) }

        return DrawerBuckets(
            recentActive: recent,
            pinned: pinnedList,
            others: others,
            pinnedSet: pinnedSet,
            groupMap: groupMap,
            todayStart: todayStart
        )
    }

    var body: some View {
        let buckets = buildBuckets()

        ZStack {
            VStack(spacing: 0) {
                header
                VStack(spacing: 0) {
                    if showSearch {
                        searchBar
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .clipped()
                if !state.sessionMeta.groups.isEmpty || showNewGroup {
                    groupChipsBar
                }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        if fullTextMode && !query.trimmingCharacters(in: .whitespaces).isEmpty {
                            fullTextResultList
                        } else {
                            if !batchMode {
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    state.newSession()
                                    if !isSidebarEmbedded {
                                        // 先在全屏抽屉遮挡下切好空会话，下一帧再丝滑收起抽屉，避免滑行途中重建
                                        DispatchQueue.main.async {
                                            dismissDrawer()
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 11) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(appearance.onAccent)
                                            .frame(width: 28, height: 28)
                                            .background(appearance.accent, in: Circle())
                                        Text("发起新对话")
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(AgyTheme.textPrimary)
                                        Spacer(minLength: 0)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(AgyTheme.textTertiary)
                                    }
                                    .padding(.horizontal, 12)
                                    .frame(height: 46)
                                    .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .stroke(AgyTheme.hairline, lineWidth: 0.75)
                                    )
                                }
                                .buttonStyle(PressableButtonStyle())
                                .padding(.horizontal, 12)
                                .padding(.top, 4)
                                .padding(.bottom, 8)
                            }

                            if !buckets.recentActive.isEmpty && !batchMode {
                                sectionHeader("最近活跃", icon: "bolt.fill", iconColor: AgyTheme.emberCoral, count: buckets.recentActive.count)
                                ForEach(buckets.recentActive) { s in
                                    sessionRow(s, buckets: buckets).id("recent-\(s.id)")
                                }
                            }

                            if !buckets.pinned.isEmpty {
                                Button {
                                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) { state.togglePinnedCollapsed() }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(AgyTheme.textTertiary)
                                        Text("已置顶")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .tracking(0.4)
                                            .foregroundStyle(AgyTheme.textSecondary)
                                        Text("\(buckets.pinned.count)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(AgyTheme.textSecondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(AgyTheme.surfacePill, in: Capsule())
                                        Spacer()
                                        Image(systemName: state.sessionMeta.collapsedPinned ? "chevron.right" : "chevron.down")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(AgyTheme.textTertiary)
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.top, 16)
                                    .padding(.bottom, 6)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if !state.sessionMeta.collapsedPinned {
                                    ForEach(buckets.pinned) { s in
                                        sessionRow(s, buckets: buckets).id("pin-\(s.id)")
                                    }
                                }
                            }

                            if !buckets.others.isEmpty || (buckets.recentActive.isEmpty && buckets.pinned.isEmpty) {
                                allSectionHeader(count: buckets.others.count)
                                if buckets.others.isEmpty {
                                    Text(query.isEmpty ? "还没有对话" : "没有匹配的对话")
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(AgyTheme.textTertiary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 20)
                                        .padding(.top, 14)
                                } else {
                                    ForEach(buckets.others) { s in
                                        sessionRow(s, buckets: buckets).id("all-\(s.id)")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    async let s: Void = state.refreshSessions()
                    async let m: Void = state.syncSessionMeta()
                    async let r: Void = state.syncRunning()
                    async let a: Void = state.refreshAccounts(withQuota: false, force: false)
                    _ = await (s, m, r, a)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                .task {
                    if state.accounts.isEmpty {
                        await state.refreshAccounts(withQuota: false, force: false)
                    }
                }

                if batchMode {
                    batchToolbar
                } else {
                    footer
                }
            }
            .frame(maxHeight: .infinity)
            .background(isSidebarEmbedded ? AgyTheme.sidebarCanvas : AgyTheme.canvas)
            .allowsHitTesting(activeSubpage == nil)
            .overlay(alignment: .trailing) {
                if isSidebarEmbedded {
                    Rectangle()
                        .fill(AgyTheme.hairline)
                        .frame(width: 0.6)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }

            if let page = activeSubpage {
                FullScreenSubpageHost(
                    page: page,
                    swipeBackEnabled: !(page == .settings && settingsNested),
                    onDismissed: closeSubpageImmediate,
                    onSettingsNestedChanged: { nested in
                        settingsNested = nested
                    },
                    onOpenSession: { sid in
                        closeSubpageImmediate()
                        Task { await state.openSessionById(sid) }
                        dismissDrawer()
                    },
                    onLogout: {
                        closeSubpageImmediate()
                        dismissDrawer()
                    }
                )
            }
        }
        .onChange(of: state.currentInstanceId) { _ in
            selectedGroupId = nil
            query = ""
            batchMode = false
            selectedIds.removeAll()
            activeSubpage = nil
            subpageOpen = false
        }
        .onDisappear {
            subpageOpen = false
        }
        .sheet(isPresented: $showAccounts) {
            AccountsSheet(dismissOnSwitch: true)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: Binding(
            get: { exportURL != nil },
            set: { if !$0 { exportURL = nil } }
        )) {
            if let url = exportURL {
                ActivityShareSheet(items: [url])
            }
        }
        .confirmationDialog("归入分组", isPresented: $showBatchGroupPicker, titleVisibility: .visible) {
            ForEach(state.sessionMeta.groups) { g in
                Button(g.name) {
                    let ids = Array(selectedIds)
                    Task {
                        await state.assignGroup(g.id, to: ids)
                        batchMode = false
                        selectedIds.removeAll()
                    }
                }
            }
            Button("移出分组") {
                let ids = Array(selectedIds)
                Task {
                    await state.assignGroup(nil, to: ids)
                    batchMode = false
                    selectedIds.removeAll()
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("重命名对话", isPresented: Binding(
            get: { renaming != nil },
            set: { if !$0 { renaming = nil } }
        )) {
            TextField("对话名称", text: $renameText)
            Button("取消", role: .cancel) { renaming = nil }
            Button("保存") {
                if let s = renaming { state.rename(s, to: renameText) }
                renaming = nil
            }
        }
        .alert("新建分组", isPresented: $showNewGroup) {
            TextField("分组名称，如：开发 / 运维", text: $newGroupName)
            Button("取消", role: .cancel) { newGroupName = "" }
            Button("创建") {
                let n = newGroupName
                newGroupName = ""
                let palette = ["#F26B3A", "#34C98E", "#3B82F6", "#E8A23B", "#A855F7", "#EC4899"]
                let color = palette[state.sessionMeta.groups.count % palette.count]
                Task { await state.createGroup(name: n, color: color) }
            }
        }
    }

    // MARK: - 顶部 & 搜索栏 & 分组条

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AgyBrandMark(size: isSidebarEmbedded ? 21 : 22, style: .plain)

                Text("Antigravity")
                    .font(.system(size: isSidebarEmbedded ? 18.5 : 20, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(AgyTheme.textPrimary)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Button {
                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) { showSearch.toggle() }
                    if !showSearch {
                        query = ""
                        state.searchResults = []
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(showSearch ? appearance.accent : AgyTheme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(
                            showSearch ? appearance.accent.opacity(0.12) : AgyTheme.surface,
                            in: Circle()
                        )
                        .overlay(
                            Circle().stroke(
                                showSearch ? appearance.accent.opacity(0.32) : AgyTheme.hairline,
                                lineWidth: 0.75
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())

                Button {
                    showNewGroup = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(AgyTheme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(AgyTheme.surface, in: Circle())
                        .overlay(Circle().stroke(AgyTheme.hairline, lineWidth: 0.75))
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())

                if !isSidebarEmbedded {
                    Button {
                        dismissDrawer()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AgyTheme.textPrimary)
                            .frame(width: 34, height: 34)
                            .background(AgyTheme.surface, in: Circle())
                            .overlay(Circle().stroke(AgyTheme.hairline, lineWidth: 0.75))
                            .contentShape(Circle())
                    }
                    .buttonStyle(PressableButtonStyle())
                }
            }
            .padding(.horizontal, isSidebarEmbedded ? 14 : 16)
            .padding(.top, isSidebarEmbedded ? 10 : 12)
            .padding(.bottom, 10)

            Rectangle()
                .fill(AgyTheme.hairline)
                .frame(height: 0.5)
                .padding(.bottom, 8)
        }
    }

    private var searchBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13.5))
                    .foregroundStyle(AgyTheme.textTertiary)
                TextField(fullTextMode ? "全文搜索历史对话内容…" : "搜索对话标题", text: $query)
                    .font(.system(size: 14.5))
                    .foregroundStyle(AgyTheme.textPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: query) { val in
                        if fullTextMode { triggerFullTextSearch(val) }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        state.searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(AgyTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(AgyTheme.hairline, lineWidth: 0.75)
            )

            Picker("搜索范围", selection: $fullTextMode) {
                Text("标题").tag(false)
                Text("全文内容").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: fullTextMode) { on in
                if on && !query.isEmpty { triggerFullTextSearch(query) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func triggerFullTextSearch(_ text: String) {
        searchDebounce?.cancel()
        searchDebounce = Task {
            try? await Task.sleep(nanoseconds: 320_000_000)
            guard !Task.isCancelled else { return }
            await state.searchFullText(text)
        }
    }

    private var groupChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                groupChip(title: "全部", colorHex: nil, selected: selectedGroupId == nil) {
                    selectedGroupId = nil
                }
                ForEach(state.sessionMeta.groups) { g in
                    groupChip(title: g.name, colorHex: g.color, selected: selectedGroupId == g.id) {
                        selectedGroupId = (selectedGroupId == g.id) ? nil : g.id
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            if selectedGroupId == g.id { selectedGroupId = nil }
                            Task { await state.deleteGroup(g) }
                        } label: { Label("删除分组", systemImage: "trash") }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func groupChip(title: String, colorHex: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5.5) {
                if let hex = colorHex {
                    Circle()
                        .fill(Color(agyHex: hex))
                        .frame(width: 6.5, height: 6.5)
                } else if selected {
                    Circle()
                        .fill(appearance.accent)
                        .frame(width: 6.5, height: 6.5)
                }
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? appearance.accent : AgyTheme.textSecondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                selected ? appearance.accent.opacity(0.13) : AgyTheme.surface,
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(
                    selected ? appearance.accent.opacity(0.45) : AgyTheme.hairline,
                    lineWidth: 0.75
                )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 全文搜索结果列表

    @ViewBuilder
    private var fullTextResultList: some View {
        if state.isSearchingFullText {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.8)
                Text("正在检索对话内容…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(AgyTheme.textSecondary)
            }
            .padding(.top, 24)
        } else if state.searchResults.isEmpty {
            Text("未在历史内容中找到「\(query)」")
                .font(.system(size: 14.5))
                .foregroundStyle(AgyTheme.textTertiary)
                .padding(.top, 24)
        } else {
            ForEach(state.searchResults) { res in
                Button {
                    if !isSidebarEmbedded {
                        dismissDrawer()
                    }
                    Task { await state.openSessionById(res.id) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(res.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            if let c = res.matchCount {
                                Text("\(c) 处命中")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(appearance.accent)
                            }
                        }
                        if let sn = res.snippet, !sn.isEmpty {
                            Text(sn)
                                .font(.system(size: 12.5))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Rectangle()
                    .fill(AgyTheme.hairline)
                    .frame(height: 0.5)
                    .padding(.leading, 18)
            }
        }
    }

    private func sensitiveTarget(for page: FullScreenSubpage) -> SensitiveAccessTarget? {
        switch page {
        case .settings: return .settings
        case .env: return .envVars
        case .memory: return .agentMemory
        case .voice: return .voiceSettings
        default: return nil
        }
    }

    private func openSubpage(_ page: FullScreenSubpage) {
        if let onOpenExternalSubpage {
            onOpenExternalSubpage(page)
            return
        }
        let performOpen: @MainActor () -> Void = {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                subpageOpen = true
                activeSubpage = page
            }
        }
        if let target = sensitiveTarget(for: page) {
            SpeakerVerificationManager.shared.requestSensitiveAccess(target: target, onAuthorized: performOpen)
        } else {
            performOpen()
        }
    }

    private func closeSubpageImmediate() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            settingsNested = false
            activeSubpage = nil
            subpageOpen = false
        }
    }

    // MARK: - 分组标题与会话行

    private func sectionHeader(_ title: String, icon: String? = nil, iconColor: Color = AgyTheme.textSecondary, count: Int? = nil) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(iconColor)
            }
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(AgyTheme.textSecondary)
            if let count, count > 0 {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(iconColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(iconColor.opacity(0.14), in: Capsule())
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private func allSectionHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Text(selectedGroupId == nil ? "全部对话" : "分组内会话")
                .font(.system(size: 11.5, weight: .semibold))
                .tracking(0.4)
                .foregroundStyle(AgyTheme.textSecondary)
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(AgyTheme.textTertiary)
            }
            Spacer(minLength: 0)
            Button {
                withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) {
                    batchMode.toggle()
                    selectedIds.removeAll()
                }
            } label: {
                Text(batchMode ? "完成" : "多选")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(batchMode ? appearance.accent : AgyTheme.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(
                        batchMode ? appearance.accent.opacity(0.12) : AgyTheme.surface,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().stroke(
                            batchMode ? appearance.accent.opacity(0.35) : AgyTheme.hairline,
                            lineWidth: 0.65
                        )
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 6)
    }

    private func sessionRow(_ s: Session, buckets: DrawerBuckets) -> some View {
        let isSelected = selectedIds.contains(s.id)
        let isCurrent = state.currentSession?.id == s.id && !batchMode
        let gid = state.groupId(for: s)
        let grp = gid.flatMap { buckets.groupMap[$0] }
        let runningNow = state.isSessionRunning(s)
        let unread = state.isUnread(s)
        let isPinned = buckets.pinnedSet.contains(s.id) || (s.pinned == true)

        return DrawerSessionRowView(
            sessionId: s.id,
            title: state.title(of: s),
            dateText: formattedDate(for: s, todayStart: buckets.todayStart),
            groupColorHex: grp?.color,
            groupName: grp?.name,
            isCurrent: isCurrent,
            isPinned: isPinned,
            isRunning: runningNow,
            isUnread: unread,
            batchMode: batchMode,
            isSelected: isSelected,
            accent: appearance.accent,
            showLiveVoiceButton: false,
            onTap: {
                if batchMode {
                    if isSelected { selectedIds.remove(s.id) } else { selectedIds.insert(s.id) }
                } else {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if !isSidebarEmbedded {
                        if state.currentSession?.id == s.id {
                            // 已在当前会话：直接零重建 120fps 滑回
                            dismissDrawer()
                        } else {
                            // 切换到新会话：先在全屏抽屉覆盖下启动切换，待底层首帧就绪再平滑退场，消除中途卡顿与旧会话闪现
                            Task { @MainActor in
                                Task { await state.open(s) }
                                try? await Task.sleep(nanoseconds: 35_000_000)
                                dismissDrawer()
                            }
                        }
                    } else {
                        Task { await state.open(s) }
                    }
                }
            },
            onStartLiveVoice: onStartLiveVoice.map { startLive in
                { startLive(s) }
            }
        )
        .equatable()
        .contextMenu {
            if let startLive = onStartLiveVoice {
                Button {
                    startLive(s)
                } label: {
                    Label("实时语音续聊", systemImage: "waveform.and.mic")
                }
                Divider()
            }
            Button {
                state.togglePin(s)
            } label: {
                Label(isPinned ? "取消置顶" : "置顶",
                      systemImage: isPinned ? "pin.slash" : "pin")
            }
            Button {
                renameText = state.title(of: s)
                renaming = s
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            if !state.sessionMeta.groups.isEmpty {
                Menu {
                    ForEach(state.sessionMeta.groups) { g in
                        Button(g.name) {
                            Task { await state.assignGroup(g.id, to: [s.id]) }
                        }
                    }
                    if grp != nil {
                        Divider()
                        Button("移出分组") {
                            Task { await state.assignGroup(nil, to: [s.id]) }
                        }
                    }
                } label: {
                    Label("归入分组", systemImage: "folder")
                }
            }
            Menu {
                Button("导出 Markdown (.md)") {
                    Task { exportURL = await state.exportSession(s, format: "md") }
                }
                Button("导出 JSON (.json)") {
                    Task { exportURL = await state.exportSession(s, format: "json") }
                }
            } label: {
                Label("导出会话", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button(role: .destructive) {
                Task { await state.deleteSession(s) }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    // MARK: - 多选批量操作底栏

    private var batchToolbar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(AgyTheme.hairline).frame(height: 0.6)
            HStack(spacing: 14) {
                Text("已选 \(selectedIds.count) 项")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(AgyTheme.textSecondary)
                Spacer()
                if !state.sessionMeta.groups.isEmpty {
                    Button {
                        showBatchGroupPicker = true
                    } label: {
                        Label("分组", systemImage: "folder")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .disabled(selectedIds.isEmpty)
                }
                Button(role: .destructive) {
                    let ids = Array(selectedIds)
                    Task {
                        await state.batchDeleteSessions(ids: ids)
                        batchMode = false
                        selectedIds.removeAll()
                    }
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .disabled(selectedIds.isEmpty)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(isSidebarEmbedded ? AgyTheme.sidebarCanvas : AgyTheme.canvas)
    }

    // MARK: - 底部账户切换与设置入口（Stitch 紧凑停靠底栏）

    private var footer: some View {
        let acctTitle = state.activeAccount?.displayLabel ?? state.currentInstance.name
        let acctSubtitle = state.activeAccount?.email
            ?? state.currentInstance.url.replacingOccurrences(of: "https://", with: "")

        return VStack(spacing: 0) {
            Rectangle().fill(AgyTheme.hairline).frame(height: 0.6)
            HStack(spacing: 9) {
                Button {
                    SpeakerVerificationManager.shared.requestSensitiveAccess(target: .accounts) {
                        showAccounts = true
                    }
                } label: {
                    HStack(spacing: 10) {
                        AgyAccountAvatar(
                            label: acctTitle,
                            accent: appearance.accent,
                            size: 36,
                            showOnlineDot: state.activeAccount != nil,
                            dotBorderColor: isSidebarEmbedded ? AgyTheme.sidebarCanvas : AgyTheme.canvas
                        )

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 4) {
                                Text(acctTitle)
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(AgyTheme.textPrimary)
                                    .lineLimit(1)
                                if state.isSwitchingAccount {
                                    ProgressView()
                                        .scaleEffect(0.62)
                                        .frame(width: 12, height: 12)
                                } else {
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(AgyTheme.textTertiary)
                                }
                            }
                            Text(acctSubtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if !state.accounts.isEmpty {
                        ForEach(state.accounts) { acct in
                            Button {
                                guard !acct.active else { return }
                                SpeakerVerificationManager.shared.requestSensitiveAccess(target: .accounts) {
                                    Task { _ = await state.switchAccount(to: acct) }
                                }
                            } label: {
                                Label(
                                    acct.email.isEmpty ? acct.displayLabel : "\(acct.displayLabel) · \(acct.email)",
                                    systemImage: acct.active ? "checkmark.circle.fill" : "person.crop.circle"
                                )
                            }
                        }
                        Divider()
                    }
                    Button {
                        SpeakerVerificationManager.shared.requestSensitiveAccess(target: .accounts) {
                            showAccounts = true
                        }
                    } label: {
                        Label("管理与添加账号…", systemImage: "person.badge.plus")
                    }
                }

                Spacer(minLength: 4)

                DrawerMusicButton {
                    openSubpage(.music)
                }

                Button {
                    openSubpage(.settings)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 14.5, weight: .medium))
                        Text("设置")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(AgyTheme.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(AgyTheme.surface, in: Capsule())
                    .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.75))
                }
                .buttonStyle(PressableButtonStyle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(isSidebarEmbedded ? AgyTheme.sidebarCanvas : AgyTheme.canvas)
    }
}

/// 隔离观察 MusicPlayerManager，防止播放进度每秒 4 次更新带动整个侧边栏会话列表重绘
private struct DrawerMusicButton: View {
    @ObservedObject private var music = MusicPlayerManager.shared
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Image(systemName: music.isPlaying ? "waveform" : "music.note")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(music.currentTrack != nil ? AgyTheme.emberCoral : AgyTheme.textPrimary)
            }
            .frame(width: 34, height: 34)
            .background(AgyTheme.surface, in: Circle())
            .overlay(Circle().stroke(AgyTheme.hairline, lineWidth: 0.75))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("音乐播放器")
    }
}

// MARK: - 十六进制颜色辅助

private extension Color {
    init(agyHex hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.95; g = 0.42; b = 0.23
        }
        self.init(red: r, green: g, blue: b)
    }
}

// MARK: - 配额面板（Stitch Obsidian Studio 环形卡片风格）

struct QuotaSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = AppearanceSettings.shared
    var embedded: Bool = false
    var onClose: (() -> Void)? = nil
    @State private var quota: QuotaResponse?
    @State private var loading = false
    @State private var refreshing = false
    @State private var loadError: String?
    @State private var showAccountSwitcher = false

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        ISO8601DateFormatter()
    }()

    private var displayedQuota: QuotaResponse? {
        quota ?? state.lastQuotaSnapshot
    }

    private func closeSelf() {
        if let onClose { onClose() } else { dismiss() }
    }

    @ViewBuilder
    var body: some View {
        if embedded {
            quotaBody
        } else {
            NavigationStack {
                quotaBody
            }
        }
    }

    private var quotaBody: some View {
        ScrollView {
            if let q = displayedQuota, hasQuotaContent(q) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 6) {
                        if let plan = q.plan, !plan.isEmpty, plan != "-" {
                            Image(systemName: "star.circle.fill")
                                .foregroundStyle(appearance.accent)
                            Text(plan)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                        }
                        Text(state.currentInstance.name)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(AgyTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(AgyTheme.surface, in: Capsule())
                            .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.6))
                        Spacer()
                        if let wk = q.week, (wk.calls ?? 0) > 0 {
                            Text("近 7 天 \(wk.calls ?? 0) 次任务")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(AgyTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, 2)

                    if let accEmail = q.accountEmail ?? state.activeAccount?.email, !accEmail.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(appearance.accent)
                            Text(accEmail)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .lineLimit(1)
                            Spacer()
                            if state.accounts.count > 1 {
                                Button {
                                    showAccountSwitcher = true
                                } label: {
                                    Text("切换账号")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(appearance.accent)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 3.5)
                                        .background(appearance.accent.opacity(0.13), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.top, -6)
                    }

                    if let groups = q.groups, !groups.isEmpty {
                        ForEach(groups) { g in
                            VStack(alignment: .leading, spacing: 0) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(localizedGroupName(g.name))
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(AgyTheme.textSecondary)
                                    Spacer()
                                    if let c = g.count, c > 0 {
                                        Text("\(c) 个模型")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(AgyTheme.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.top, 12)
                                .padding(.bottom, 8)

                                let validWins = g.windows.filter { $0.remaining != nil || $0.resetAt != nil }
                                ForEach(Array(validWins.enumerated()), id: \.element.id) { idx, w in
                                    if idx > 0 {
                                        Rectangle().fill(AgyTheme.hairline).frame(height: 0.6).padding(.leading, 14)
                                    }
                                    quotaWindowRow(w)
                                }

                                if let desc = g.desc, !desc.isEmpty {
                                    Text(shortGroupDesc(desc))
                                        .font(.system(size: 11))
                                        .foregroundStyle(AgyTheme.textTertiary)
                                        .padding(.horizontal, 14)
                                        .padding(.top, 2)
                                        .padding(.bottom, 10)
                                }
                            }
                            .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(AgyTheme.hairline, lineWidth: 0.75)
                            )
                        }
                    } else if let buckets = q.buckets, !buckets.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text("模型 5 小时配额")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(AgyTheme.textSecondary)
                                Spacer()
                                Text("\(buckets.count) 个模型")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(AgyTheme.textTertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 12)
                            .padding(.bottom, 8)

                            ForEach(Array(buckets.enumerated()), id: \.element.id) { idx, b in
                                if idx > 0 {
                                    Rectangle().fill(AgyTheme.hairline).frame(height: 0.6).padding(.leading, 14)
                                }
                                quotaWindowRow(QuotaWindow(
                                    window: "5h",
                                    label: b.label,
                                    remaining: b.remaining,
                                    resetAt: b.resetAt,
                                    desc: nil
                                ))
                            }
                        }
                        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(AgyTheme.hairline, lineWidth: 0.75)
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            } else if loading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在获取 \(state.currentInstance.name) 用量…")
                        .font(.system(size: 13))
                        .foregroundStyle(AgyTheme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
            } else {
                VStack(spacing: 10) {
                    Text(loadError ?? displayedQuota?.error ?? "当前实例暂未返回用量数据")
                        .font(.system(size: 13.5))
                        .foregroundStyle(AgyTheme.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Task { await load(force: true) }
                    }
                    .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
                .padding(.horizontal, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AgyTheme.canvasGrouped.ignoresSafeArea())
        .refreshable { await load(force: true) }
        .navigationTitle("用量")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        closeSelf()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 15, weight: .semibold))
                            Text("返回")
                        }
                    }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await load(force: true) }
                } label: {
                    if refreshing {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(refreshing)
            }
        }
        .task(id: "\(state.currentInstanceId)|\(state.activeAccountId ?? "")") {
            quota = nil
            loadError = nil
            if state.lastQuotaSnapshot?.accountId == state.activeAccountId && state.lastQuotaSnapshot != nil {
                try? await Task.sleep(nanoseconds: 360_000_000)
                guard !Task.isCancelled else { return }
            }
            await load(force: false)
        }
        .sheet(isPresented: $showAccountSwitcher) {
            AccountsSheet(dismissOnSwitch: true)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            Task { await load(force: false) }
        }
    }

    private func hasQuotaContent(_ q: QuotaResponse) -> Bool {
        if let g = q.groups, !g.isEmpty { return true }
        if let b = q.buckets, !b.isEmpty { return true }
        return false
    }

    private func quotaWindowRow(_ w: QuotaWindow) -> some View {
        let frac = max(0, min(1, w.remaining ?? 0))
        let pct = Int((frac * 100).rounded())
        let ringColor = color(for: frac)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(w.label)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(AgyTheme.textPrimary)
                if let reset = resetText(w.resetAt), pct < 100 {
                    Text(reset)
                        .font(.system(size: 12))
                        .foregroundStyle(AgyTheme.textSecondary)
                } else if let reset = resetText(w.resetAt) {
                    Text("满额 · \(reset)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(AgyTheme.textTertiary)
                }
            }
            Spacer(minLength: 8)
            if w.remaining != nil {
                HStack(spacing: 8) {
                    Text("\(pct)%")
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(AgyTheme.textPrimary)
                    QuotaRingView(progress: frac, color: ringColor)
                        .frame(width: 22, height: 22)
                }
            } else {
                Text("未提供")
                    .font(.system(size: 12.5))
                    .foregroundStyle(AgyTheme.textTertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func localizedGroupName(_ raw: String) -> String {
        switch raw {
        case "Gemini Models": return "Gemini 模型"
        case "Claude and GPT models": return "Claude 与 GPT 模型"
        default: return raw
        }
    }

    private func shortGroupDesc(_ raw: String) -> String {
        raw.replacingOccurrences(of: "Models within this group: ", with: "包含模型：")
    }

    private func load(force: Bool = false) async {
        let targetEpoch = state.instanceEpoch
        if displayedQuota == nil || !hasQuotaContent(displayedQuota!) { loading = true }
        refreshing = true
        loadError = nil
        defer {
            if targetEpoch == state.instanceEpoch {
                loading = false
                refreshing = false
            }
        }
        do {
            let q = try await APIClient.shared.quota(force: force)
            guard targetEpoch == state.instanceEpoch else { return }
            if hasQuotaContent(q) {
                quota = q
                state.lastQuotaSnapshot = q
                state.syncWidgetSnapshot()
            } else {
                quota = q
                loadError = q.error ?? "当前实例暂未返回用量数据"
            }
        } catch {
            guard targetEpoch == state.instanceEpoch else { return }
            if displayedQuota == nil || !hasQuotaContent(displayedQuota!) {
                loadError = error.localizedDescription
            } else if force {
                state.showToast("刷新失败：\(error.localizedDescription)")
            }
        }
    }

    private func color(for r: Double) -> Color {
        r < 0.2 ? AgyTheme.crimson : (r < 0.5 ? AgyTheme.amber : AgyTheme.mint)
    }

    private func resetText(_ iso: String?) -> String? {
        guard let iso else { return nil }
        let date = Self.isoFractional.date(from: iso) ?? Self.isoPlain.date(from: iso)
        guard let d = date else { return nil }
        let diff = d.timeIntervalSinceNow
        if diff <= 0 { return "即将重置" }
        let days = Int(diff) / 86400
        let hours = (Int(diff) % 86400) / 3600
        let mins = (Int(diff) % 3600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时后重置" }
        if hours > 0 { return "\(hours) 小时 \(mins) 分后重置" }
        return "\(mins) 分钟后重置"
    }
}

private struct QuotaRingView: View {
    let progress: Double
    let color: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(AgyTheme.surfacePill, lineWidth: 3)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, progress)))
                .stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }
}
