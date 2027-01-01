import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - 独立后台文件导入与图片压缩助手（零 Actor 隔离冲突）

private struct ImportedFilePayload: Sendable {
    let name: String
    let data: Data
    let isImage: Bool
    let fileURL: URL?
    let fileSize: Int
}

private enum FileImportHelper {
    static let maxUploadBytes = 100 * 1024 * 1024
    static let importImageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif"]

    private static func sniffImageExtension(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let b = [UInt8](data.prefix(12))
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 { return "png" }
        if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return "jpg" }
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38 { return "gif" }
        if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
           b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return "webp" }
        // ISO BMFF ftyp box (HEIC / HEIF / AVIF)
        if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 {
            let brand = String(bytes: b[8..<12], encoding: .ascii)?.lowercased() ?? ""
            if brand.hasPrefix("hei") || brand.hasPrefix("hev") || brand == "mif1" || brand == "msf1" {
                return "heic"
            }
        }
        return nil
    }

    private static func replaceExtension(of fileName: String, with newExt: String) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        let safeStem = stem.isEmpty ? "photo" : stem
        return "\(safeStem).\(newExt)"
    }

    static func normalizedImageData(_ raw: Data, fileName: String) -> (data: Data, name: String) {
        let sniffed = sniffImageExtension(raw)
        let ext = sniffed ?? (fileName as NSString).pathExtension.lowercased()
        if ext == "gif" {
            return (raw, replaceExtension(of: fileName, with: "gif"))
        }
        let needsConvert = (ext == "heic" || ext == "heif" || sniffed == nil || raw.count > 4 * 1024 * 1024)
        guard needsConvert, let img = UIImage(data: raw) else {
            let matchedExt = (ext == "jpeg") ? "jpg" : (ext.isEmpty ? "jpg" : ext)
            return (raw, replaceExtension(of: fileName, with: matchedExt))
        }
        let maxEdge: CGFloat = 2400
        let pixelW = img.size.width * img.scale
        let pixelH = img.size.height * img.scale
        let longest = max(pixelW, pixelH)
        let targetImage: UIImage
        if longest > maxEdge && longest > 0 {
            let ratio = maxEdge / longest
            let newSize = CGSize(width: max(1, (pixelW * ratio).rounded()),
                                 height: max(1, (pixelH * ratio).rounded()))
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = false
            targetImage = UIGraphicsImageRenderer(size: newSize, format: fmt).image { _ in
                img.draw(in: CGRect(origin: .zero, size: newSize))
            }
        } else {
            targetImage = img
        }
        guard let jpg = targetImage.jpegData(compressionQuality: 0.85) else {
            let fallbackExt = sniffed ?? ((ext == "jpeg" || ext.isEmpty) ? "jpg" : ext)
            return (raw, replaceExtension(of: fileName, with: fallbackExt))
        }
        return (jpg, replaceExtension(of: fileName, with: "jpg"))
    }

    static func importFiles(from urls: [URL], moveIfInTemporaryInbox: Bool = true) -> (imported: [ImportedFilePayload], errors: [String]) {
        var imported: [ImportedFilePayload] = []
        var errors: [String] = []
        let fm = FileManager.default

        for url in urls {
            let fileName = url.lastPathComponent.isEmpty ? "file.bin" : url.lastPathComponent
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }

            do {
                let rv = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if rv.isDirectory == true {
                    errors.append("「\(fileName)」是文件夹，请先压缩为 zip 后再上传")
                    continue
                }
                if let knownSize = rv.fileSize, knownSize > maxUploadBytes {
                    errors.append("「\(fileName)」超过 100MB 上传限制")
                    continue
                }

                let ext = url.pathExtension.lowercased()
                let isImg = importImageExts.contains(ext) && (rv.fileSize ?? 0) <= 25 * 1024 * 1024

                if isImg {
                    let raw = try Data(contentsOf: url)
                    if raw.isEmpty {
                        errors.append("「\(fileName)」为空文件")
                        continue
                    }
                    if raw.count > maxUploadBytes {
                        errors.append("「\(fileName)」超过 100MB 上传限制")
                        continue
                    }
                    let norm = normalizedImageData(raw, fileName: fileName)
                    imported.append(ImportedFilePayload(
                        name: norm.name,
                        data: norm.data,
                        isImage: true,
                        fileURL: nil,
                        fileSize: norm.data.count
                    ))
                    if moveIfInTemporaryInbox && url.path.contains("/tmp/") {
                        try? fm.removeItem(at: url)
                    }
                } else {
                    // 非图片与大文件直接移入或拷贝到临时文件，流式上传零内存暴涨
                    let stagedURL = fm.temporaryDirectory
                        .appendingPathComponent("agy_up_\(UUID().uuidString)_\(fileName)")
                    if fm.fileExists(atPath: stagedURL.path) {
                        try? fm.removeItem(at: stagedURL)
                    }
                    if moveIfInTemporaryInbox && url.path.contains("/tmp/") {
                        do {
                            try fm.moveItem(at: url, to: stagedURL)
                        } catch {
                            try fm.copyItem(at: url, to: stagedURL)
                        }
                    } else {
                        try fm.copyItem(at: url, to: stagedURL)
                    }
                    let attrs = try fm.attributesOfItem(atPath: stagedURL.path)
                    let actualSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
                    if actualSize <= 0 {
                        try? fm.removeItem(at: stagedURL)
                        errors.append("「\(fileName)」为空文件")
                        continue
                    }
                    if actualSize > maxUploadBytes {
                        try? fm.removeItem(at: stagedURL)
                        errors.append("「\(fileName)」超过 100MB 上传限制")
                        continue
                    }
                    imported.append(ImportedFilePayload(
                        name: fileName,
                        data: Data(),
                        isImage: false,
                        fileURL: stagedURL,
                        fileSize: actualSize
                    ))
                }
            } catch {
                errors.append("读取「\(fileName)」失败：\(error.localizedDescription)")
            }
        }

        return (imported, errors)
    }
}

// MARK: - 显示单元（支持 OpenMinis 连续工具折叠 + 行级 Equatable 记忆）

private enum ChatDisplayUnit: Identifiable {
    case single(ChatItem)
    case toolGroup(id: UUID, items: [ChatItem], isLiveGroup: Bool)

    var id: UUID {
        switch self {
        case .single(let item): return item.id
        case .toolGroup(let id, _, _): return id
        }
    }
}

// MARK: - 隔离式流式跟底监听（仅订阅 LiveStreamStore.layoutTick，零列表 diff）

private struct StreamingScrollObserver: View {
    @ObservedObject var liveStream: LiveStreamStore
    let isRunning: Bool
    let onLayoutGrow: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: liveStream.layoutTick) { _ in
                guard isRunning else { return }
                onLayoutGrow()
            }
    }
}

private struct LiveVoiceLaunchRequest: Identifiable, Equatable {
    let id = UUID()
    let context: LiveVoiceSessionContext
    var resumeExisting: Bool = false
}

private enum ChatFullScreenCover: Identifiable, Equatable {
    case camera
    case liveVoice(LiveVoiceLaunchRequest)
    case attachmentPreview(UUID)

    var id: String {
        switch self {
        case .camera: return "camera"
        case .liveVoice(let req): return "liveVoice-\(req.id.uuidString)"
        case .attachmentPreview(let aid): return "attachPreview-\(aid.uuidString)"
        }
    }
}

private enum ChatToolSheet: Identifiable {
    case fileBrowser
    case terminal
    case sessionUsage
    case shareCard
    case toolDetail(ToolInspectPayload)

    var id: String {
        switch self {
        case .fileBrowser: return "files"
        case .terminal: return "terminal"
        case .sessionUsage: return "usage"
        case .shareCard: return "share"
        case .toolDetail(let p): return "tool-\(p.id.uuidString)"
        }
    }
}

private struct ChatUnitRow: View, Equatable {
    let unit: ChatDisplayUnit
    let isLive: Bool
    let canRecover: Bool
    let isSearchHighlighted: Bool
    let fontScaleRaw: Int
    let accentThemeRaw: String
    let speakingItemId: UUID?
    let loadingTTSItemId: UUID?
    let liveStream: LiveStreamStore
    let onShowMenu: (ChatItem) -> Void
    let actions: MessageActions

    static func == (a: ChatUnitRow, b: ChatUnitRow) -> Bool {
        guard a.isLive == b.isLive,
              a.canRecover == b.canRecover,
              a.isSearchHighlighted == b.isSearchHighlighted,
              a.fontScaleRaw == b.fontScaleRaw,
              a.accentThemeRaw == b.accentThemeRaw else { return false }
        switch (a.unit, b.unit) {
        case (.single(let x), .single(let y)):
            let aSpeak = a.speakingItemId == x.id
            let bSpeak = b.speakingItemId == y.id
            let aLoad = a.loadingTTSItemId == x.id
            let bLoad = b.loadingTTSItemId == y.id
            return x.id == y.id && aSpeak == bSpeak && aLoad == bLoad && sameChatKind(x.kind, y.kind)
        case (.toolGroup(let id1, let xs, let l1), .toolGroup(let id2, let ys, let l2)):
            guard id1 == id2, l1 == l2, xs.count == ys.count else { return false }
            for i in xs.indices {
                if xs[i].id != ys[i].id || !sameChatKind(xs[i].kind, ys[i].kind) { return false }
            }
            return true
        default:
            return false
        }
    }

    var body: some View {
        let snapshot = AppearanceSnapshot(
            fontScale: FontScaleLevel(rawValue: fontScaleRaw) ?? .standard,
            accentTheme: AccentTheme(rawValue: accentThemeRaw) ?? .ember
        )
        Group {
            switch unit {
            case .single(let item):
                MessageRow(
                    item: item,
                    isLive: isLive,
                    canRecover: canRecover,
                    actions: actions,
                    isSpeaking: speakingItemId == item.id,
                    isLoadingTTS: loadingTTSItemId == item.id,
                    appearance: snapshot,
                    liveStream: liveStream,
                    onShowMenu: onShowMenu
                )
            case .toolGroup(_, let groupItems, let isLiveGroup):
                ToolGroupView(
                    items: groupItems,
                    isLiveGroup: isLiveGroup,
                    appearance: snapshot,
                    onInspectTool: actions.inspectTool
                )
            }
        }
        .padding(isSearchHighlighted ? 6 : 0)
        .background {
            if isSearchHighlighted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(snapshot.accent.opacity(0.09))
            }
        }
        .overlay {
            if isSearchHighlighted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(snapshot.accent.opacity(0.55), lineWidth: 1.3)
            }
        }
    }
}

/// 隔离观察 25Hz 语音电平波形，彻底避免录音时重绘整个 ChatView
private struct VoiceWaveformDotsView: View {
    @ObservedObject private var meter = SpeechManager.shared.meter

    var body: some View {
        let dotLevels = Array(meter.levels.suffix(14))
        HStack(alignment: .center, spacing: 5.5) {
            ForEach(Array(dotLevels.enumerated()), id: \.offset) { _, lvl in
                Capsule()
                    .fill(AgyTheme.textPrimary.opacity(lvl > 0.22 ? 0.86 : 0.38))
                    .frame(width: 3, height: max(3.5, lvl * 22))
            }
        }
        .frame(height: 24)
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.08), value: meter.levels)
    }
}

/// 隔离观察 RealtimeVoiceManager 状态（仅用于输入框右下角 40×40 按钮），彻底消除最小化语音通话时 30Hz audioLevel 拖卡整个聊天页
private struct ComposerLiveVoiceButtonFace: View {
    @ObservedObject private var liveVoice = RealtimeVoiceManager.shared
    let accent: Color

    var body: some View {
        let minimizedActive = liveVoice.isCallOngoing && liveVoice.isMinimized
        Image(systemName: "waveform")
            .font(.system(size: 16.5, weight: .semibold))
            .foregroundStyle(minimizedActive ? Color.white : accent)
            .frame(width: 40, height: 40)
            .background(
                minimizedActive ? AgyTheme.mint : accent.opacity(0.14),
                in: Circle()
            )
            .overlay {
                if !minimizedActive {
                    Circle().stroke(
                        liveVoice.isConfigured ? accent.opacity(0.28) : accent.opacity(0.42),
                        lineWidth: 0.85
                    )
                }
            }
    }
}

/// 稳定的回调引用箱：隔离 ChatMessageListSection 与输入草稿状态，打字时零列表 diff / displayUnits 重算
@MainActor
private final class ChatListCallbacksBox: ObservableObject {
    var rowActions: MessageActions = .none
    var onShowMenu: ((ChatItem) -> Void)?
    var onOpenSubpage: ((FullScreenSubpage) -> Void)?
    var onInsertSlash: (() -> Void)?
}

/// 稳定抽屉控制句柄：点击关闭或滑出时直接驱动纯 GPU 位移，
/// 不在动画第 0 帧触发 ChatView / DrawerView 重建，杜绝首帧掉帧与收尾提前截断
@MainActor
private final class DrawerMotionController: ObservableObject {
    var closeHandler: ((Double?) -> Void)?
}

/// 1:1 满帧跟手抽屉容器：外层仅在挂载/卸载抽屉时重算，内层纯 GPU 位移合成不重建 ChatView / DrawerView
private struct InteractiveDrawerContainer<Main: View, Drawer: View>: View {
    let isTwoColumn: Bool
    @Binding var isOpen: Bool
    @Binding var isSidebarVisible: Bool
    let openRequestSeq: Int
    let drawerSubpageOpen: Bool
    let containerWidth: CGFloat
    let onPrepareOpen: () -> Void
    let main: Main
    @ViewBuilder let makeDrawer: (@escaping () -> Void) -> Drawer

    @StateObject private var controller = DrawerMotionController()
    @State private var isMounted = false

    private func mountImmediately() {
        if !isMounted { isMounted = true }
    }

    private func unmountImmediately() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if isMounted { isMounted = false }
            if isOpen { isOpen = false }
        }
    }

    var body: some View {
        let shouldBuildDrawer = !isTwoColumn && (isMounted || isOpen)
        InteractiveDrawerMotionLayer(
            isTwoColumn: isTwoColumn,
            isOpen: $isOpen,
            isSidebarVisible: $isSidebarVisible,
            openRequestSeq: openRequestSeq,
            drawerSubpageOpen: drawerSubpageOpen,
            containerWidth: containerWidth,
            isDrawerMounted: shouldBuildDrawer,
            controller: controller,
            onRequestMount: { mountImmediately() },
            onRequestUnmountImmediate: { unmountImmediately() },
            onPrepareOpen: onPrepareOpen,
            main: main,
            drawer: shouldBuildDrawer ? makeDrawer {
                if let close = controller.closeHandler {
                    close(nil)
                } else {
                    isOpen = false
                }
            } : nil
        )
        .onChange(of: isOpen) { open in
            if open {
                mountImmediately()
            }
        }
        .onChange(of: openRequestSeq) { _ in
            guard !isTwoColumn else { return }
            mountImmediately()
        }
        .onChange(of: isTwoColumn) { wide in
            if wide {
                unmountImmediately()
            }
        }
    }
}

private struct InteractiveDrawerMotionLayer<Main: View, Drawer: View>: View {
    let isTwoColumn: Bool
    @Binding var isOpen: Bool
    @Binding var isSidebarVisible: Bool
    let openRequestSeq: Int
    let drawerSubpageOpen: Bool
    let containerWidth: CGFloat
    let isDrawerMounted: Bool
    let controller: DrawerMotionController
    let onRequestMount: () -> Void
    let onRequestUnmountImmediate: () -> Void
    let onPrepareOpen: () -> Void
    let main: Main
    let drawer: Drawer?

    @State private var progress: CGFloat = 0
    @State private var isEdgeOpening = false
    @State private var isDraggingClose = false
    @State private var isClosing = false
    @State private var openTask: Task<Void, Never>? = nil
    @State private var closeTask: Task<Void, Never>? = nil
    @State private var suppressNextOpenAnim = false

    private var drawerWidth: CGFloat {
        max(1, containerWidth)
    }

    private func smoothCurve(duration: Double) -> Animation {
        .timingCurve(0.22, 1.0, 0.36, 1.0, duration: duration)
    }

    private func cancelPendingTasks() {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
    }

    private func animateOpen(duration: Double = 0.32, waitOneFrame: Bool = false) {
        cancelPendingTasks()
        isClosing = false
        if waitOneFrame {
            // 让新挂载的 DrawerView 在屏外先完成首帧布局，下一帧再纯 GPU 平滑滑入，避免第 1~2 帧掉帧
            openTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 16_000_000)
                guard !Task.isCancelled, isOpen, !isClosing else { return }
                withAnimation(smoothCurve(duration: duration)) {
                    progress = 1
                }
                openTask = nil
            }
        } else {
            withAnimation(smoothCurve(duration: duration)) {
                progress = 1
            }
        }
    }

    private func triggerClose(duration customDuration: Double? = nil) {
        guard !isClosing else { return }
        cancelPendingTasks()
        isClosing = true
        isEdgeOpening = false
        isDraggingClose = false

        let remaining = max(0.0, min(1.0, Double(progress)))
        if remaining <= 0.002 {
            progress = 0
            isClosing = false
            onRequestUnmountImmediate()
            return
        }

        let dur = customDuration ?? max(0.18, min(0.30, 0.30 * remaining))
        withAnimation(smoothCurve(duration: dur)) {
            progress = 0
        }
        // 严格等待减速曲线 100% 滑出屏幕后再无动画卸载，彻底消除尾巴截断闪跳
        let waitNs = UInt64((dur + 0.035) * 1_000_000_000)
        closeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled else { return }
            isClosing = false
            closeTask = nil
            onRequestUnmountImmediate()
        }
    }

    var body: some View {
        let dw = drawerWidth
        let clamped = max(0, min(1, progress))

        ZStack(alignment: .leading) {
            main
                .offset(x: isTwoColumn ? 0 : dw * 0.14 * clamped)

            // 独立左边缘 22pt 唤出条（避开顶栏侧栏键与底栏 + 键）：不与正文 ScrollView / 点击争抢手势
            if (!isTwoColumn && (!isOpen || isClosing)) || (isTwoColumn && !isSidebarVisible) {
                Color.clear
                    .frame(width: 22)
                    .frame(maxHeight: .infinity)
                    .padding(.top, 54)
                    .padding(.bottom, 76)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 8, coordinateSpace: .global)
                            .onChanged { v in
                                if isTwoColumn {
                                    guard v.translation.width > 36,
                                          abs(v.translation.width) > abs(v.translation.height) * 1.25 else { return }
                                    if !isSidebarVisible {
                                        onPrepareOpen()
                                        isSidebarVisible = true
                                    }
                                    return
                                }
                                if !isEdgeOpening {
                                    guard v.translation.width > 4,
                                          abs(v.translation.width) >= abs(v.translation.height) * 0.9 else { return }
                                    cancelPendingTasks()
                                    isClosing = false
                                    isEdgeOpening = true
                                    onPrepareOpen()
                                    onRequestMount()
                                }
                                progress = max(0, min(1, v.translation.width / dw))
                            }
                            .onEnded { v in
                                guard !isTwoColumn, isEdgeOpening else { return }
                                isEdgeOpening = false
                                let extraVelocity = max(0, v.predictedEndTranslation.width - v.translation.width)
                                if v.translation.width > dw * 0.22 || v.predictedEndTranslation.width > dw * 0.40 {
                                    let rem = max(0.05, 1.0 - Double(progress))
                                    let dur = max(0.16, min(0.30, rem * 0.34 - min(0.08, Double(extraVelocity) / 4500.0)))
                                    suppressNextOpenAnim = true
                                    isOpen = true
                                    animateOpen(duration: dur, waitOneFrame: false)
                                } else {
                                    let dur = max(0.14, min(0.24, Double(progress) * 0.28))
                                    triggerClose(duration: dur)
                                }
                            }
                    )
                    .zIndex(2)
            }

            if !isTwoColumn && isDrawerMounted, let drawer {
                // 抽屉滑动时的底层柔和暗幕（与主界面右移视差同步淡入淡出）
                Color.black
                    .opacity(0.24 * Double(clamped))
                    .ignoresSafeArea()
                    .allowsHitTesting(!isClosing && clamped > 0.02)
                    .transition(.identity)
                    .onTapGesture {
                        triggerClose()
                    }
                    .zIndex(3)

                drawer
                    .frame(width: dw)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .trailing) {
                        if clamped > 0.005 && clamped < 0.995 {
                            Rectangle()
                                .fill(AgyTheme.hairlineStrong)
                                .frame(width: 0.6)
                                .ignoresSafeArea()
                                .allowsHitTesting(false)
                        }
                    }
                    .offset(x: -dw * (1 - clamped))
                    .allowsHitTesting(!isClosing)
                    .transition(.identity)
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 14, coordinateSpace: .global)
                            .onChanged { v in
                                guard isOpen, !isClosing, !drawerSubpageOpen else { return }
                                if !isDraggingClose {
                                    guard v.translation.width < -12,
                                          abs(v.translation.width) > abs(v.translation.height) * 1.35 else { return }
                                    cancelPendingTasks()
                                    isDraggingClose = true
                                }
                                progress = max(0, min(1, 1 + (v.translation.width + 12) / dw))
                            }
                            .onEnded { v in
                                guard isDraggingClose else { return }
                                isDraggingClose = false
                                let flickVelocity = max(0, v.translation.width - v.predictedEndTranslation.width)
                                if v.translation.width < -66 || v.predictedEndTranslation.width < -155 {
                                    let rem = max(0.05, Double(progress))
                                    let dur = max(0.14, min(0.28, rem * 0.30 - min(0.08, Double(flickVelocity) / 4500.0)))
                                    triggerClose(duration: dur)
                                } else {
                                    let rem = max(0.05, 1.0 - Double(progress))
                                    let dur = max(0.16, min(0.26, rem * 0.30))
                                    animateOpen(duration: dur, waitOneFrame: false)
                                }
                            }
                    )
                    .zIndex(4)
            }
        }
        .onAppear {
            controller.closeHandler = { dur in
                triggerClose(duration: dur)
            }
        }
        .onDisappear {
            cancelPendingTasks()
        }
        .onChange(of: openRequestSeq) { _ in
            guard !isTwoColumn else { return }
            if !isOpen {
                isOpen = true
            } else if isClosing || progress < 0.99 {
                let rem = max(0.05, 1.0 - Double(progress))
                animateOpen(duration: max(0.16, min(0.30, rem * 0.30)), waitOneFrame: false)
            }
        }
        .onChange(of: isOpen) { open in
            if open {
                if suppressNextOpenAnim {
                    suppressNextOpenAnim = false
                    return
                }
                if progress < 0.01 {
                    animateOpen(duration: 0.32, waitOneFrame: true)
                } else {
                    let rem = max(0.05, 1.0 - Double(progress))
                    animateOpen(duration: max(0.16, min(0.30, rem * 0.30)), waitOneFrame: false)
                }
            } else if !isClosing {
                if progress > 0.002 {
                    triggerClose(duration: 0.28)
                } else {
                    onRequestUnmountImmediate()
                }
            }
        }
    }
}

// MARK: - 主聊天视图

struct ChatView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var router: DeepLinkRouter
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var speech = SpeechManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared

    @AppStorage("agy_ipad_sidebar_visible") private var isSidebarVisible: Bool = true
    @StateObject private var listCallbacks = ChatListCallbacksBox()
    @State private var showDrawer = false
    @State private var drawerOpenSeq = 0
    @State private var drawerSubpageOpen = false
    @State private var chatSubpage: FullScreenSubpage? = nil
    @State private var chatSettingsNested = false
    @State private var showRunningList = false
    @State private var confirmStopBannerTask: RunningTask? = nil
    @State private var confirmStopSheetTask: RunningTask? = nil
    @State private var showModelPicker = false
    @State private var showResumeModelPicker = false
    @State private var showResumeAccountPicker = false
    @State private var showAccountsManager = false
    @State private var activeCover: ChatFullScreenCover? = nil
    @State private var pendingLiveVoiceTask: Task<Void, Never>? = nil
    @State private var showPhotoPicker = false
    @State private var lastObservedSessionId: String? = nil
    @State private var isImportingFiles = false
    @State private var showTransferSheet = false
    @State private var exportFileURL: URL?
    @State private var chatToolSheet: ChatToolSheet? = nil
    @State private var showChatSearch = false
    @State private var mentionHits: [FSSearchHit] = []
    @State private var isSearchingMentions = false
    @State private var activeMentionQuery: String? = nil
    @State private var mentionDebounce: Task<Void, Never>? = nil

    /// 孤立本地输入草稿，配合独立 ChatMessageListSection 实现打字时零消息列表重算
    @State private var input: String = ""
    @State private var draftBeforeVoice: String = ""
    @State private var pendingAutoSendAfterVoice = false
    @State private var isStartingVoiceInput = false
    @State private var voiceStartTask: Task<Void, Never>? = nil
    @State private var voiceSessionToken = UUID()
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var assistantMenu: ChatItem? = nil
    @State private var capturedImage: UIImage?
    @FocusState private var inputFocused: Bool
    @State private var editingItem: ChatItem?
    @State private var editingPaths: [String] = []

    private func syncListCallbacks() {
        listCallbacks.rowActions = rowActions
        listCallbacks.onShowMenu = { item in
            assistantMenu = item
        }
        listCallbacks.onOpenSubpage = { page in
            openChatSubpage(page)
        }
        listCallbacks.onInsertSlash = {
            input = "/"
            inputFocused = true
        }
    }

    var body: some View {
        GeometryReader { rootGeo in
            let isTwoColumnLayout = (horizontalSizeClass == .regular) && (rootGeo.size.width >= 700)
            let sidebarWidth: CGFloat = min(336, max(280, rootGeo.size.width * 0.29))
            let detailWidth: CGFloat = max(320, rootGeo.size.width - ((isTwoColumnLayout && isSidebarVisible) ? sidebarWidth : 0))
            let readingMaxWidth: CGFloat = detailWidth > 760 ? 820 : .infinity

            ZStack(alignment: .leading) {
                InteractiveDrawerContainer(
                    isTwoColumn: isTwoColumnLayout,
                    isOpen: $showDrawer,
                    isSidebarVisible: $isSidebarVisible,
                    openRequestSeq: drawerOpenSeq,
                    drawerSubpageOpen: drawerSubpageOpen,
                    containerWidth: rootGeo.size.width,
                    onPrepareOpen: {
                        dismissKeyboard()
                        if editingItem == nil {
                            let isVoiceActive = speech.isRecording || speech.isTranscribing || isStartingVoiceInput
                            state.saveDraft(isVoiceActive ? draftBeforeVoice : input, for: state.currentSession?.id)
                        }
                    },
                    main: HStack(spacing: 0) {
                        if isTwoColumnLayout && isSidebarVisible {
                            DrawerView(
                                isPresented: $showDrawer,
                                subpageOpen: $drawerSubpageOpen,
                                isSidebarEmbedded: true,
                                onOpenExternalSubpage: { page in
                                    openChatSubpage(page)
                                },
                                onStartLiveVoice: { session in
                                    presentLiveVoice(for: session, fromMenu: true)
                                }
                            )
                            .frame(width: sidebarWidth)
                            .frame(maxHeight: .infinity)
                            .transition(.move(edge: .leading))
                        }

                        VStack(spacing: 0) {
                            header(isTwoColumn: isTwoColumnLayout)
                            VStack(spacing: 0) {
                                if let active = activeBannerTask {
                                    activeTaskBar(active)
                                        .frame(maxWidth: readingMaxWidth)
                                        .frame(maxWidth: .infinity)
                                        .transition(.move(edge: .top).combined(with: .opacity))
                                }
                            }
                            .clipped()
                            .animation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24), value: activeBannerTask?.taskId)
                            Rectangle()
                                .fill(AgyTheme.hairline)
                                .frame(height: 0.5)
                            ChatMessageListSection(
                                readingMaxWidth: readingMaxWidth,
                                showChatSearch: $showChatSearch,
                                callbacks: listCallbacks
                            )
                            VStack(spacing: 0) {
                                if state.pendingUndoTransfer != nil {
                                    undoTransferBar
                                        .frame(maxWidth: readingMaxWidth)
                                        .frame(maxWidth: .infinity)
                                        .transition(.move(edge: .bottom).combined(with: .opacity))
                                }
                            }
                            .clipped()
                            .animation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22), value: state.pendingUndoTransfer != nil)
                            ChatMusicMiniBar {
                                openChatSubpage(.music)
                            }
                            .frame(maxWidth: readingMaxWidth)
                            .frame(maxWidth: .infinity)
                            composer(readingMaxWidth: readingMaxWidth)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(AgyTheme.canvas.ignoresSafeArea())
                    },
                    makeDrawer: { closeDrawer in
                        DrawerView(
                            isPresented: $showDrawer,
                            subpageOpen: $drawerSubpageOpen,
                            onRequestClose: closeDrawer,
                            onOpenExternalSubpage: { page in
                                openChatSubpage(page)
                            },
                            onStartLiveVoice: { session in
                                presentLiveVoice(for: session, fromMenu: true)
                            }
                        )
                    }
                )

                if let page = chatSubpage {
                    FullScreenSubpageHost(
                        page: page,
                        swipeBackEnabled: !(page == .settings && chatSettingsNested),
                        onDismissed: closeChatSubpageImmediate,
                        onSettingsNestedChanged: { nested in
                            chatSettingsNested = nested
                        },
                        onOpenSession: { sid in
                            closeChatSubpageImmediate()
                            showDrawer = false
                            Task { await state.openSessionById(sid) }
                        },
                        onLogout: {
                            closeChatSubpageImmediate()
                            showDrawer = false
                        }
                    )
                }
            }
            .animation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.28), value: isSidebarVisible)
            .onChange(of: isTwoColumnLayout) { wide in
                if wide && showDrawer {
                    showDrawer = false
                    isSidebarVisible = true
                }
            }
            .background {
                // iPad 外接键盘快捷键（⌘\ 折叠/展开侧栏、⌘N 新建对话、⌘F 会话内搜索、⌘↩ 发送/中途插话）
                Group {
                    Button("") {
                        toggleSidebarOrDrawer(isTwoColumn: isTwoColumnLayout)
                    }
                    .keyboardShortcut("\\", modifiers: .command)

                    Button("") {
                        startNewChatAction()
                    }
                    .keyboardShortcut("n", modifiers: .command)

                    Button("") {
                        toggleChatSearchAction()
                    }
                    .keyboardShortcut("f", modifiers: .command)

                    Button("") {
                        let hasContent = !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.attachments.isEmpty
                        if hasContent && !state.isUploadingAttachments {
                            submitComposerInput(preferSteer: state.isCurrentTaskRunning, steerSource: "ios_chat")
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                }
                .frame(width: 0, height: 0)
                .opacity(0.001)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onAppear {
            syncListCallbacks()
            lastObservedSessionId = state.currentSession?.id
            input = state.savedDraft(for: state.currentSession?.id)
            consumePendingDeepLink()
        }
        .onDisappear {
            if speech.isRecording || speech.isTranscribing || isStartingVoiceInput {
                cancelActiveVoiceInput(restoreDraft: false)
            }
        }
        .onChange(of: state.currentSession?.id) { newSid in
            syncListCallbacks()
            let prevSid = lastObservedSessionId
            lastObservedSessionId = newSid
            let hadActiveVoice = speech.isRecording || speech.isTranscribing || isStartingVoiceInput || pendingAutoSendAfterVoice
            cancelActiveVoiceInput(restoreDraft: false)
            editingItem = nil
            editingPaths = []
            showChatSearch = false
            mentionHits = []
            isSearchingMentions = false
            activeMentionQuery = nil
            // 仅在真正由当前新对话首轮落库升格为正式会话时，才保留用户正在输入的续聊草稿；
            // 从新对话点击打开历史会话时严禁把新对话草稿带入并污染历史会话！
            let isDraftPromotion = (prevSid == nil && newSid != nil && state.consumePromotedSessionId(matching: newSid))
            let saved = state.savedDraft(for: newSid)
            if isDraftPromotion && !hadActiveVoice && saved.isEmpty && !input.isEmpty {
                state.saveDraft(input, for: newSid)
                state.saveDraft("", for: nil)
            } else {
                input = saved
            }
        }
        .onChange(of: state.newSessionDraftResetSeq) { _ in
            cancelActiveVoiceInput(restoreDraft: false)
            editingItem = nil
            editingPaths = []
            showChatSearch = false
            mentionHits = []
            isSearchingMentions = false
            activeMentionQuery = nil
            input = ""
        }
        .onChange(of: state.draftSessionKey) { _ in
            let hadActiveVoice = speech.isRecording || speech.isTranscribing || isStartingVoiceInput || pendingAutoSendAfterVoice
            let hadEditing = (editingItem != nil)
            if hadActiveVoice {
                cancelActiveVoiceInput(restoreDraft: false)
            }
            if hadEditing {
                editingItem = nil
                editingPaths = []
            }
            // 覆盖侧栏“发起新对话”或删除当前会话等 currentSession?.id 为 nil -> nil 场景，同时不误擦 DeepLink .newChat 预填的 prompt
            if hadActiveVoice || hadEditing {
                input = state.savedDraft(for: state.currentSession?.id)
            }
        }
        .onChange(of: state.currentInstanceId) { _ in
            cancelActiveVoiceInput(restoreDraft: false)
            editingItem = nil
            editingPaths = []
        }
        .onChange(of: input) { newVal in
            scheduleMentionSearch(for: newVal)
            // 用户手动删空输入框时同步清理已持久化草稿，杜绝下次切回/重开时“复活”
            if editingItem == nil && !speech.isRecording && !speech.isTranscribing && !isStartingVoiceInput,
               newVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !state.savedDraft(for: state.currentSession?.id).isEmpty {
                state.saveDraft("", for: state.currentSession?.id)
            }
        }
        .onChange(of: router.pending) { _ in
            consumePendingDeepLink()
        }
        .onChange(of: speech.errorMessage) { err in
            if let err, !err.isEmpty {
                pendingAutoSendAfterVoice = false
                state.showToast(err)
            }
        }
        .onReceive(RealtimeVoiceManager.shared.$expandRequestSeq.dropFirst()) { _ in
            guard RealtimeVoiceManager.shared.isCallOngoing else { return }
            presentLiveVoice(resumeExisting: true)
        }
        .confirmationDialog("消息", isPresented: Binding(
            get: { assistantMenu != nil },
            set: { if !$0 { assistantMenu = nil } }
        ), titleVisibility: .hidden) {
            if let item = assistantMenu {
                Button("复制全文") {
                    if case .assistant(let x) = item.kind {
                        UIPasteboard.general.string = x
                        state.showToast("已复制")
                    }
                }
                Button(speech.speakingItemId == item.id ? "停止朗读" : "朗读这段") {
                    if RealtimeVoiceManager.shared.isCallOngoing {
                        state.showToast("实时语音通话进行中，请先挂断后再使用朗读")
                        return
                    }
                    if case .assistant(let x) = item.kind {
                        speech.toggleSpeak(text: x, itemId: item.id)
                    }
                }
                if let s = state.currentSession {
                    Button("导出本会话 Markdown") {
                        Task {
                            exportFileURL = await state.exportSession(s, format: "md")
                        }
                    }
                }
                Button("重试") {
                    let it = item
                    Task { inputFocused = false; await state.retry(itemId: it.id) }
                }
                Button("从此处删除", role: .destructive) {
                    let it = item
                    Task { await state.deleteFrom(itemId: it.id) }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .alert(
            "停止运行中的任务？",
            isPresented: Binding(
                get: { confirmStopBannerTask != nil },
                set: { if !$0 { confirmStopBannerTask = nil } }
            ),
            presenting: confirmStopBannerTask
        ) { rt in
            Button("停止任务", role: .destructive) {
                Task { await state.stop(taskId: rt.taskId) }
            }
            Button("继续运行", role: .cancel) {}
        } message: { rt in
            let title = rt.title.trimmingCharacters(in: .whitespacesAndNewlines)
            Text("将立即中断「\(title.isEmpty ? "当前任务" : title)」，确认要停止吗？")
        }
        .sheet(isPresented: $showRunningList) { runningSheet }
        .sheet(isPresented: $showModelPicker) { modelSheet }
        .sheet(isPresented: $showResumeModelPicker) { resumeModelSheet }
        .sheet(isPresented: $showResumeAccountPicker) { resumeAccountSheet }
        .sheet(isPresented: $showAccountsManager) {
            AccountsSheet(dismissOnSwitch: true)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showTransferSheet) {
            DraftTransferSheet(draftText: input) { target, replace in
                cancelActiveVoiceInput(restoreDraft: false)
                let textToMove = input
                input = ""
                Task {
                    await state.transferDraft(text: textToMove, to: target, replace: replace)
                    input = state.savedDraft(for: target.id)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { exportFileURL != nil },
            set: { if !$0 { exportFileURL = nil } }
        )) {
            if let url = exportFileURL {
                ActivityShareSheet(items: [url])
            }
        }
        .sheet(item: $chatToolSheet) { sheet in
            switch sheet {
            case .fileBrowser:
                FileBrowserSheet(onMentionPath: { path in
                    appendMentionPath(path)
                })
                .environmentObject(state)
            case .terminal:
                TerminalSheet(onSendOutputToChat: { snippet in
                    input = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? snippet
                        : input + "\n\n" + snippet
                })
                .environmentObject(state)
            case .sessionUsage:
                SessionUsageSheet()
                    .environmentObject(state)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .shareCard:
                ChatShareCardSheet()
                    .environmentObject(state)
            case .toolDetail(let payload):
                ToolDetailSheet(payload: payload)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        // 将 .fullScreenCover 隔离在独立底层锚点上，彻底避免与上方 8 个 .sheet / .confirmationDialog 争抢同一 UIViewController 呈现链
        .background {
            Color.clear
                .fullScreenCover(item: $activeCover) { cover in
                    switch cover {
                    case .camera:
                        CameraPicker(image: $capturedImage)
                            .ignoresSafeArea()
                    case .liveVoice(let req):
                        LiveVoiceOverlayView(
                            sessionContext: req.context,
                            resumeExistingCall: req.resumeExisting
                        )
                            .environmentObject(state)
                    case .attachmentPreview(let initialId):
                        AttachmentImagePreviewCover(
                            initialAttachmentId: initialId,
                            onDismiss: { activeCover = nil }
                        )
                        .environmentObject(state)
                    }
                }
        }
        .onChange(of: capturedImage) { img in
            guard let img else { return }
            capturedImage = nil
            isImportingFiles = true
            let name = "photo_\(Int(Date().timeIntervalSince1970)).jpg"
            Task {
                defer { isImportingFiles = false }
                let norm = await Task.detached(priority: .userInitiated) {
                    let raw = img.jpegData(compressionQuality: 0.88) ?? Data()
                    return FileImportHelper.normalizedImageData(raw, fileName: name)
                }.value
                if !norm.data.isEmpty {
                    state.attachments.append(.init(name: norm.name, data: norm.data, isImage: true))
                } else {
                    state.showToast("处理拍摄照片失败")
                }
            }
        }
        .photosPicker(isPresented: $showPhotoPicker,
                      selection: $photoItems,
                      maxSelectionCount: 9,
                      matching: .images,
                      photoLibrary: .shared())
        .onChange(of: photoItems) { items in
            guard !items.isEmpty else { return }
            let picked = items
            photoItems = []
            isImportingFiles = true
            Task {
                defer { isImportingFiles = false }
                var added = 0
                var failed = 0
                let ts = Int(Date().timeIntervalSince1970)
                for (offset, item) in picked.enumerated() {
                    if let raw = try? await item.loadTransferable(type: Data.self), !raw.isEmpty {
                        let baseName = "photo_\(ts)_\(offset).jpg"
                        let norm = await Task.detached(priority: .userInitiated) {
                            FileImportHelper.normalizedImageData(raw, fileName: baseName)
                        }.value
                        if !norm.data.isEmpty {
                            state.attachments.append(.init(name: norm.name, data: norm.data, isImage: true))
                            added += 1
                        } else {
                            failed += 1
                        }
                    } else {
                        failed += 1
                    }
                }
                if failed > 0 {
                    state.showToast(added > 0
                        ? "已添加 \(added) 张照片，\(failed) 张读取失败"
                        : "照片读取失败，请确认照片已从 iCloud 下载")
                }
            }
        }
    }

    private func presentFilePicker() {
        NativeDocumentPicker.shared.present(allowsMultipleSelection: false) { urls in
            importPickedURLs(urls, moveIfInTemporaryInbox: true)
        }
    }

    private func importPickedURLs(_ urls: [URL], moveIfInTemporaryInbox: Bool) {
        guard !urls.isEmpty else { return }
        isImportingFiles = true
        Task {
            defer { isImportingFiles = false }
            let (imported, errors) = await Task.detached(priority: .userInitiated) {
                FileImportHelper.importFiles(from: urls, moveIfInTemporaryInbox: moveIfInTemporaryInbox)
            }.value
            for item in imported {
                state.attachments.append(
                    AppState.Attachment(
                        name: item.name,
                        data: item.data,
                        isImage: item.isImage,
                        fileURL: item.fileURL,
                        fileSize: item.fileSize
                    )
                )
            }
            if !errors.isEmpty {
                if imported.isEmpty {
                    state.showToast(errors[0])
                } else {
                    state.showToast("已添加 \(imported.count) 个文件，\(errors.count) 个失败：\(errors[0])")
                }
            } else if imported.count == 1 {
                state.showToast("已添加 \(imported[0].name)")
            } else if imported.count > 1 {
                state.showToast("已添加 \(imported.count) 个文件")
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

    private func openChatSubpage(_ page: FullScreenSubpage) {
        let performOpen: @MainActor () -> Void = {
            if speech.isRecording || speech.isTranscribing || isStartingVoiceInput {
                cancelActiveVoiceInput(restoreDraft: true)
            }
            dismissKeyboard()
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                chatSubpage = page
            }
        }
        if let target = sensitiveTarget(for: page) {
            SpeakerVerificationManager.shared.requestSensitiveAccess(target: target, onAuthorized: performOpen)
        } else {
            performOpen()
        }
    }

    private func closeChatSubpageImmediate() {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            chatSettingsNested = false
            chatSubpage = nil
        }
    }

    private func toggleSidebarOrDrawer(isTwoColumn: Bool) {
        dismissKeyboard()
        if editingItem == nil {
            let isVoiceActive = speech.isRecording || speech.isTranscribing || isStartingVoiceInput
            state.saveDraft(isVoiceActive ? draftBeforeVoice : input, for: state.currentSession?.id)
        }
        if isTwoColumn {
            isSidebarVisible.toggle()
        } else {
            drawerOpenSeq &+= 1
        }
    }

    private func toggleChatSearchAction() {
        dismissKeyboard()
        withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) {
            showChatSearch.toggle()
        }
    }

    private func startNewChatAction() {
        dismissKeyboard()
        let wasVoice = speech.isRecording || speech.isTranscribing || isStartingVoiceInput
        let wasEditing = (editingItem != nil)
        cancelActiveVoiceInput(restoreDraft: wasVoice)
        // 仅保留具名历史会话的草稿；主动点「发起新对话」总是得到干净的空白输入框
        if !wasEditing, let curSid = state.currentSession?.id {
            state.saveDraft(input, for: curSid)
        }
        state.newSession(clearDraft: true)
        input = ""
        editingItem = nil
        editingPaths = []
        inputFocused = false
    }

    /// 统一且防丢弃的实时语音入口路由：
    /// 1) 清理键盘/侧边栏/弹层并避免与 UIKit 退场动画冲突；
    /// 2) 显式绑定目标历史会话 ID / conversationId / 标题；
    /// 3) 每次生成唯一 UUID 请求体，杜绝 activeCover 卡死在旧值导致点击无响应。
    private func presentLiveVoice(
        for targetSession: Session? = nil,
        fromMenu: Bool = false,
        resumeExisting: Bool = false
    ) {
        pendingLiveVoiceTask?.cancel()
        if speech.isRecording || speech.isTranscribing || isStartingVoiceInput {
            cancelActiveVoiceInput(restoreDraft: true)
        } else {
            cancelActiveVoiceInput(restoreDraft: false)
        }
        dismissKeyboard()

        let lv = RealtimeVoiceManager.shared
        // 判断本次是“恢复正在进行的最小化通话”还是“开启新会话/切换会话通话”
        let shouldResumeExisting: Bool = {
            if resumeExisting && lv.isCallOngoing { return true }
            if targetSession == nil && lv.isCallOngoing && lv.isMinimized { return true }
            if let s = targetSession, lv.isCallOngoing, lv.boundSessionId == s.id { return true }
            return false
        }()

        let hadDrawer = !shouldResumeExisting && showDrawer
        let hadModalOverlay = fromMenu
            || (!shouldResumeExisting && chatSubpage != nil)
            || (chatToolSheet != nil)
            || showRunningList
            || showModelPicker
            || showResumeModelPicker
            || showResumeAccountPicker
            || showAccountsManager
            || showTransferSheet
            || (assistantMenu != nil)
            || (activeCover != nil)

        // 恢复最小化通话时不关闭侧边栏与侧滑子页，再次收起可无缝回到用户刚才浏览的历史列表或设置页
        if !shouldResumeExisting {
            if showDrawer {
                showDrawer = false
            }
            if chatSubpage != nil { closeChatSubpageImmediate() }
        }
        if chatToolSheet != nil { chatToolSheet = nil }
        if showRunningList { showRunningList = false }
        if showModelPicker { showModelPicker = false }
        if showResumeModelPicker { showResumeModelPicker = false }
        if showResumeAccountPicker { showResumeAccountPicker = false }
        if showAccountsManager { showAccountsManager = false }
        if showTransferSheet { showTransferSheet = false }
        if assistantMenu != nil { assistantMenu = nil }
        if activeCover != nil { activeCover = nil }

        let fallbackSession = targetSession ?? state.currentSession
        let fallbackContext = LiveVoiceSessionContext(
            sessionId: shouldResumeExisting ? (lv.boundSessionId ?? fallbackSession?.id) : fallbackSession?.id,
            conversationId: shouldResumeExisting
                ? (lv.boundConversationId ?? state.conversationId ?? fallbackSession?.conversationId)
                : (targetSession?.conversationId ?? state.conversationId ?? fallbackSession?.conversationId),
            sessionTitle: shouldResumeExisting
                ? (lv.boundSessionTitle ?? fallbackSession.map { state.title(of: $0) })
                : fallbackSession.map { state.title(of: $0) }
        )

        pendingLiveVoiceTask = Task { @MainActor in
            if !shouldResumeExisting, let s = targetSession, state.currentSession?.id != s.id || state.items.isEmpty {
                Task { await state.open(s) }
            }
            if hadDrawer || hadModalOverlay {
                try? await Task.sleep(nanoseconds: fromMenu ? 260_000_000 : 220_000_000)
            }
            await Self.waitUntilPresentationReady(maxWaitMs: 900)
            guard !Task.isCancelled else { return }

            let activeSession = targetSession ?? state.currentSession
            let ctx: LiveVoiceSessionContext
            if shouldResumeExisting {
                ctx = fallbackContext
            } else {
                ctx = LiveVoiceSessionContext(
                    sessionId: activeSession?.id ?? fallbackContext.sessionId,
                    conversationId: {
                        if let c = state.conversationId, !c.isEmpty { return c }
                        if let c = activeSession?.conversationId, !c.isEmpty { return c }
                        return fallbackContext.conversationId
                    }(),
                    sessionTitle: activeSession.map { state.title(of: $0) } ?? fallbackContext.sessionTitle
                )
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            activeCover = .liveVoice(LiveVoiceLaunchRequest(context: ctx, resumeExisting: shouldResumeExisting))
        }
    }

    @MainActor
    private static func waitUntilPresentationReady(maxWaitMs: Int = 900) async {
        let deadline = Date().addingTimeInterval(Double(max(120, maxWaitMs)) / 1000.0)
        while Date() < deadline {
            guard !Task.isCancelled else { return }
            if !hasActiveBlockingPresentation() {
                return
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
    }

    @MainActor
    private static func hasActiveBlockingPresentation() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow && $0.windowLevel == .normal })
            ?? scenes.first(where: { $0.activationState == .foregroundActive })?
                .windows.first(where: { $0.windowLevel == .normal })
        guard var vc = keyWindow?.rootViewController else { return false }
        while let presented = vc.presentedViewController {
            if presented.isBeingDismissed || presented.isBeingPresented {
                return true
            }
            vc = presented
        }
        return vc !== keyWindow?.rootViewController
    }

    // MARK: - DeepLink 分发

    private func consumePendingDeepLink() {
        guard state.isLoggedIn, let route = router.consume() else { return }
        pendingLiveVoiceTask?.cancel()
        if case .liveVoice = activeCover {
            switch route {
            case .voice, .voiceSettings:
                RealtimeVoiceManager.shared.stopSession(force: true)
            default:
                // 点击通知/小组件跳转会话时自动最小化为悬浮通话按钮，避免误挂断进行中的语音通话
                if RealtimeVoiceManager.shared.isCallOngoing {
                    RealtimeVoiceManager.shared.minimizeToFloating()
                } else {
                    RealtimeVoiceManager.shared.stopSession(force: true)
                }
            }
            activeCover = nil
        }
        showDrawer = false
        switch route {
        case .open:
            if state.currentSession == nil {
                Task { await state.resumeActiveRunningSessionIfNeeded() }
            }
        case .session(let sid):
            cancelActiveVoiceInput(restoreDraft: false)
            Task { await state.openSessionById(sid) }
        case .newChat(let prompt, let autoSend):
            let wasVoice = speech.isRecording || speech.isTranscribing || isStartingVoiceInput
            let wasEditing = (editingItem != nil)
            cancelActiveVoiceInput(restoreDraft: wasVoice)
            if !wasEditing, let curSid = state.currentSession?.id {
                state.saveDraft(input, for: curSid)
            }
            let hasPrefill = (prompt?.isEmpty == false) && !autoSend
            state.newSession(clearDraft: !hasPrefill)
            editingItem = nil
            editingPaths = []
            if let p = prompt, !p.isEmpty {
                if autoSend {
                    input = ""
                    state.draft = p
                    Task { await state.send() }
                } else {
                    input = p
                    inputFocused = true
                }
            } else {
                input = ""
                inputFocused = true
            }
        case .voice:
            startVoiceInput()
        case .voiceSettings:
            openChatSubpage(.voice)
        case .jobs:
            openChatSubpage(.jobs)
        case .skills:
            openChatSubpage(.skills)
        case .mcp:
            openChatSubpage(.mcp)
        case .env:
            openChatSubpage(.env)
        case .memory:
            openChatSubpage(.memory)
        case .quota:
            openChatSubpage(.usage)
        case .music:
            openChatSubpage(.music)
        case .importFile(let fileURL):
            importPickedURLs([fileURL], moveIfInTemporaryInbox: false)
        }
    }

    // MARK: - 顶栏 + 悬浮运行条

    private var activeBannerTask: RunningTask? {
        state.currentRunningTask ?? state.mergedRunning.first
    }

    private func activeTaskBar(_ rt: RunningTask) -> some View {
        let isHere = state.currentRunningTask?.taskId == rt.taskId
        let extraCount = max(0, rt.subagentCount + max(0, state.runningCount - 1))

        let infoContent = HStack(spacing: 8) {
            ProgressView()
                .scaleEffect(0.68)
                .tint(appearance.accent)
                .frame(width: 14, height: 14)

            HStack(spacing: 6) {
                Text(isHere ? "当前运行中" : (rt.title.isEmpty ? "后台运行中" : rt.title))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(AgyTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(isHere ? 1 : 0)
                if let tool = rt.latestTool, !tool.isEmpty {
                    Text(ToolDescribe.title(tool))
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(AgyTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(AgyTheme.surfacePill, in: Capsule())
                        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.5))
                        .frame(maxWidth: 112, alignment: .leading)
                }
                if extraCount > 0 {
                    Text("+\(extraCount)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(appearance.onAccent)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(appearance.accent, in: Capsule())
                }
            }

            Spacer(minLength: 4)

            Text(rt.startedAt, style: .timer)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(AgyTheme.textSecondary)
                .monospacedDigit()
                .fixedSize(horizontal: true, vertical: false)

            if !isHere {
                HStack(spacing: 2) {
                    Text("查看")
                        .font(.system(size: 11.5, weight: .semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(appearance.accent)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 4.5)
                .background(appearance.accent.opacity(0.13), in: Capsule())
            }
        }
        .contentShape(Rectangle())

        return HStack(spacing: 8) {
            if isHere {
                infoContent
            } else {
                Button {
                    jumpToRunning(rt)
                } label: {
                    infoContent
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看运行中的任务")
            }

            Rectangle()
                .fill(AgyTheme.hairline)
                .frame(width: 0.7, height: 18)
                .padding(.horizontal, 2)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                confirmStopBannerTask = rt
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(AgyTheme.crimson)
                    .frame(width: 28, height: 28)
                    .background(AgyTheme.crimson.opacity(0.13), in: Circle())
                    .overlay(Circle().stroke(AgyTheme.crimson.opacity(0.32), lineWidth: 0.7))
                    .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("停止运行中的任务")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7.5)
        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AgyTheme.hairline, lineWidth: 0.75)
        )
        .padding(.horizontal, 14)
        .padding(.top, 2)
        .padding(.bottom, 7)
    }

    private func header(isTwoColumn: Bool) -> some View {
        HStack(spacing: 8) {
            // 左侧：统一 36pt 圆形质感按钮（与模型胶囊、右侧工具胶囊保持同一视觉高度与细线轮廓）
            Button {
                toggleSidebarOrDrawer(isTwoColumn: isTwoColumn)
            } label: {
                let sidebarActive = isTwoColumn && isSidebarVisible
                Image(systemName: isTwoColumn ? "sidebar.left" : "line.3.horizontal")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(sidebarActive ? appearance.accent : AgyTheme.textPrimary)
                    .frame(width: 36, height: 36)
                    .background(
                        sidebarActive ? appearance.accent.opacity(0.12) : AgyTheme.surface,
                        in: Circle()
                    )
                    .overlay(
                        Circle().stroke(
                            sidebarActive ? appearance.accent.opacity(0.32) : AgyTheme.hairline,
                            lineWidth: 0.75
                        )
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .fixedSize()
            .layoutPriority(2)
            .accessibilityLabel(isTwoColumn ? (isSidebarVisible ? "收起侧栏" : "展开侧栏") : "打开侧栏")

            // 中央：等高 36pt 模型选择胶囊，自动居中并在窄屏/运行态下优雅收缩，绝不挤压右侧工具与运行徽章
            HStack {
                Spacer(minLength: 0)
                Button { showModelPicker = true } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(state.isCurrentTaskRunning ? appearance.accent : AgyTheme.mint)
                            .frame(width: 6.5, height: 6.5)
                            .fixedSize()

                        Text(state.currentModelName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(AgyTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.86)
                            .allowsTightening(true)

                        if state.agentMode == "plan" {
                            Text("Plan")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(appearance.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(appearance.accent.opacity(0.14), in: Capsule())
                                .fixedSize()
                        }
                        if let eff = state.effortDisplayBadge {
                            Text(eff)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(AgyTheme.surfacePill, in: Capsule())
                                .fixedSize()
                        }

                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(AgyTheme.textTertiary)
                            .fixedSize()
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(AgyTheme.surface, in: Capsule())
                    .overlay(
                        Capsule().stroke(AgyTheme.hairline, lineWidth: 0.75)
                    )
                }
                .buttonStyle(PressableButtonStyle())
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .layoutPriority(0)

            // 右侧：仅在多任务并行时显示运行计数胶囊 + 统一 36pt 工具组合胶囊（更多 | 新对话），高优先级锁宽防挤压截断
            HStack(spacing: 7) {
                if state.runningCount > 1 {
                    Button {
                        showRunningList = true
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(appearance.accent)
                                .frame(width: 6.5, height: 6.5)
                            Text("\(state.runningCount)")
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(appearance.accent)
                                .fixedSize()
                        }
                        .padding(.horizontal, 10)
                        .frame(minWidth: 42, minHeight: 36, maxHeight: 36)
                        .background(appearance.accent.opacity(0.12), in: Capsule())
                        .overlay(Capsule().stroke(appearance.accent.opacity(0.32), lineWidth: 0.75))
                    }
                    .buttonStyle(PressableButtonStyle())
                    .fixedSize()
                    .accessibilityLabel("查看运行中任务")
                }

                HStack(spacing: 0) {
                    Menu {
                        Button {
                            toggleChatSearchAction()
                        } label: {
                            Label(showChatSearch ? "关闭会话搜索" : "搜索本会话", systemImage: "magnifyingglass")
                        }

                        Button {
                            dismissKeyboard()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                chatToolSheet = .fileBrowser
                            }
                        } label: {
                            Label("VPS 文件浏览器", systemImage: "folder")
                        }

                        Button {
                            dismissKeyboard()
                            SpeakerVerificationManager.shared.requestSensitiveAccess(target: .terminal) {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                    chatToolSheet = .terminal
                                }
                            }
                        } label: {
                            Label("VPS 远程终端", systemImage: "terminal")
                        }

                        Divider()

                        Button {
                            dismissKeyboard()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                chatToolSheet = .sessionUsage
                            }
                        } label: {
                            Label("本会话统计", systemImage: "chart.bar.xaxis")
                        }

                        Button {
                            dismissKeyboard()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                chatToolSheet = .shareCard
                            }
                        } label: {
                            Label("生成分享长图", systemImage: "photo.on.rectangle.angled")
                        }

                        if let s = state.currentSession {
                            Button {
                                Task {
                                    exportFileURL = await state.exportSession(s, format: "md")
                                }
                            } label: {
                                Label("导出 Markdown", systemImage: "square.and.arrow.up")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(AgyTheme.textPrimary)
                            .frame(width: 34, height: 36)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("更多工具")

                    Rectangle()
                        .fill(AgyTheme.hairline)
                        .frame(width: 0.7, height: 15)

                    Button {
                        startNewChatAction()
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(AgyTheme.textPrimary)
                            .frame(width: 34, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("发起新对话")
                }
                .background(AgyTheme.surface, in: Capsule())
                .overlay(
                    Capsule().stroke(AgyTheme.hairline, lineWidth: 0.75)
                )
                .fixedSize()
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(AgyTheme.canvas)
    }

    private func openEditor(for item: ChatItem) {
        guard !state.isRunning else {
            state.showToast("请先等当前任务结束或停止")
            return
        }
        cancelActiveVoiceInput(restoreDraft: false)
        let raw: String
        if case .user(let t, _, _) = item.kind { raw = item.rawText ?? t } else { raw = item.rawText ?? "" }
        if case .user(_, _, let paths) = item.kind { editingPaths = paths } else { editingPaths = [] }
        input = raw
        editingItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { inputFocused = true }
    }

    private func cancelEditing(clearDraft: Bool = true) {
        cancelActiveVoiceInput(restoreDraft: false)
        editingItem = nil
        editingPaths = []
        if clearDraft { input = "" }
        inputFocused = false
    }

    private func editBannerText(_ item: ChatItem) -> String {
        let raw: String
        if case .user(let t, _, _) = item.kind { raw = item.rawText ?? t } else { raw = item.rawText ?? "" }
        let one = raw.replacingOccurrences(of: "\n", with: " ")
        let short = one.count > 24 ? String(one.prefix(24)) + "…" : one
        return "编辑中：\(short)"
    }

    // MARK: - 消息列表回调（正文列表已独立隔离至 ChatMessageListSection，打字时零重算）

    private var rowActions: MessageActions {
        MessageActions(
            edit: { openEditor(for: $0) },
            retry: { it in
                Task {
                    inputFocused = false
                    await state.retry(itemId: it.id)
                }
            },
            deleteFrom: { it in
                Task { await state.deleteFrom(itemId: it.id) }
            },
            speak: { it, text in
                if RealtimeVoiceManager.shared.isCallOngoing {
                    state.showToast("实时语音通话进行中，请先挂断后再使用朗读")
                    return
                }
                speech.toggleSpeak(text: text, itemId: it.id)
            },
            resumeContinue: {
                inputFocused = false
                Task { await state.resumeInterruptedSession() }
            },
            resumeSwitchModel: {
                inputFocused = false
                showResumeModelPicker = true
            },
            resumeSwitchAccount: {
                inputFocused = false
                showResumeAccountPicker = true
            },
            inspectTool: { payload in
                dismissKeyboard()
                chatToolSheet = .toolDetail(payload)
            }
        )
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
        inputFocused = false
    }

    // MARK: - 撤回草稿转移条

    private var undoTransferBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(appearance.accent)
            Text("草稿已转移到此会话")
                .font(.system(size: 12.5))
            Spacer()
            Button("撤回") {
                if let restored = state.undoLastDraftTransfer() {
                    input = restored
                }
            }
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(appearance.accent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(appearance.accent.opacity(0.09))
    }

    // MARK: - 输入栏（支持原生语音波形 + 草稿转移 + 下滑收键盘）

    /// 统一取消/清理进行中的语音录音与云端/端侧收尾转录，杜绝跨会话错发与复活旧编辑草稿
    private func cancelActiveVoiceInput(restoreDraft: Bool = false) {
        voiceStartTask?.cancel()
        voiceStartTask = nil
        isStartingVoiceInput = false
        voiceSessionToken = UUID()
        pendingAutoSendAfterVoice = false
        if speech.isRecording || speech.isTranscribing {
            speech.cancelRecording()
        }
        if restoreDraft {
            input = draftBeforeVoice
        }
        draftBeforeVoice = ""
    }

    private func startVoiceInput() {
        guard !isStartingVoiceInput, !speech.isRecording, !speech.isTranscribing else { return }
        if RealtimeVoiceManager.shared.isCallOngoing {
            state.showToast("实时语音通话进行中，请先挂断后再使用语音输入")
            return
        }
        dismissKeyboard()
        isStartingVoiceInput = true
        pendingAutoSendAfterVoice = false
        draftBeforeVoice = input
        let token = UUID()
        voiceSessionToken = token
        voiceStartTask?.cancel()
        voiceStartTask = Task { @MainActor in
            defer {
                if voiceSessionToken == token {
                    isStartingVoiceInput = false
                }
            }
            await speech.startRecording(
                onUpdate: { partial in
                    guard voiceSessionToken == token else { return }
                    if draftBeforeVoice.isEmpty {
                        input = partial
                    } else {
                        input = draftBeforeVoice + (draftBeforeVoice.hasSuffix(" ") ? "" : " ") + partial
                    }
                },
                onFinish: { finalText in
                    guard voiceSessionToken == token else { return }
                    let cleanFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let shouldAutoSend = pendingAutoSendAfterVoice
                    pendingAutoSendAfterVoice = false
                    if !cleanFinal.isEmpty {
                        if draftBeforeVoice.isEmpty {
                            input = cleanFinal
                        } else {
                            input = draftBeforeVoice + (draftBeforeVoice.hasSuffix(" ") ? "" : " ") + cleanFinal
                        }
                        draftBeforeVoice = ""
                        if shouldAutoSend && !state.isUploadingAttachments {
                            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty || !state.attachments.isEmpty {
                                submitComposerInput(preferSteer: state.isCurrentTaskRunning, steerSource: "ios_voice")
                            }
                        }
                    } else {
                        // 空转写安全保护：恢复录音前原草稿，绝不误把旧草稿自动发出去
                        input = draftBeforeVoice
                        draftBeforeVoice = ""
                        if shouldAutoSend && (speech.errorMessage ?? "").isEmpty {
                            state.showToast("未识别到语音内容，已保留原草稿")
                        }
                    }
                }
            )
            if voiceSessionToken != token || Task.isCancelled {
                if speech.isRecording || speech.isTranscribing {
                    speech.cancelRecording()
                }
                return
            }
            if !speech.isRecording && !speech.isTranscribing {
                pendingAutoSendAfterVoice = false
                draftBeforeVoice = ""
            }
        }
    }

    private func submitComposerInput(preferSteer: Bool = false, steerSource: String = "ios_chat") {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let empty = trimmed.isEmpty && state.attachments.isEmpty
        if empty && !state.isCurrentTaskRunning { return }
        inputFocused = false
        Task {
            if state.isCurrentTaskRunning && empty {
                await state.stop()
            } else if let editing = editingItem {
                editingItem = nil
                state.draft = ""
                input = ""
                let keep = editingPaths
                editingPaths = []
                await state.editAndResend(itemId: editing.id, newText: trimmed, keepPaths: keep)
            } else {
                let textToSend = input
                state.draft = textToSend
                input = ""
                let sent = await state.send(steer: preferSteer, steerSource: steerSource)
                if !sent && input.isEmpty {
                    input = textToSend
                }
            }
        }
    }

    // MARK: - 斜杠指令面板（参考 OpenMinis SlashCommandPicker：内置命令 + 已装技能 + 已启用 MCP）

    private struct SlashMenuItem: Identifiable {
        let id: String
        let trigger: String
        let title: String
        let subtitle: String
        let icon: String
        let tag: String?
        let tagColor: Color
        let run: () -> Void
    }

    private var activeSlashQuery: String? {
        guard editingItem == nil else { return nil }
        guard input.hasPrefix("/"), !input.contains("\n") else { return nil }
        let after = String(input.dropFirst())
        guard !after.contains(" ") else { return nil }
        return after.lowercased()
    }

    private var slashMenuItems: [SlashMenuItem] {
        guard let q = activeSlashQuery else { return [] }
        let liveConfigured = RealtimeVoiceManager.shared.isConfigured
        let liveModelLabel = RealtimeVoiceManager.shared.config.shortModelLabel
        var all: [SlashMenuItem] = [
            SlashMenuItem(
                id: "cmd-live",
                trigger: "/live",
                title: "实时语音对话 (Live)",
                subtitle: liveConfigured ? "当前模型：\(liveModelLabel) · 全双工自由打断" : "配置任意 Realtime 语音网关，边聊边调 Antigravity",
                icon: "waveform.and.mic",
                tag: liveConfigured ? "Live" : "去配置",
                tagColor: .cyan
            ) {
                input = ""
                presentLiveVoice()
            },
            SlashMenuItem(
                id: "cmd-files",
                trigger: "/files",
                title: "VPS 工作区文件浏览器",
                subtitle: "浏览、编辑、预览文件或一键 @引用到对话",
                icon: "folder.fill",
                tag: "工具",
                tagColor: .blue
            ) {
                input = ""
                dismissKeyboard()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    chatToolSheet = .fileBrowser
                }
            },
            SlashMenuItem(
                id: "cmd-terminal",
                trigger: "/terminal",
                title: "VPS 远程交互终端",
                subtitle: "执行 Bash 命令、保持目录并一键发给 AI 排查",
                icon: "terminal.fill",
                tag: "工具",
                tagColor: .green
            ) {
                input = ""
                dismissKeyboard()
                SpeakerVerificationManager.shared.requestSensitiveAccess(target: .terminal) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                        chatToolSheet = .terminal
                    }
                }
            },
            SlashMenuItem(
                id: "cmd-usage",
                trigger: "/usage",
                title: "本会话 Token 与工具统计",
                subtitle: "查看输入/输出/思考/缓存 Token 与工具耗时分解",
                icon: "chart.bar.xaxis",
                tag: "统计",
                tagColor: .teal
            ) {
                input = ""
                dismissKeyboard()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    chatToolSheet = .sessionUsage
                }
            },
            SlashMenuItem(
                id: "cmd-share",
                trigger: "/share",
                title: "生成对话分享长图",
                subtitle: "勾选任意问答回合渲染高清浅色/深色海报",
                icon: "photo.on.rectangle.angled",
                tag: "分享",
                tagColor: .purple
            ) {
                input = ""
                dismissKeyboard()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    chatToolSheet = .shareCard
                }
            },
            SlashMenuItem(
                id: "cmd-plan",
                trigger: "/plan",
                title: state.agentMode == "plan" ? "切回自动执行模式" : "切换为规划模式 (Plan)",
                subtitle: "让 Agent 先输出结构化方案与推理步骤",
                icon: "map",
                tag: state.agentMode == "plan" ? "已开启" : "模式",
                tagColor: .indigo
            ) {
                let next = state.agentMode == "plan" ? "auto" : "plan"
                state.setAgentMode(next)
                input = ""
                state.showToast(next == "plan" ? "已开启 Plan 规划模式" : "已切回 Auto 自动执行模式")
            },
            SlashMenuItem(
                id: "cmd-new",
                trigger: "/new",
                title: "发起新对话",
                subtitle: "清空当前上下文并开启新会话",
                icon: "square.and.pencil",
                tag: "会话",
                tagColor: .secondary
            ) {
                cancelActiveVoiceInput(restoreDraft: false)
                input = ""
                editingItem = nil
                editingPaths = []
                state.newSession()
            },
            SlashMenuItem(
                id: "cmd-goal",
                trigger: "/goal",
                title: "长程目标深入执行",
                subtitle: "插入 /goal 指令，让 Agent 持续推进直至达标",
                icon: "flag.checkered",
                tag: "CLI",
                tagColor: .green
            ) {
                input = "/goal "
                inputFocused = true
            },
            SlashMenuItem(
                id: "cmd-boost",
                trigger: "/boost",
                title: "多维深度思考与验证",
                subtitle: "插入 /boost 指令，启用严密方案推演与自检",
                icon: "bolt.fill",
                tag: "CLI",
                tagColor: .orange
            ) {
                input = "/boost "
                inputFocused = true
            },
            SlashMenuItem(
                id: "cmd-compact",
                trigger: "/compact",
                title: "压缩会话上下文",
                subtitle: "总结精简长对话历史，释放上下文窗口",
                icon: "arrow.down.right.and.arrow.up.left",
                tag: "CLI",
                tagColor: .secondary
            ) {
                input = "/compact"
                inputFocused = true
            }
        ]

        for sk in state.skills {
            all.append(SlashMenuItem(
                id: "skill-\(sk.name)",
                trigger: "/\(sk.name)",
                title: sk.name,
                subtitle: (sk.desc?.isEmpty == false) ? sk.desc! : "调用已安装技能 \(sk.name)",
                icon: "sparkles",
                tag: "技能",
                tagColor: .teal
            ) {
                input = "/\(sk.name) "
                inputFocused = true
            })
        }

        for srv in state.mcpServers where srv.enabled {
            all.append(SlashMenuItem(
                id: "mcp-\(srv.id)",
                trigger: "/\(srv.id)",
                title: srv.id,
                subtitle: srv.note?.isEmpty == false ? srv.note! : srv.summaryLine,
                icon: "network",
                tag: "MCP",
                tagColor: .blue
            ) {
                input = "请使用 MCP 服务器「\(srv.id)」"
                inputFocused = true
            })
        }

        guard !q.isEmpty else { return Array(all.prefix(24)) }
        return all.filter {
            $0.trigger.dropFirst().lowercased().contains(q)
            || $0.title.lowercased().contains(q)
            || $0.subtitle.lowercased().contains(q)
        }
    }

    @ViewBuilder
    private var slashCommandBar: some View {
        let items = slashMenuItems
        if !items.isEmpty {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        Button {
                            item.run()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(item.tagColor)
                                    .frame(width: 24, height: 24)
                                    .background(item.tagColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 6) {
                                        Text(item.trigger)
                                            .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.primary)
                                        Text(item.title)
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Text(item.subtitle)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                if let tag = item.tag {
                                    Text(tag)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(item.tagColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(item.tagColor.opacity(0.12), in: Capsule())
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if item.id != items.last?.id {
                            Divider().opacity(0.3).padding(.leading, 48)
                        }
                    }
                }
            }
            .frame(maxHeight: min(CGFloat(items.count) * 52, 224))
            .background(AgyTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AgyTheme.hairlineStrong, lineWidth: 0.8)
            )
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    // MARK: - @ 工作区文件提及补全（对标 OpenMinis MentionMenu，兼容中文紧接 @ 触发并避开邮箱地址）

    private func isEmailLikePrefix(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x2E || v == 0x5F || v == 0x2D || v == 0x2B
    }

    private func activeMentionToken(in text: String) -> String? {
        guard !text.hasPrefix("/") else { return nil }
        guard let lastAt = text.lastIndex(of: "@") else { return nil }
        if lastAt > text.startIndex {
            let prev = text[text.index(before: lastAt)]
            if isEmailLikePrefix(prev) { return nil }
        }
        let after = text[text.index(after: lastAt)...]
        if after.contains(where: { $0.isWhitespace || $0.isNewline }) { return nil }
        if after.count > 48 { return nil }
        return String(after)
    }

    private func scheduleMentionSearch(for text: String) {
        mentionDebounce?.cancel()
        guard let token = activeMentionToken(in: text) else {
            activeMentionQuery = nil
            isSearchingMentions = false
            if !mentionHits.isEmpty { mentionHits = [] }
            return
        }
        activeMentionQuery = token
        isSearchingMentions = true
        mentionDebounce = Task {
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled else { return }
            let hits = (try? await APIClient.shared.fsSearch(query: token)) ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if activeMentionToken(in: input) == token {
                    mentionHits = hits
                    isSearchingMentions = false
                }
            }
        }
    }

    private func applyMentionHit(_ hit: FSSearchHit) {
        if let lastAt = input.lastIndex(of: "@") {
            input = String(input[..<lastAt]) + hit.path + " "
        } else {
            appendMentionPath(hit.path)
        }
        mentionHits = []
        activeMentionQuery = nil
        isSearchingMentions = false
    }

    private func appendMentionPath(_ path: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        input = trimmed.isEmpty ? "\(path) " : "\(input) \(path) "
        inputFocused = true
    }

    @ViewBuilder
    private var fileMentionBar: some View {
        let visibleHits = Array(mentionHits.prefix(8))
        if activeMentionQuery != nil && (!visibleHits.isEmpty || isSearchingMentions || !(activeMentionQuery ?? "").isEmpty) {
            VStack(spacing: 0) {
                if !visibleHits.isEmpty {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(visibleHits) { hit in
                                let icon = MessageRow.fileIconInfo(for: hit.name)
                                Button {
                                    applyMentionHit(hit)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: icon.symbol)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(icon.color)
                                            .frame(width: 24, height: 24)
                                            .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(hit.name)
                                                .font(.system(size: 13.5, weight: .semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(hit.relPath)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }

                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if hit.id != visibleHits.last?.id {
                                    Divider().opacity(0.3).padding(.leading, 48)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: min(CGFloat(visibleHits.count) * 50, 220))
                } else if isSearchingMentions {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.72)
                        Text("正在检索工作区文件…")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text("未找到匹配「\(activeMentionQuery ?? "")」的文件")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("浏览目录") {
                            activeMentionQuery = nil
                            mentionHits = []
                            dismissKeyboard()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                                chatToolSheet = .fileBrowser
                            }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(appearance.accent)
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .background(AgyTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AgyTheme.hairlineStrong, lineWidth: 0.8)
            )
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func composer(readingMaxWidth: CGFloat) -> some View {
        let queuedKey = state.activeSessionKey
        let queuedPrompt = state.pendingPrompts[queuedKey]
        let hasSlash = input.hasPrefix("/") && !slashMenuItems.isEmpty
        let hasMention = activeMentionQuery != nil
        let accessorySignature = "\(hasSlash ? 1 : 0)-\(hasMention ? 1 : 0)-\(editingItem != nil ? 1 : 0)-\((queuedPrompt?.isEmpty == false) ? 1 : 0)-\(isImportingFiles || state.isUploadingAttachments ? 1 : 0)-\(state.attachments.count)"

        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                slashCommandBar
                fileMentionBar

                // 编辑态提示条
                if let editing = editingItem {
                    HStack(spacing: 8) {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .semibold))
                        Text(editBannerText(editing))
                            .font(.system(size: 12.5))
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Button { cancelEditing() } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .foregroundStyle(appearance.accent)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // 排队中的追加提示词（兼容新会话 draft-... 与已持久化会话）
                if let queued = queuedPrompt, !queued.isEmpty {
                    HStack(spacing: 7) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AgyTheme.emberCoral)
                        Text("排队中：\(queued)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(AgyTheme.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Button {
                            state.pendingPrompts.removeValue(forKey: queuedKey)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(AgyTheme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AgyTheme.emberWash)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(AgyTheme.emberEdge).frame(height: 0.6)
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // 导入 / 上传实时进度卡片（含百分比、速度、进度条与取消按钮）
                if isImportingFiles || state.isUploadingAttachments {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.74)
                            Text(state.uploadingStatusText ?? "正在读取所选文件…")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 6)
                            if state.isUploadingAttachments {
                                Text("\(Int((state.uploadingProgress * 100).rounded()))%")
                                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(appearance.accent)
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    state.cancelAttachmentUpload()
                                } label: {
                                    Text("取消")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 3.5)
                                        .background(Color(.tertiarySystemFill), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("取消上传附件")
                            }
                        }

                        if state.isUploadingAttachments {
                            ProgressView(value: min(1.0, max(0.0, state.uploadingProgress)))
                                .progressViewStyle(.linear)
                                .tint(appearance.accent)
                                .animation(.easeOut(duration: 0.12), value: state.uploadingProgress)

                            if let detail = state.uploadingDetailText, !detail.isEmpty {
                                Text(detail)
                                    .font(.system(size: 11, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(appearance.accent.opacity(0.07))
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .clipped()
            .animation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22), value: accessorySignature)

            // 附件预览（待发图片支持点击全屏缩放预览）
            if !state.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(state.attachments) { att in
                            ZStack(alignment: .topTrailing) {
                                if att.isImage, let img = ImageCache.shared.decoded(att.data) {
                                    Button {
                                        dismissKeyboard()
                                        activeCover = .attachmentPreview(att.id)
                                    } label: {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 58, height: 58)
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                                            )
                                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("预览待发送图片 \(att.name)")
                                } else {
                                    let icon = MessageRow.fileIconInfo(for: att.name)
                                    let sizeText = ByteCountFormatter.string(
                                        fromByteCount: Int64(max(0, att.fileSize)),
                                        countStyle: .file
                                    )
                                    HStack(spacing: 8) {
                                        Image(systemName: icon.symbol)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(icon.color)
                                            .frame(width: 30, height: 30)
                                            .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(att.name)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(sizeText)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 58)
                                    .frame(maxWidth: 196, alignment: .leading)
                                    .background(Color(.secondarySystemBackground))
                                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .stroke(Color.primary.opacity(0.08), lineWidth: 0.6)
                                    )
                                }
                                if !state.isUploadingAttachments {
                                    Button {
                                        state.removeAttachment(att)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 16))
                                            .foregroundStyle(.white, .black.opacity(0.62))
                                            .frame(width: 22, height: 22)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .offset(x: 6, y: -6)
                                    .accessibilityLabel("移除附件 \(att.name)")
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }

            let composerFontSize = max(15.0, min(20, appearance.bodySize))

            VStack(spacing: 4) {
                // 录音态与转录/收尾态统一保留实时转写或原草稿预览（避免状态切换时胶囊高度跳变），超长自动滚动至底部最新文字
                if (speech.isRecording || speech.isTranscribing) && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ViewThatFits(in: .vertical) {
                        Text(input)
                            .font(.system(size: composerFontSize))
                            .foregroundStyle(speech.isTranscribing ? Color.primary.opacity(0.78) : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)

                        ScrollViewReader { previewProxy in
                            ScrollView(.vertical, showsIndicators: true) {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(input)
                                        .font(.system(size: composerFontSize))
                                        .foregroundStyle(speech.isTranscribing ? Color.primary.opacity(0.78) : Color.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Color.clear
                                        .frame(height: 1)
                                        .id("voice-preview-bottom")
                                }
                            }
                            .frame(height: 96)
                            .onAppear {
                                previewProxy.scrollTo("voice-preview-bottom", anchor: .bottom)
                            }
                            .onChange(of: input) { _ in
                                withAnimation(.easeOut(duration: 0.12)) {
                                    previewProxy.scrollTo("voice-preview-bottom", anchor: .bottom)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 96)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .padding(.bottom, 2)
                }

                if speech.isRecording {
                    // Gemini 风格内联录音态：左 ✕ 取消 / 中极简跳动点阵波形 / 右宽松间距 (□ 停止编辑) + (↑ 立即/排队发送)
                    HStack(alignment: .center, spacing: 10) {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            cancelActiveVoiceInput(restoreDraft: true)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.68))
                                .frame(width: 40, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("取消语音输入")

                        VoiceWaveformDotsView()

                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            pendingAutoSendAfterVoice = false
                            _ = speech.stopRecording()
                        } label: {
                            Image(systemName: "square")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .frame(width: 40, height: 40)
                                .background(AgyTheme.surfacePill, in: Circle())
                                .overlay(Circle().stroke(AgyTheme.hairline, lineWidth: 0.7))
                                .contentShape(Circle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel(speech.isCustomSTTEnabled ? "停止录音并转为文字" : "停止录音并编辑文字")

                        Button {
                            if state.isUploadingAttachments { return }
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            pendingAutoSendAfterVoice = true
                            _ = speech.stopRecording()
                        } label: {
                            Group {
                                if state.isUploadingAttachments {
                                    ProgressView()
                                        .tint(appearance.onAccent)
                                        .scaleEffect(0.75)
                                } else {
                                    Image(systemName: state.isCurrentTaskRunning ? "bolt.fill" : "arrow.up")
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(state.isCurrentTaskRunning ? Color.white : appearance.onAccent)
                                }
                            }
                            .frame(width: 40, height: 40)
                            .background(
                                state.isUploadingAttachments
                                    ? appearance.accent.opacity(0.60)
                                    : (state.isCurrentTaskRunning ? AgyTheme.amber : appearance.accent),
                                in: Circle()
                            )
                            .contentShape(Circle())
                        }
                        .disabled(state.isUploadingAttachments)
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel(state.isCurrentTaskRunning ? "完成语音并中途插话继续" : "完成语音并立即发送")
                    }
                } else if speech.isTranscribing {
                    // 云端 STT 转录 / 系统听写尾音收尾内联态：清晰区分 □(仅转文字) 与 ↑(完成后发送/排队) 意图
                    HStack(alignment: .center, spacing: 10) {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            cancelActiveVoiceInput(restoreDraft: true)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.68))
                                .frame(width: 40, height: 42)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("取消语音转录")

                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.78)
                            Text(transcribingStatusText)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if pendingAutoSendAfterVoice {
                            Image(systemName: state.isCurrentTaskRunning ? "bolt.fill" : "arrow.up")
                                .font(.system(size: 16.5, weight: .bold))
                                .foregroundStyle((state.isCurrentTaskRunning ? Color.white : appearance.onAccent).opacity(0.90))
                                .frame(width: 42, height: 42)
                                .background((state.isCurrentTaskRunning ? Color.orange : appearance.accent).opacity(0.55), in: Circle())
                                .accessibilityLabel(state.isCurrentTaskRunning ? "转录完成后将中途插话继续" : "转录完成后将自动发送")
                        } else {
                            Image(systemName: "square.and.pencil")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 42, height: 42)
                                .background(Color(.tertiarySystemFill), in: Circle())
                                .accessibilityLabel("转录完成后将填入输入框编辑")
                        }
                    }
                } else {
                    // Gemini 风格宽松输入态：出现草稿转移键时动态收紧辅助键宽度释放输入空间，同时保持 🎤 与右侧圆形键清晰物理间距防误触
                    let showTransferButton = !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !state.sessions.isEmpty && editingItem == nil
                    HStack(alignment: .bottom, spacing: showTransferButton ? 5 : 8) {
                        Menu {
                            Button {
                                dismissKeyboard()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                    activeCover = .camera
                                }
                            } label: {
                                Label("拍照", systemImage: "camera")
                            }
                            Button {
                                dismissKeyboard()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                    showPhotoPicker = true
                                }
                            } label: {
                                Label("照片图库", systemImage: "photo.on.rectangle.angled")
                            }
                            Button {
                                dismissKeyboard()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                    presentFilePicker()
                                }
                            } label: {
                                Label("导入文件", systemImage: "doc.badge.plus")
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: showTransferButton ? 19.5 : 21, weight: .regular))
                                .foregroundStyle(.primary)
                                .frame(width: showTransferButton ? 32 : 38, height: 42)
                                .contentShape(Circle())
                        }
                        .disabled(state.isUploadingAttachments || isImportingFiles)
                        .accessibilityLabel("添加附件")

                        TextField("", text: $input, axis: .vertical)
                            .font(.system(size: composerFontSize))
                            .lineLimit(1...5)
                            .focused($inputFocused)
                            .padding(.vertical, 10)
                            .layoutPriority(1)
                            .overlay(alignment: .leading) {
                                if input.isEmpty {
                                    Text("询问 Antigravity")
                                        .font(.system(size: composerFontSize))
                                        .foregroundStyle(Color(.placeholderText))
                                        .allowsHitTesting(false)
                                }
                            }

                        // 转移草稿按钮（有文字且存在历史会话时显示，紧凑宽度确保输入框充裕视野）
                        if showTransferButton {
                            Button {
                                dismissKeyboard()
                                showTransferSheet = true
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 30, height: 42)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("转移草稿到其它会话")
                        }

                        // 语音输入键（长按可快捷切换识别语言或语音设置；防快速连点竞态）
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            startVoiceInput()
                        } label: {
                            Image(systemName: "mic")
                                .font(.system(size: showTransferButton ? 18 : 19, weight: .regular))
                                .foregroundStyle(.primary.opacity(isStartingVoiceInput ? 0.35 : 0.78))
                                .frame(width: showTransferButton ? 34 : 40, height: 42)
                                .contentShape(Circle())
                        }
                        .disabled(isStartingVoiceInput || speech.isRecording || speech.isTranscribing)
                        .buttonStyle(.plain)
                        .padding(.trailing, showTransferButton ? 3 : 2)
                        .contextMenu {
                            if !speech.isCustomSTTEnabled {
                                Button {
                                    speech.toggleLocale()
                                    state.showToast("语音识别语言已切换为 \(speech.activeSTTLabel)")
                                } label: {
                                    Label("切换语言（当前：\(speech.activeSTTLabel)）", systemImage: "globe")
                                }
                            }
                            Button {
                                openChatSubpage(.voice)
                            } label: {
                                Label("语音服务设置", systemImage: "slider.horizontal.3")
                            }
                        }
                        .accessibilityLabel("语音输入")

                        // 发送 / 排队 / 停止 / 实时语音入口键（Stitch 40×40 圆形主动作键）
                        Button {
                            if state.isUploadingAttachments { return }
                            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
                            let empty = trimmed.isEmpty && state.attachments.isEmpty
                            if empty && !state.isCurrentTaskRunning {
                                presentLiveVoice()
                                return
                            }
                            submitComposerInput(preferSteer: isQueueMode, steerSource: "ios_chat")
                        } label: {
                            Group {
                                if state.isUploadingAttachments {
                                    ProgressView()
                                        .tint(appearance.onAccent)
                                        .scaleEffect(0.75)
                                        .frame(width: 40, height: 40)
                                        .background(appearance.accent.opacity(0.72), in: Circle())
                                } else if isIdleEmptyComposer {
                                    ComposerLiveVoiceButtonFace(accent: appearance.accent)
                                } else {
                                    Image(systemName: isQueueMode ? "bolt.fill" : (state.isCurrentTaskRunning ? "stop.fill" : "arrow.up"))
                                        .font(.system(size: 16, weight: .bold))
                                        .foregroundStyle(sendButtonIconColor)
                                        .frame(width: 40, height: 40)
                                        .background(buttonColor, in: Circle())
                                }
                            }
                        }
                        .disabled(state.isUploadingAttachments)
                        .buttonStyle(PressableButtonStyle())
                        .contextMenu {
                            if isQueueMode {
                                Button {
                                    submitComposerInput(preferSteer: true, steerSource: "ios_chat")
                                } label: {
                                    Label("中途插话（安全中止并继续）", systemImage: "bolt.fill")
                                }
                                Button {
                                    submitComposerInput(preferSteer: false, steerSource: "ios_chat")
                                } label: {
                                    Label("排队发送（等本轮结束后发）", systemImage: "arrow.up.to.line")
                                }
                            }
                        }
                        .accessibilityLabel(
                            isIdleEmptyComposer
                                ? "实时语音对话"
                                : (isQueueMode ? "中途插话继续" : (state.isCurrentTaskRunning ? "停止" : "发送"))
                        )
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .stroke(inputFocused ? appearance.accent.opacity(0.62)
                                         : AgyTheme.hairline,
                            lineWidth: inputFocused ? 1.15 : 0.75)
            )
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 10)
            .animation(.spring(response: 0.25, dampingFraction: 0.90), value: speech.isRecording)
            .animation(.spring(response: 0.25, dampingFraction: 0.90), value: speech.isTranscribing)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onEnded { v in
                        if v.translation.height > 32 && abs(v.translation.height) > abs(v.translation.width) * 1.4 {
                            dismissKeyboard()
                        }
                    }
            )
        }
        .frame(maxWidth: readingMaxWidth)
        .frame(maxWidth: .infinity)
        .background(AgyTheme.canvas)
        .overlay(alignment: .top) {
            Rectangle().fill(AgyTheme.hairline).frame(height: 0.5)
        }
    }

    private var transcribingStatusText: String {
        if speech.isCustomSTTEnabled {
            if pendingAutoSendAfterVoice {
                return "通过 \(speech.activeSTTLabel) 转录并\(state.isCurrentTaskRunning ? "中途插话" : "发送")…"
            }
            return "通过 \(speech.activeSTTLabel) 转为文字…"
        }
        if pendingAutoSendAfterVoice {
            return "正在收尾并\(state.isCurrentTaskRunning ? "中途插话" : "发送")…"
        }
        return "正在整理识别文本…"
    }

    private var isIdleEmptyComposer: Bool {
        !state.isCurrentTaskRunning &&
        !state.isUploadingAttachments &&
        !speech.isRecording &&
        !speech.isTranscribing &&
        input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        state.attachments.isEmpty
    }

    private var isQueueMode: Bool {
        state.isCurrentTaskRunning &&
        (!input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.attachments.isEmpty)
    }

    private var buttonColor: Color {
        if state.isUploadingAttachments { return appearance.accent.opacity(0.78) }
        if isQueueMode { return AgyTheme.amber }
        if state.isCurrentTaskRunning { return AgyTheme.crimson }
        if isIdleEmptyComposer {
            return appearance.accent.opacity(0.14)
        }
        return appearance.accent
    }

    private var sendButtonIconColor: Color {
        if state.isCurrentTaskRunning { return .white }
        return appearance.onAccent
    }

    // MARK: - 运行中弹层 & 模型弹层

    private static let effortChoices: [(id: String, label: String)] = [
        ("", "默认"),
        ("low", "Low"),
        ("medium", "Med"),
        ("high", "High"),
        ("xhigh", "XHigh"),
        ("max", "Max")
    ]

    private var modelSheetHeight: CGFloat {
        let rows = CGFloat(state.modelOptions.count)
        return min(168 + rows * 54 + 24, 620)
    }

    private var runningSheet: some View {
        NavigationStack {
            Group {
                if state.mergedRunning.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 34))
                            .foregroundStyle(.tertiary)
                        Text("没有正在运行的任务")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(state.mergedRunning, id: \.taskId) { rt in
                                runningRow(rt)
                            }
                        }
                        .padding(.top, 6)
                    }
                }
            }
            .navigationTitle("运行中")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showRunningList = false }
                }
            }
            .alert(
                "停止运行中的任务？",
                isPresented: Binding(
                    get: { confirmStopSheetTask != nil },
                    set: { if !$0 { confirmStopSheetTask = nil } }
                ),
                presenting: confirmStopSheetTask
            ) { rt in
                Button("停止任务", role: .destructive) {
                    Task { await state.stop(taskId: rt.taskId) }
                }
                Button("继续运行", role: .cancel) {}
            } message: { rt in
                let title = rt.title.trimmingCharacters(in: .whitespacesAndNewlines)
                Text("将立即中断「\(title.isEmpty ? "当前任务" : title)」，确认要停止吗？")
            }
        }
        .presentationDetents([.height(min(120 + CGFloat(max(1, state.runningCount)) * 66, 460))])
        .presentationDragIndicator(.visible)
    }

    private func runningRow(_ rt: RunningTask) -> some View {
        ZStack(alignment: .trailing) {
            Button {
                jumpToRunning(rt)
            } label: {
                HStack(spacing: 11) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(rt.title.isEmpty ? "新任务" : rt.title)
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(rt.startedAt, style: .timer)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                            if let em = rt.accountEmail, !em.isEmpty {
                                Text("· \(em.components(separatedBy: "@").first ?? em)")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.indigo)
                                    .lineLimit(1)
                            }
                            if let tool = rt.latestTool, !tool.isEmpty {
                                Text("· \(ToolDescribe.title(tool))")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 44)
                }
                .padding(.horizontal, 18)
                .frame(height: 64)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                confirmStopSheetTask = rt
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.red)
                    .frame(width: 30, height: 30)
                    .background(Color.red.opacity(0.12), in: Circle())
                    .overlay(Circle().stroke(Color.red.opacity(0.24), lineWidth: 0.7))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("停止运行中的任务")
            .padding(.trailing, 18)
        }
        .overlay(alignment: .bottom) {
            if rt.taskId != state.mergedRunning.last?.taskId {
                Divider().opacity(0.35).padding(.leading, 47)
            }
        }
    }

    private func findSession(for rt: RunningTask) -> Session? {
        if let t = state.sessions.first(where: { $0.id == rt.sessionId || $0.latestTaskId == rt.taskId || $0.id == rt.taskId }) {
            return t
        }
        if let cid = rt.conversationId, !cid.isEmpty,
           let t = state.sessions.first(where: { $0.id == cid || $0.conversationId == cid }) {
            return t
        }
        if !rt.title.isEmpty,
           let t = state.sessions.first(where: { state.title(of: $0) == rt.title }) {
            return t
        }
        return nil
    }

    private func jumpToRunning(_ rt: RunningTask) {
        showRunningList = false
        if let t = findSession(for: rt) {
            Task { await state.open(t) }
            return
        }
        Task {
            await state.refreshSessions()
            if let t = findSession(for: rt) {
                await state.open(t)
            } else {
                state.showToast("找不到对应会话，请下拉刷新列表")
            }
        }
    }

    private var modelSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("选择运行模型")
                        .font(.system(size: 16.5, weight: .semibold))
                    Text("\(state.currentInstance.name) · \(state.currentSession == nil ? "新对话默认模型" : "本会话独立记忆")")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await state.refreshModels(force: true) }
                } label: {
                    if state.isLoadingModels {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(state.isLoadingModels)
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                Button("完成") { showModelPicker = false }
                    .font(.system(size: 15))
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("执行模式")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("执行模式", selection: Binding(
                        get: { state.agentMode },
                        set: { state.setAgentMode($0) }
                    )) {
                        Text("Auto 自动").tag("auto")
                        Text("Plan 规划").tag("plan")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("推理强度 (--effort)")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Self.effortChoices, id: \.id) { opt in
                                let selected = state.reasoningEffort == opt.id
                                Button {
                                    state.setReasoningEffort(opt.id)
                                } label: {
                                    Text(opt.label)
                                        .font(.system(size: 12, weight: selected ? .semibold : .medium, design: .monospaced))
                                        .foregroundStyle(selected ? appearance.onAccent : AgyTheme.textSecondary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 5.5)
                                        .background(selected ? appearance.accent : AgyTheme.surface, in: Capsule())
                                        .overlay(
                                            Capsule().stroke(selected ? Color.clear : AgyTheme.hairline, lineWidth: 0.7)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)

            Divider().opacity(0.35)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(state.modelOptions, id: \.id) { m in
                        Button {
                            state.setModel(m.id)
                            showModelPicker = false
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.name)
                                        .font(.system(size: 15.5))
                                        .foregroundStyle(.primary)
                                    Text(m.id)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                if state.model == m.id {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(appearance.accent)
                                }
                            }
                            .padding(.horizontal, 18)
                            .frame(height: 54)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if m.id != state.modelOptions.last?.id {
                            Divider().opacity(0.35).padding(.leading, 18)
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .task(id: "\(state.currentInstanceId)|\(state.activeAccountId ?? "")") {
            await state.refreshModels(force: false)
        }
        .background(AgyTheme.canvas.ignoresSafeArea())
        .presentationDetents([.height(modelSheetHeight)])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 换模型无缝续接弹层（优先推荐不同额度池模型）

    private func isClaudeOrGPT(_ id: String) -> Bool {
        let low = id.lowercased()
        return low.contains("claude") || low.contains("gpt")
    }

    private var sortedResumeModels: [(option: AppState.ModelOption, independentPool: Bool)] {
        let currentThirdParty = isClaudeOrGPT(state.model)
        let mapped = state.modelOptions.map { opt in
            (option: opt, independentPool: isClaudeOrGPT(opt.id) != currentThirdParty)
        }
        return mapped.sorted { a, b in
            if a.independentPool != b.independentPool { return a.independentPool }
            if a.option.id == state.model { return false }
            if b.option.id == state.model { return true }
            return false
        }
    }

    private var resumeModelSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("换模型无缝续接")
                        .font(.system(size: 16.5, weight: .semibold))
                    Text("保留当前全部上下文与文件进度，选定模型后立即继续")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { showResumeModelPicker = false }
                    .font(.system(size: 15))
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider().opacity(0.35)

            ScrollView {
                VStack(spacing: 0) {
                    let choices = sortedResumeModels
                    ForEach(choices, id: \.option.id) { entry in
                        let m = entry.option
                        Button {
                            showResumeModelPicker = false
                            Task { await state.resumeInterruptedSession(switchingToModel: m.id) }
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(m.name)
                                            .font(.system(size: 15.5, weight: .medium))
                                            .foregroundStyle(.primary)
                                        if entry.independentPool {
                                            Text("独立额度 · 推荐")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.green)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.green.opacity(0.13), in: Capsule())
                                        } else if m.id == state.model {
                                            Text("当前")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color(.tertiarySystemFill), in: Capsule())
                                        }
                                    }
                                    Text(m.id)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(entry.independentPool ? appearance.accent : Color.secondary)
                            }
                            .padding(.horizontal, 18)
                            .frame(height: 58)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if m.id != choices.last?.option.id {
                            Divider().opacity(0.35).padding(.leading, 18)
                        }
                    }
                }
                .padding(.bottom, 16)
            }
        }
        .task(id: "\(state.currentInstanceId)|\(state.activeAccountId ?? "")") {
            await state.refreshModels(force: false)
        }
        .background(AgyTheme.canvas.ignoresSafeArea())
        .presentationDetents([.height(min(100 + CGFloat(state.modelOptions.count) * 58 + 24, 580)), .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 换号无缝续接弹层（优先推荐其他有余量的 Google 账号）

    private var sortedResumeAccounts: [(account: AgyAccountItem, recommended: Bool, poolRem: Double?)] {
        let thirdParty = isClaudeOrGPT(state.model)
        return state.accounts.map { acct in
            let rem = acct.effectiveRemaining(thirdParty: thirdParty)
            let rec = !acct.active && ((rem ?? 0) > 0.01)
            return (account: acct, recommended: rec, poolRem: rem)
        }.sorted { a, b in
            if a.recommended != b.recommended { return a.recommended }
            if a.account.active != b.account.active { return !a.account.active }
            return (a.poolRem ?? -1) > (b.poolRem ?? -1)
        }
    }

    private func resumeAccountQuotaSummary(_ acct: AgyAccountItem) -> String {
        guard let groups = acct.quotaGroups, !groups.isEmpty else {
            return acct.quotaError ?? "正在加载配额…"
        }
        let parts: [String] = groups.prefix(2).compactMap { g in
            let low = g.name.lowercased()
            let title = low.contains("gemini") ? "Gemini" : ((low.contains("claude") || low.contains("gpt")) ? "Claude/GPT" : g.name)
            let rem = g.windows.compactMap(\.remaining).min()
            guard let rem else { return nil }
            return "\(title) \(Int((rem * 100).rounded()))%"
        }
        return parts.isEmpty ? "配额已就绪" : parts.joined(separator: " · ")
    }

    private var resumeAccountSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("切换账号无缝续接")
                        .font(.system(size: 16.5, weight: .semibold))
                    Text("保留当前全部对话上下文与文件进度，选定账号后立即继续")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { showResumeAccountPicker = false }
                    .font(.system(size: 15))
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider().opacity(0.35)

            ScrollView {
                VStack(spacing: 0) {
                    let choices = sortedResumeAccounts
                    if choices.isEmpty {
                        VStack(spacing: 10) {
                            Text("暂未获取到可用账号")
                                .font(.system(size: 14.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 28)
                    } else {
                        ForEach(choices, id: \.account.id) { entry in
                            let acct = entry.account
                            Button {
                                showResumeAccountPicker = false
                                Task { await state.resumeInterruptedSession(switchingToAccount: acct) }
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(acct.displayLabel)
                                                .font(.system(size: 15.5, weight: .semibold))
                                                .foregroundStyle(.primary)
                                            if entry.recommended {
                                                Text("有余量 · 推荐")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.green)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green.opacity(0.13), in: Capsule())
                                            } else if acct.active {
                                                Text("当前账号")
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                            }
                                            if let plan = acct.plan, !plan.isEmpty, plan != "-" {
                                                Text(plan.replacingOccurrences(of: "Google AI ", with: "AI "))
                                                    .font(.system(size: 10, weight: .medium))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Text("\(acct.email) · \(resumeAccountQuotaSummary(acct))")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "play.circle.fill")
                                        .font(.system(size: 20))
                                        .foregroundStyle(entry.recommended ? Color.indigo : Color.secondary)
                                }
                                .padding(.horizontal, 18)
                                .frame(height: 64)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if acct.id != choices.last?.account.id {
                                Divider().opacity(0.35).padding(.leading, 18)
                            }
                        }
                    }

                    Divider().opacity(0.35).padding(.top, 4)

                    Button {
                        showResumeAccountPicker = false
                        SpeakerVerificationManager.shared.requestSensitiveAccess(target: .accounts) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                showAccountsManager = true
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "person.badge.plus")
                                .font(.system(size: 14, weight: .semibold))
                            Text("添加或管理 Google 账号")
                                .font(.system(size: 14.5, weight: .medium))
                        }
                        .foregroundStyle(appearance.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, 12)
            }
        }
        .task(id: state.currentInstanceId) {
            await state.refreshAccounts(withQuota: true, force: false)
        }
        .background(AgyTheme.canvas.ignoresSafeArea())
        .presentationDetents([.height(min(170 + CGFloat(max(1, state.accounts.count)) * 64, 460)), .medium])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 独立隔离的消息列表区域（彻底与输入框 draft/focus/slash 隔离，打字与点击零重算）

private struct ChatMessageListSection: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var speech = SpeechManager.shared
    @ObservedObject private var appearance = AppearanceSettings.shared

    let readingMaxWidth: CGFloat
    @Binding var showChatSearch: Bool
    let callbacks: ChatListCallbacksBox

    @State private var showBackToBottom = false
    @State private var stickBottom = true
    @State private var lastStreamScroll = Date.distantPast
    @State private var trailingScrollTask: Task<Void, Never>?
    @State private var turnCursor: Int = -1
    @State private var chatSearchQuery = ""
    @State private var chatSearchIndex = 0
    @FocusState private var chatSearchFocused: Bool

    private func isToolOrNote(_ kind: ChatItemKind) -> Bool {
        switch kind {
        case .tool, .note: return true
        default: return false
        }
    }

    private var displayUnits: [ChatDisplayUnit] {
        let items = state.items.filter {
            if case .usage = $0.kind { return false }
            return true
        }
        let foldBoundary = items.lastIndex(where: {
            if case .user = $0.kind { return true }
            return false
        }) ?? 0

        var out: [ChatDisplayUnit] = []
        out.reserveCapacity(items.count)
        var i = 0
        while i < items.count {
            if isToolOrNote(items[i].kind) {
                let inHistory = i < foldBoundary
                let limit = inHistory ? foldBoundary : items.count
                var j = i
                var toolCount = 0
                while j < limit && isToolOrNote(items[j].kind) {
                    if case .tool = items[j].kind { toolCount += 1 }
                    j += 1
                }
                if toolCount >= 2 {
                    let slice = Array(items[i..<j])
                    let isLiveGroup: Bool
                    if inHistory {
                        isLiveGroup = false
                    } else {
                        let hasTrailingAssistant = j < items.count && items[j...].contains {
                            if case .assistant = $0.kind { return true }
                            return false
                        }
                        isLiveGroup = state.isCurrentTaskRunning || !hasTrailingAssistant
                    }
                    out.append(.toolGroup(id: slice[0].id, items: slice, isLiveGroup: isLiveGroup))
                    i = j
                    continue
                }
            }
            out.append(.single(items[i]))
            i += 1
        }
        return out
    }

    private func unitMatchesQuery(_ unit: ChatDisplayUnit, lowerQuery kw: String) -> Bool {
        guard !kw.isEmpty else { return false }
        func itemMatches(_ it: ChatItem) -> Bool {
            switch it.kind {
            case .user(let t, _, let paths):
                return t.lowercased().contains(kw) || paths.contains { $0.lowercased().contains(kw) }
            case .assistant(let t), .note(let t), .thought(let t), .error(let t):
                return t.lowercased().contains(kw)
            case .tool(let name, let inp, let out, _, _):
                return name.lowercased().contains(kw) || inp.lowercased().contains(kw) || (out?.lowercased().contains(kw) ?? false)
            default:
                return false
            }
        }
        switch unit {
        case .single(let it): return itemMatches(it)
        case .toolGroup(_, let items, _): return items.contains(where: itemMatches)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            let units = displayUnits
            let kw = showChatSearch ? chatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : ""
            let matchedIds: [UUID] = kw.isEmpty ? [] : units.filter { unitMatchesQuery($0, lowerQuery: kw) }.map(\.id)
            let activeSearchId: UUID? = matchedIds.isEmpty ? nil : matchedIds[max(0, min(chatSearchIndex, matchedIds.count - 1))]

            VStack(spacing: 0) {
                if showChatSearch {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 13))
                                .foregroundStyle(AgyTheme.textTertiary)
                            TextField("搜索本会话内容…", text: $chatSearchQuery)
                                .font(.system(size: 14))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .focused($chatSearchFocused)
                                .submitLabel(.search)
                                .onSubmit {
                                    chatSearchFocused = false
                                    if let id = activeSearchId {
                                        stickBottom = false
                                        withAnimation(.easeInOut(duration: 0.22)) {
                                            proxy.scrollTo(id, anchor: .center)
                                        }
                                    }
                                }
                            if !chatSearchQuery.isEmpty {
                                Button {
                                    chatSearchQuery = ""
                                    chatSearchIndex = 0
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 13.5))
                                        .foregroundStyle(AgyTheme.textTertiary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6.5)
                        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(AgyTheme.hairline, lineWidth: 0.7)
                        )

                        if !kw.isEmpty {
                            Text(matchedIds.isEmpty ? "0" : "\(min(chatSearchIndex + 1, matchedIds.count))/\(matchedIds.count)")
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(matchedIds.isEmpty ? AgyTheme.textSecondary : appearance.accent)
                        }

                        Button {
                            guard !matchedIds.isEmpty else { return }
                            chatSearchFocused = false
                            chatSearchIndex = (chatSearchIndex - 1 + matchedIds.count) % matchedIds.count
                            stickBottom = false
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(matchedIds[chatSearchIndex], anchor: .center)
                            }
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 26, height: 26)
                        }
                        .disabled(matchedIds.isEmpty)

                        Button {
                            guard !matchedIds.isEmpty else { return }
                            chatSearchFocused = false
                            chatSearchIndex = (chatSearchIndex + 1) % matchedIds.count
                            stickBottom = false
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(matchedIds[chatSearchIndex], anchor: .center)
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 26, height: 26)
                        }
                        .disabled(matchedIds.isEmpty)

                        Button("完成") {
                            chatSearchFocused = false
                            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)) {
                                showChatSearch = false
                                chatSearchQuery = ""
                                chatSearchIndex = 0
                            }
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(appearance.accent)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .frame(maxWidth: readingMaxWidth)
                    .frame(maxWidth: .infinity)
                    .background(AgyTheme.canvas)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(AgyTheme.hairline).frame(height: 0.6)
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onChange(of: chatSearchQuery) { _ in
                        chatSearchIndex = 0
                        let nextKw = chatSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !nextKw.isEmpty, let first = units.first(where: { unitMatchesQuery($0, lowerQuery: nextKw) }) {
                            stickBottom = false
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(first.id, anchor: .center)
                            }
                        }
                    }
                }

                List {
                    if state.items.isEmpty {
                        Group {
                            if state.loadingSession != nil {
                                loadingState
                            } else {
                                emptyState
                            }
                        }
                        .frame(maxWidth: readingMaxWidth)
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16))
                    }

                    let lastId = units.last?.id
                    ForEach(units) { unit in
                        ChatUnitRow(
                            unit: unit,
                            isLive: state.isCurrentTaskRunning && lastId == unit.id,
                            canRecover: !state.isCurrentTaskRunning && lastId == unit.id,
                            isSearchHighlighted: activeSearchId == unit.id,
                            fontScaleRaw: appearance.fontScale.rawValue,
                            accentThemeRaw: appearance.accentTheme.rawValue,
                            speakingItemId: speech.speakingItemId,
                            loadingTTSItemId: speech.loadingTTSItemId,
                            liveStream: state.liveStream,
                            onShowMenu: { item in callbacks.onShowMenu?(item) },
                            actions: callbacks.rowActions
                        )
                        .equatable()
                        .frame(maxWidth: readingMaxWidth, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .id(unit.id)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    }

                    if state.isCurrentTaskRunning {
                        HStack(spacing: 8) {
                            ProgressView()
                                .scaleEffect(0.7)
                                .tint(appearance.accent)
                            Text(state.items.isEmpty ? "正在准备…" : "正在思考与执行…")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(AgyTheme.textSecondary)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: readingMaxWidth, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .id("running")
                    }

                    Color.clear
                        .frame(height: 12)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
                        .id("bottom-sentinel")
                        .onAppear {
                            if showBackToBottom {
                                withAnimation(.easeOut(duration: 0.16)) { showBackToBottom = false }
                            }
                            stickBottom = true
                        }
                        .onDisappear {
                            if !stickBottom && !showBackToBottom {
                                withAnimation(.easeOut(duration: 0.16)) { showBackToBottom = true }
                            }
                        }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 8)
                .background(AgyTheme.canvas)
                .refreshable {
                    await state.refreshCurrentSession()
                }
                .simultaneousGesture(
                    // minimumDistance=18 避免短点按触发拖拽，并在手指开始上滑时立刻解除跟底，防止自动滚动跟手抢夺
                    DragGesture(minimumDistance: 18)
                        .onChanged { value in
                            if value.translation.height > 20 && abs(value.translation.height) > abs(value.translation.width) * 1.3 {
                                if stickBottom { stickBottom = false }
                                if !showBackToBottom {
                                    withAnimation(.easeOut(duration: 0.16)) { showBackToBottom = true }
                                }
                            }
                        }
                        .onEnded { value in
                            if value.translation.height > 32 && abs(value.translation.height) > abs(value.translation.width) {
                                if !showBackToBottom {
                                    withAnimation(.easeOut(duration: 0.16)) { showBackToBottom = true }
                                }
                                stickBottom = false
                            } else if value.translation.height < -32 && abs(value.translation.height) > abs(value.translation.width) {
                                turnCursor = -1
                            }
                        }
                )
                .id(state.listSessionKey)
                .scrollDismissesKeyboard(.interactively)
                .background {
                    StreamingScrollObserver(
                        liveStream: state.liveStream,
                        isRunning: state.isCurrentTaskRunning
                    ) {
                        scheduleSmoothStreamScroll(proxy)
                    }
                }
                .overlay {
                    if state.loadingSession != nil && state.items.isEmpty {
                        loadingState
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(AgyTheme.canvas)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    floatingButtons(proxy)
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                        .animation(.easeOut(duration: 0.16), value: showBackToBottom)
                }
                .onChange(of: showChatSearch) { open in
                    if open {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            chatSearchFocused = true
                        }
                    } else {
                        chatSearchQuery = ""
                        chatSearchIndex = 0
                        chatSearchFocused = false
                    }
                }
                .onChange(of: state.isCurrentTaskRunning) { running in
                    if running {
                        stickBottom = true
                        showBackToBottom = false
                        DispatchQueue.main.async {
                            withAnimation(nil) { proxy.scrollTo("bottom-sentinel", anchor: .bottom) }
                        }
                        turnCursor = -1
                    } else if stickBottom {
                        // 等待 UITextView 切换与操作栏布局落稳后再温和贴底
                        trailingScrollTask?.cancel()
                        for delay in [0.04, 0.22] {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                guard stickBottom else { return }
                                withAnimation(.easeOut(duration: 0.14)) {
                                    proxy.scrollTo("bottom-sentinel", anchor: .bottom)
                                }
                            }
                        }
                    }
                }
                .onChange(of: state.streamTick) { _ in
                    guard stickBottom else { return }
                    scheduleSmoothStreamScroll(proxy)
                }
                .onChange(of: state.listSessionKey) { _ in
                    turnCursor = -1
                    chatSearchQuery = ""
                    chatSearchIndex = 0
                    forceScrollToBottom(proxy)
                }
                .onChange(of: state.loadingSession) { loading in
                    if loading == nil { forceScrollToBottom(proxy) }
                }
                .onAppear {
                    forceScrollToBottom(proxy)
                }
            }
        }
    }

    private func scheduleSmoothStreamScroll(_ proxy: ScrollViewProxy) {
        guard stickBottom else { return }
        let now = Date()
        trailingScrollTask?.cancel()
        if now.timeIntervalSince(lastStreamScroll) > 0.085 {
            lastStreamScroll = now
            DispatchQueue.main.async {
                guard stickBottom else { return }
                withAnimation(.easeOut(duration: 0.09)) {
                    proxy.scrollTo("bottom-sentinel", anchor: .bottom)
                }
            }
        } else {
            trailingScrollTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 95_000_000)
                guard !Task.isCancelled, stickBottom else { return }
                lastStreamScroll = Date()
                withAnimation(.easeOut(duration: 0.09)) {
                    proxy.scrollTo("bottom-sentinel", anchor: .bottom)
                }
            }
        }
    }

    private func forceScrollToBottom(_ proxy: ScrollViewProxy, immediate: Bool = false) {
        showBackToBottom = false
        stickBottom = true
        let delays = immediate ? [0.02] : [0.02, 0.16, 0.42]
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                withAnimation(nil) { proxy.scrollTo("bottom-sentinel", anchor: .bottom) }
            }
        }
    }

    @ViewBuilder
    private func floatingButtons(_ proxy: ScrollViewProxy) -> some View {
        if showBackToBottom {
            let users = userTurns
            VStack(spacing: 8) {
                if !users.isEmpty {
                    let canUp = prevIndex(in: users) != nil
                    Button {
                        guard let i = prevIndex(in: users) else { return }
                        turnCursor = i
                        stickBottom = false
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo(users[i].1.id, anchor: .top)
                        }
                    } label: {
                        fabIcon("chevron.up", disabled: !canUp)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(!canUp)
                    .accessibilityLabel("回上一轮")
                }
                if turnCursor >= 0 {
                    let canDown = nextIndex(in: users) != nil
                    Button {
                        guard let i = nextIndex(in: users) else { return }
                        turnCursor = i
                        withAnimation(.easeInOut(duration: 0.22)) {
                            proxy.scrollTo(users[i].1.id, anchor: .top)
                        }
                    } label: {
                        fabIcon("chevron.down", disabled: !canDown)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(!canDown)
                    .accessibilityLabel("回下一轮")
                }
                Button {
                    turnCursor = -1
                    stickBottom = true
                    forceScrollToBottom(proxy)
                } label: {
                    fabIcon("arrow.down.to.line")
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("回到底部")
            }
            .transition(.opacity.combined(with: .scale(scale: 0.92)))
        }
    }

    private func fabIcon(_ name: String, disabled: Bool = false) -> some View {
        Image(systemName: name)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(disabled ? AgyTheme.textTertiary.opacity(0.42) : AgyTheme.textPrimary)
            .frame(width: 36, height: 36)
            .background(AgyTheme.surfaceElevated, in: Circle())
            .overlay(Circle().stroke(AgyTheme.hairlineStrong, lineWidth: 0.8))
    }

    private var userTurns: [(Int, ChatItem)] {
        state.items.enumerated().compactMap { idx, item in
            if case .user = item.kind { return (idx, item) }
            return nil
        }
    }

    private func prevIndex(in users: [(Int, ChatItem)]) -> Int? {
        guard !users.isEmpty else { return nil }
        let start = turnCursor < 0 ? users.count - 1 : turnCursor - 1
        guard start >= 0, start < users.count else { return nil }
        return start
    }

    private func nextIndex(in users: [(Int, ChatItem)]) -> Int? {
        guard !users.isEmpty, turnCursor >= 0 else { return nil }
        let start = turnCursor + 1
        guard start >= 0, start < users.count else { return nil }
        return start
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 120)
            ProgressView()
                .tint(appearance.accent)
            Text("正在载入会话…")
                .font(.system(size: 13))
                .foregroundStyle(AgyTheme.textSecondary)
            Spacer(minLength: 120)
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 52)

            AgyBrandMark(size: 48, style: .plain)

            VStack(spacing: 5) {
                Text("有什么可以帮你的？")
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.35)
                    .foregroundStyle(AgyTheme.textPrimary)
                Text("输入 / 唤出指令与终端，输入 @ 引用工作区文件")
                    .font(.system(size: 13.5))
                    .foregroundStyle(AgyTheme.textSecondary)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                emptyQuickCard(
                    title: "MCP 服务器",
                    subtitle: state.enabledMCPCount > 0 ? "已启用 \(state.enabledMCPCount) 个" : "接入外部工具",
                    icon: "point.3.connected.trianglepath.dotted",
                    tint: .blue
                ) { callbacks.onOpenSubpage?(.mcp) }

                emptyQuickCard(
                    title: "环境变量",
                    subtitle: state.enabledEnvCount > 0 ? "已配置 \(state.enabledEnvCount) 项" : "密钥与参数",
                    icon: "key.radiowaves.forward",
                    tint: AgyTheme.emberCoral
                ) { callbacks.onOpenSubpage?(.env) }

                emptyQuickCard(
                    title: "记忆与设定",
                    subtitle: "人格与 GEMINI.md",
                    icon: "brain.head.profile",
                    tint: .purple
                ) { callbacks.onOpenSubpage?(.memory) }

                emptyQuickCard(
                    title: "/ 快捷指令",
                    subtitle: "技能、模式与命令",
                    icon: "terminal",
                    tint: AgyTheme.mint
                ) {
                    callbacks.onInsertSlash?()
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 6)

            Spacer(minLength: 48)
        }
        .frame(maxWidth: .infinity)
    }

    private func emptyQuickCard(title: String, subtitle: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 32)
                    .background(AgyTheme.surfacePill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(AgyTheme.hairline, lineWidth: 0.6)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(AgyTheme.textPrimary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(AgyTheme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AgyTheme.hairline, lineWidth: 0.75)
            )
        }
        .buttonStyle(PressableButtonStyle())
    }
}

// MARK: - 转移草稿选择器

private struct DraftTransferSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    let draftText: String
    let onTransfer: (Session, Bool) -> Void

    @State private var replaceExisting = false
    @State private var query = ""

    private var targets: [Session] {
        let kw = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return state.sessions.filter { s in
            if s.id == state.currentSession?.id { return false }
            if kw.isEmpty { return true }
            return state.title(of: s).lowercased().contains(kw)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("目标已有草稿时", selection: $replaceExisting) {
                        Text("追加到末尾").tag(false)
                        Text("替换原草稿").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                Section("选择目标会话") {
                    ForEach(targets) { s in
                        Button {
                            dismiss()
                            onTransfer(s, replaceExisting)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(state.title(of: s))
                                        .font(.system(size: 15))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(s.displayDate)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "筛选会话")
            .navigationTitle("转移草稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 待发送图片全屏缩放预览

private struct AttachmentImagePreviewCover: View {
    @EnvironmentObject var state: AppState
    let initialAttachmentId: UUID
    let onDismiss: () -> Void

    @State private var selectedId: UUID

    init(initialAttachmentId: UUID, onDismiss: @escaping () -> Void) {
        self.initialAttachmentId = initialAttachmentId
        self.onDismiss = onDismiss
        _selectedId = State(initialValue: initialAttachmentId)
    }

    private var imageAttachments: [AppState.Attachment] {
        state.attachments.filter { $0.isImage && !$0.data.isEmpty }
    }

    private var currentAttachment: AppState.Attachment? {
        imageAttachments.first(where: { $0.id == selectedId }) ?? imageAttachments.first
    }

    private var currentIndex: Int {
        guard let cur = currentAttachment,
              let idx = imageAttachments.firstIndex(where: { $0.id == cur.id }) else { return 0 }
        return idx
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if imageAttachments.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo")
                        .font(.system(size: 36))
                        .foregroundStyle(.white.opacity(0.45))
                    Text("没有可预览的图片")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.7))
                }
            } else {
                TabView(selection: $selectedId) {
                    ForEach(imageAttachments) { att in
                        ZoomablePendingImageView(data: att.data)
                            .tag(att.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: imageAttachments.count > 1 ? .automatic : .never))
                .ignoresSafeArea()
            }

            VStack {
                HStack(spacing: 10) {
                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭图片预览")

                    VStack(alignment: .leading, spacing: 1.5) {
                        if let cur = currentAttachment {
                            Text(cur.name)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(max(0, cur.fileSize)), countStyle: .file)
                            let idxStr = imageAttachments.count > 1 ? "\(currentIndex + 1) / \(imageAttachments.count) · " : ""
                            Text("\(idxStr)\(sizeStr)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.66))
                        }
                    }

                    Spacer(minLength: 8)

                    if let cur = currentAttachment, !state.isUploadingAttachments {
                        Button {
                            let remaining = imageAttachments.filter { $0.id != cur.id }
                            state.removeAttachment(cur)
                            if let next = remaining.first {
                                selectedId = next.id
                            } else {
                                onDismiss()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "trash")
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text("移除")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(.red)
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background(Color.red.opacity(0.18), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除当前图片")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 12)
                .background(
                    LinearGradient(
                        colors: [.black.opacity(0.72), .black.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .top)
                )

                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: imageAttachments.count) { cnt in
            if cnt == 0 {
                onDismiss()
            } else if !imageAttachments.contains(where: { $0.id == selectedId }),
                      let first = imageAttachments.first {
                selectedId = first.id
            }
        }
    }
}

private struct ZoomablePendingImageView: View {
    let data: Data
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            if let img = ImageCache.shared.decoded(data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(scale)
                    .offset(offset)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            if scale > 1.05 {
                                scale = 1.0
                                lastScale = 1.0
                                offset = .zero
                                lastOffset = .zero
                            } else {
                                scale = 2.5
                                lastScale = 2.5
                            }
                        }
                    }
                    .gesture(
                        MagnificationGesture()
                            .onChanged { val in
                                let next = min(4.0, max(1.0, lastScale * val))
                                scale = next
                                if next <= 1.01 {
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale <= 1.01 {
                                    withAnimation(.easeOut(duration: 0.2)) {
                                        scale = 1.0
                                        lastScale = 1.0
                                        offset = .zero
                                        lastOffset = .zero
                                    }
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { v in
                                guard scale > 1.05 else { return }
                                offset = CGSize(
                                    width: lastOffset.width + v.translation.width,
                                    height: lastOffset.height + v.translation.height
                                )
                            }
                            .onEnded { _ in
                                guard scale > 1.05 else { return }
                                lastOffset = offset
                            }
                    )
            }
        }
    }
}
