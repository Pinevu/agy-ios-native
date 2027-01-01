import SwiftUI
import UIKit

/// 一条消息能做的操作
struct MessageActions {
    var edit: ((ChatItem) -> Void)?
    var retry: ((ChatItem) -> Void)?
    var deleteFrom: ((ChatItem) -> Void)?
    var speak: ((ChatItem, String) -> Void)?
    var resumeContinue: (() -> Void)?
    var resumeSwitchModel: (() -> Void)?
    var resumeSwitchAccount: (() -> Void)?
    var inspectTool: ((ToolInspectPayload) -> Void)?

    static let none = MessageActions()
}

/// 仅订阅单个流式气泡的文本缓冲，避免 60fps 吐字拖累整个 ChatView / MessageList 重绘
private struct StreamingAssistantView: View {
    let itemId: UUID
    let fallbackText: String
    @ObservedObject var liveStream: LiveStreamStore
    let appearance: AppearanceSnapshot

    var body: some View {
        let shown = (liveStream.activeItemId == itemId) ? liveStream.text : fallbackText
        MarkdownView(text: shown, isLive: true, appearance: appearance)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MessageRow: View {
    let item: ChatItem
    /// 这条正在被流式写入：正文用 SwiftUI 渲染，保证贴底跟手
    var isLive: Bool = false
    /// 是否为当前空闲会话的最后一条消息（用于在错误/中断卡片上展示一键续接操作）
    var canRecover: Bool = false
    var actions: MessageActions = .none
    var isSpeaking: Bool = false
    var isLoadingTTS: Bool = false
    var appearance: AppearanceSnapshot = .default
    /// 仅当前流式助手消息订阅此隔离缓冲，历史消息完全不受影响
    var liveStream: LiveStreamStore? = nil
    /// 点按弹出的消息菜单回调（单向触发，不持 Binding 避免打开菜单时重绘全列表）
    var onShowMenu: ((ChatItem) -> Void)? = nil
    @State private var copiedBody = false

    var body: some View {
        switch item.kind {
        case .user(let text, let attachments, let remotePaths):
            userBubble(text: text, attachments: attachments, remotePaths: remotePaths)

        case .note(let text):
            noteLine(text)

        case .assistant(let text):
            VStack(alignment: .leading, spacing: 6) {
                if isLive, let liveStream {
                    StreamingAssistantView(
                        itemId: item.id,
                        fallbackText: text,
                        liveStream: liveStream,
                        appearance: appearance
                    )
                } else {
                    MarkdownView(text: text, isLive: isLive, appearance: appearance)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !isLive && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    assistantActionBar(text: text)
                }
            }

        case .thought(let text):
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "ellipsis.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(AgyTheme.textTertiary)
                    .padding(.top, 2)
                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(AgyTheme.textSecondary)
                    .italic()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .tool(let name, let input, let output, let seconds, let running):
            ToolCardView(
                name: name,
                input: input,
                output: output,
                seconds: seconds,
                running: running,
                appearance: appearance,
                onInspect: actions.inspectTool != nil ? {
                    actions.inspectTool?(ToolInspectPayload(
                        entries: [.init(name: name, input: input, output: output, seconds: seconds, running: running)],
                        initialIndex: 0
                    ))
                } : nil
            )

        case .usage:
            EmptyView()

        case .error(let text):
            errorRecoveryCard(text: text)

        case .images(let paths):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(paths, id: \.self) { p in
                    AuthImage(path: p, taskId: item.taskId, maxHeight: 420, corner: 12)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func isQuotaStyleError(_ text: String) -> Bool {
        let low = text.lowercased()
        return low.contains("额度") || low.contains("quota") || low.contains("429")
            || low.contains("resource_exhausted") || low.contains("exit 3") || low.contains("rate limit")
    }

    private func isAuthStyleError(_ text: String) -> Bool {
        let low = text.lowercased()
        return low.contains("凭证") || low.contains("401") || low.contains("unauthenticated") || low.contains("permission_denied")
    }

    private func errorRecoveryCard(text: String) -> some View {
        let quotaLike = isQuotaStyleError(text)
        let authLike = isAuthStyleError(text)
        let manualStop = text.contains("手动停止") || text.contains("已停止")
        let tint: Color = manualStop ? AgyTheme.amber : AgyTheme.crimson
        let headline: String = {
            if quotaLike { return "模型额度已用光或限流中断" }
            if authLike { return "账号凭证异常中断" }
            if manualStop { return "任务已暂停" }
            return "执行意外中断"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: manualStop ? "pause.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(tint)
                    .font(.system(size: 14))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    if canRecover {
                        Text(headline)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                    Text(text)
                        .font(.system(size: 12.5))
                        .foregroundStyle(canRecover ? AgyTheme.textPrimary.opacity(0.88) : tint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if canRecover {
                Text("上下文与已完成的文件修改均已保留，可直接续接、换模型或切换账号接管：")
                    .font(.system(size: 11.5))
                    .foregroundStyle(AgyTheme.textSecondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if quotaLike || authLike {
                            if let onSwitchAcct = actions.resumeSwitchAccount {
                                Button(action: onSwitchAcct) {
                                    Label("换号续接", systemImage: "person.2.fill")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(Color.indigo, in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }

                            if quotaLike, let onSwitch = actions.resumeSwitchModel {
                                Button(action: onSwitch) {
                                    Label("换模型续接", systemImage: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(appearance.onAccent)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(appearance.accent, in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }

                            if let onCont = actions.resumeContinue {
                                Button(action: onCont) {
                                    Label("继续执行", systemImage: "play.fill")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(AgyTheme.textPrimary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6.5)
                                        .background(AgyTheme.surfacePill, in: Capsule())
                                        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.6))
                                }
                                .buttonStyle(.borderless)
                            }
                        } else {
                            if let onCont = actions.resumeContinue {
                                Button(action: onCont) {
                                    Label("继续执行", systemImage: "play.fill")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(appearance.onAccent)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6.5)
                                        .background(appearance.accent, in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }

                            if let onSwitch = actions.resumeSwitchModel {
                                Button(action: onSwitch) {
                                    Label("换模型", systemImage: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(AgyTheme.textPrimary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6.5)
                                        .background(AgyTheme.surfacePill, in: Capsule())
                                        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.6))
                                }
                                .buttonStyle(.borderless)
                            }

                            if let onSwitchAcct = actions.resumeSwitchAccount {
                                Button(action: onSwitchAcct) {
                                    Label("换号", systemImage: "person.2")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(AgyTheme.textPrimary)
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 6.5)
                                        .background(AgyTheme.surfacePill, in: Capsule())
                                        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.6))
                                }
                                .buttonStyle(.borderless)
                            }
                        }

                        if let onRetry = actions.retry {
                            Button {
                                onRetry(item)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(AgyTheme.textSecondary)
                                    .frame(width: 28, height: 28)
                                    .background(AgyTheme.surfacePill, in: Circle())
                                    .overlay(Circle().stroke(AgyTheme.hairline, lineWidth: 0.6))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("重试本轮")
                        }
                    }
                    .padding(.vertical, 1)
                }
                .padding(.top, 2)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(tint.opacity(0.24), lineWidth: 0.75)
        )
    }

    private func assistantActionBar(text: String) -> some View {
        HStack(spacing: 14) {
            Button {
                UIPasteboard.general.string = text
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                copiedBody = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedBody = false }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copiedBody ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                    Text(copiedBody ? "已复制" : "复制")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(copiedBody ? AgyTheme.mint : AgyTheme.textTertiary)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let onSpeak = actions.speak {
                Button {
                    onSpeak(item, text)
                } label: {
                    Group {
                        if isLoadingTTS {
                            HStack(spacing: 4) {
                                ProgressView().scaleEffect(0.62).frame(width: 12, height: 12)
                                Text("生成中")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(appearance.accent)
                            }
                        } else {
                            HStack(spacing: 4) {
                                Image(systemName: isSpeaking ? "stop.circle.fill" : "speaker.wave.2")
                                    .font(.system(size: 11, weight: .medium))
                                Text(isSpeaking ? "停止" : "朗读")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(isSpeaking ? appearance.accent : AgyTheme.textTertiary)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let onShowMenu {
                Button {
                    onShowMenu(item)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AgyTheme.textTertiary)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("更多操作")
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }

    private func noteLine(_ text: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(AgyTheme.textTertiary.opacity(0.65))
                .frame(width: 2.5, height: 12)
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(AgyTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 5)
        .padding(.leading, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 附件类型与文件卡片辅助

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff", "avif"
    ]

    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    static func displayFileName(for path: String) -> String {
        let base = (path as NSString).lastPathComponent
        if base.count > 9 {
            let idx = base.index(base.startIndex, offsetBy: 8)
            if base[idx] == "_" {
                let prefix = base[..<idx]
                if prefix.allSatisfy({ $0.isHexDigit }) {
                    return String(base[base.index(after: idx)...])
                }
            }
        }
        return base.isEmpty ? path : base
    }

    static func fileIconInfo(for name: String) -> (symbol: String, color: Color) {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "ipa", "apk", "zip", "tar", "gz", "tgz", "7z", "rar", "bz2", "xz":
            return ("doc.zipper", AgyTheme.emberCoral)
        case "pdf":
            return ("doc.richtext.fill", AgyTheme.crimson)
        case "p12", "mobileprovision", "cer", "crt", "pem", "key", "keystore", "jks":
            return ("key.fill", .purple)
        case "swift", "py", "js", "ts", "tsx", "jsx", "json", "yaml", "yml", "xml", "html", "css", "sh", "c", "cpp", "h", "go", "rs", "java", "kt":
            return ("chevron.left.forwardslash.chevron.right", .blue)
        case "md", "txt", "log", "csv", "rtf", "doc", "docx":
            return ("doc.text.fill", AgyTheme.mint)
        case "mp4", "mov", "mkv", "avi", "webm":
            return ("film.fill", .indigo)
        case "mp3", "m4a", "wav", "aac", "flac", "ogg":
            return ("waveform", .pink)
        default:
            return ("doc.fill", .blue)
        }
    }

    private func fileAttachmentCard(path: String) -> some View {
        let name = Self.displayFileName(for: path)
        let ext = (name as NSString).pathExtension.uppercased()
        let icon = Self.fileIconInfo(for: name)
        return HStack(spacing: 10) {
            Image(systemName: icon.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(icon.color)
                .frame(width: 34, height: 34)
                .background(icon.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(AgyTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(ext.isEmpty ? "已上传文件" : "\(ext) · 已上传文件")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(AgyTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .frame(maxWidth: 262, alignment: .leading)
        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AgyTheme.hairline, lineWidth: 0.75)
        )
    }

    // MARK: - 用户气泡（Stitch 非对称圆角 + 暖炭微描边）

    @ViewBuilder
    private func userBubble(text: String, attachments: [Data], remotePaths: [String] = []) -> some View {
        let remoteImages = remotePaths.filter { Self.isImagePath($0) }
        let remoteFiles = remotePaths.filter { !Self.isImagePath($0) }
        let bubbleShape = AsymmetricRoundedRectangle(
            topLeading: 18,
            topTrailing: 18,
            bottomLeading: 18,
            bottomTrailing: 6
        )

        VStack(alignment: .trailing, spacing: 6) {
            if !attachments.isEmpty {
                ForEach(Array(attachments.enumerated()), id: \.offset) { _, data in
                    if let img = ImageCache.shared.decoded(data) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 196)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(AgyTheme.hairline, lineWidth: 0.7)
                            )
                    }
                }
            } else if !remoteImages.isEmpty {
                ForEach(remoteImages, id: \.self) { p in
                    AuthImage(path: p, maxWidth: 196, maxHeight: 260, corner: 16, enableContextMenu: false)
                }
            }

            if !remoteFiles.isEmpty {
                ForEach(remoteFiles, id: \.self) { p in
                    HStack {
                        Spacer(minLength: 48)
                        fileAttachmentCard(path: p)
                    }
                }
            }

            if !text.isEmpty {
                HStack(alignment: .bottom, spacing: 6) {
                    Spacer(minLength: 44)

                    Text(text)
                        .font(.system(size: appearance.bodySize))
                        .lineSpacing(3.5)
                        .foregroundStyle(AgyTheme.textPrimary)
                        .textSelection(.enabled)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 10.5)
                        .background(bubbleShape.fill(appearance.accentTheme.userBubbleFill))
                        .overlay(bubbleShape.stroke(appearance.accentTheme.userBubbleBorder, lineWidth: 0.85))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .contextMenu {
            if !text.isEmpty {
                Button {
                    UIPasteboard.general.string = text
                } label: { Label("复制", systemImage: "doc.on.doc") }
            }

            if let e = actions.edit {
                Button { e(item) } label: { Label("编辑", systemImage: "square.and.pencil") }
            }
            if let r = actions.retry {
                Button { r(item) } label: { Label("重试", systemImage: "arrow.clockwise") }
            }
            if let d = actions.deleteFrom {
                Button(role: .destructive) { d(item) } label: {
                    Label("从此处删除", systemImage: "trash")
                }
            }
        }
    }
}

// MARK: - Stitch 风格连续工具折叠组

struct ToolGroupView: View {
    let items: [ChatItem]
    let isLiveGroup: Bool
    var appearance: AppearanceSnapshot = .default
    var onInspectTool: ((ToolInspectPayload) -> Void)? = nil

    @State private var expanded = false

    private var allToolEntries: [ToolInspectPayload.Entry] {
        items.compactMap { it in
            if case .tool(let name, let input, let output, let seconds, let running) = it.kind {
                return ToolInspectPayload.Entry(name: name, input: input, output: output, seconds: seconds, running: running)
            }
            return nil
        }
    }

    private func toolEntryIndex(for itemId: UUID) -> Int {
        var idx = 0
        for it in items {
            if case .tool = it.kind {
                if it.id == itemId { return idx }
                idx += 1
            }
        }
        return 0
    }

    private var toolStats: (count: Int, runningCount: Int, totalSeconds: Double, latestName: String) {
        var count = 0
        var running = 0
        var secs = 0.0
        var latest = ""
        for it in items {
            if case .tool(let name, _, _, let s, let r) = it.kind {
                count += 1
                if r { running += 1 }
                if let s { secs += s }
                latest = name
            }
        }
        return (count, running, secs, latest)
    }

    /// 运行中且未手动展开时，保留最近 3 个工具及其前置说明可见，折叠更早的步骤
    private var liveSplit: (hiddenToolCount: Int, visibleItems: [ChatItem]) {
        guard isLiveGroup, !expanded else { return (0, items) }
        var seenTools = 0
        var splitIdx = 0
        for i in stride(from: items.count - 1, through: 0, by: -1) {
            if case .tool = items[i].kind {
                seenTools += 1
                if seenTools == 3 {
                    if i > 0, case .note = items[i - 1].kind {
                        splitIdx = i - 1
                    } else {
                        splitIdx = i
                    }
                    break
                }
            }
        }
        guard splitIdx > 0 else { return (0, items) }
        let hiddenTools = items[..<splitIdx].reduce(0) { acc, it in
            if case .tool = it.kind { return acc + 1 }
            return acc
        }
        return (hiddenTools, Array(items[splitIdx...]))
    }

    var body: some View {
        let stats = toolStats
        VStack(alignment: .leading, spacing: 7) {
            if !isLiveGroup && !expanded {
                // Stitch 风格折叠态：左侧结构胶囊 + 右侧独立圆形全屏详情键
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) { expanded = true }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(AgyTheme.mint)
                            Text("已完成 \(stats.count) 个步骤")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                            Spacer(minLength: 4)
                            if stats.totalSeconds > 0.05 {
                                Text(String(format: "%.1fs", stats.totalSeconds))
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(AgyTheme.textTertiary)
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(AgyTheme.textTertiary)
                        }
                        .padding(.horizontal, 13)
                        .frame(height: 38)
                        .background(AgyTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.75))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(PressableButtonStyle())

                    if let onInspectTool, !allToolEntries.isEmpty {
                        Button {
                            onInspectTool(ToolInspectPayload(entries: allToolEntries, initialIndex: 0))
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .frame(width: 38, height: 38)
                                .background(AgyTheme.surface, in: Circle())
                                .overlay(Circle().stroke(AgyTheme.hairline, lineWidth: 0.75))
                                .contentShape(Circle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("全屏查看步骤详情")
                    }
                }
            } else {
                let split = liveSplit
                if isLiveGroup && split.hiddenToolCount > 0 {
                    Button {
                        withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) { expanded = true }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.down.circle")
                                .font(.system(size: 12))
                            Text("已折叠前面 \(split.hiddenToolCount) 个步骤 · 点击展开全部")
                                .font(.system(size: 12, weight: .medium))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(AgyTheme.textSecondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(AgyTheme.hairline, lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                } else if expanded {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) { expanded = false }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(AgyTheme.mint)
                                Text("收起 \(stats.count) 个步骤")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(AgyTheme.textPrimary)
                                if stats.totalSeconds > 0.05 {
                                    Text(String(format: "%.1fs", stats.totalSeconds))
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(AgyTheme.textTertiary)
                                }
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(AgyTheme.textTertiary)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(AgyTheme.surface, in: Capsule())
                            .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 0)

                        if let onInspectTool, !allToolEntries.isEmpty {
                            Button {
                                onInspectTool(ToolInspectPayload(entries: allToolEntries, initialIndex: 0))
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    Text("全屏浏览")
                                }
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(appearance.accent)
                                .padding(.horizontal, 10)
                                .frame(height: 32)
                                .background(appearance.accent.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                ForEach(split.visibleItems) { child in
                    switch child.kind {
                    case .note(let t):
                        HStack(alignment: .center, spacing: 8) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(AgyTheme.textTertiary.opacity(0.65))
                                .frame(width: 2.5, height: 12)
                            Text(t)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(AgyTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 3)
                        .padding(.leading, 2)
                    case .tool(let name, let input, let output, let seconds, let running):
                        ToolCardView(
                            name: name,
                            input: input,
                            output: output,
                            seconds: seconds,
                            running: running,
                            appearance: appearance,
                            onInspect: onInspectTool != nil ? {
                                onInspectTool?(ToolInspectPayload(
                                    entries: allToolEntries,
                                    initialIndex: toolEntryIndex(for: child.id)
                                ))
                            } : nil
                        )
                    default:
                        EmptyView()
                    }
                }
            }
        }
    }
}

// MARK: - 单个工具调用卡片（Stitch 结构化卡片：图标徽章 + 标题与等宽摘要 + 耗时与状态）

struct ToolCardView: View {
    let name: String
    let input: String
    let output: String?
    let seconds: Double?
    let running: Bool
    var appearance: AppearanceSnapshot = .default
    var onInspect: (() -> Void)? = nil

    @State private var expanded = false
    @State private var copiedOutput = false

    var body: some View {
        let detailText = ToolDescribe.detail(name: name, input: input)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            if running {
                                ProgressView()
                                    .scaleEffect(0.62)
                                    .tint(appearance.accent)
                            } else {
                                Image(systemName: ToolDescribe.icon(name))
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(AgyTheme.textSecondary)
                            }
                        }
                        .frame(width: 28, height: 28)
                        .background(AgyTheme.surfacePill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(AgyTheme.hairline, lineWidth: 0.6)
                        )

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(ToolDescribe.title(name))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .lineLimit(1)

                            if !detailText.isEmpty {
                                Text(detailText)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(AgyTheme.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }

                        Spacer(minLength: 4)

                        if let s = seconds {
                            Text(String(format: "%.2fs", s))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(AgyTheme.textTertiary)
                        }

                        if !running {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(AgyTheme.mint)
                        }

                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(AgyTheme.textTertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let onInspect {
                    Button {
                        onInspect()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(appearance.accent)
                            .frame(width: 26, height: 26)
                            .background(appearance.accent.opacity(0.12), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("全屏查看工具详情")
                }
            }
            .padding(.horizontal, 11)

            if expanded {
                Rectangle()
                    .fill(AgyTheme.hairline)
                    .frame(height: 0.6)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        sectionLabel(name)
                        Spacer()
                        if let onInspect {
                            Button {
                                onInspect()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    Text("全屏详情")
                                }
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(appearance.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        if let o = output, !o.isEmpty {
                            Button {
                                UIPasteboard.general.string = o
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                copiedOutput = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copiedOutput = false }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: copiedOutput ? "checkmark" : "doc.on.doc")
                                    Text(copiedOutput ? "已复制" : "复制输出")
                                }
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(copiedOutput ? AgyTheme.mint : AgyTheme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if !input.isEmpty {
                        sectionLabel("参数")
                        Text(input)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(AgyTheme.textPrimary)
                            .textSelection(.enabled)
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AgyTheme.surfaceCodeBody, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(AgyTheme.hairline, lineWidth: 0.6)
                            )
                    }
                    if let o = output, !o.isEmpty {
                        sectionLabel("输出")
                        Text(o)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(AgyTheme.textSecondary)
                            .textSelection(.enabled)
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AgyTheme.surfaceCodeBody, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(AgyTheme.hairline, lineWidth: 0.6)
                            )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
            }
        }
        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(AgyTheme.hairline, lineWidth: 0.75)
        )
    }

    private func sectionLabel(_ s: String) -> some View {
        Text(s)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(AgyTheme.textTertiary)
    }
}
