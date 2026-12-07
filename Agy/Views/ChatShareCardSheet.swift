import SwiftUI
import UIKit

/// 带真实完成回调的相册保存助手（避免静默丢弃权限拒绝/写入失败错误）
private final class PhotoAlbumSaver: NSObject {
    private static var active: [ObjectIdentifier: PhotoAlbumSaver] = [:]
    private let completion: (Error?) -> Void

    init(completion: @escaping (Error?) -> Void) {
        self.completion = completion
    }

    func save(_ image: UIImage) {
        Self.active[ObjectIdentifier(self)] = self
        UIImageWriteToSavedPhotosAlbum(image, self, #selector(handleSave(_:didFinishSavingWithError:contextInfo:)), nil)
    }

    @objc private func handleSave(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer?) {
        let cb = completion
        Self.active.removeValue(forKey: ObjectIdentifier(self))
        DispatchQueue.main.async {
            cb(error)
        }
    }
}

/// 对标 OpenMinis ChatShareSelectionView + ChatTurnScreenshot：
/// 自由勾选对话回合，使用 iOS 16 原生 ImageRenderer 生成高清品牌长图，一键保存相册或分享。
struct ChatShareCardSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = AppearanceSettings.shared

    struct ShareTurn: Identifiable {
        let id = UUID()
        let index: Int
        let userText: String
        let assistantText: String
        let toolCount: Int
    }

    @State private var selectedIds: Set<UUID> = []
    @State private var includeBranding = true
    @State private var darkPoster = false
    @State private var shareImageURL: URL? = nil
    @State private var isRendering = false
    @State private var turns: [ShareTurn] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if turns.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 32))
                            .foregroundStyle(.tertiary)
                        Text("当前会话暂无可分享的完整问答回合")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // 顶部快捷操作栏（横向可滚动，防止 iPhone SE 等窄屏按钮拥挤截断）
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Button("最近一轮") {
                                if let last = turns.last { selectedIds = [last.id] }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("全选 (\(turns.count))") {
                                selectedIds = Set(turns.map(\.id))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                darkPoster.toggle()
                            } label: {
                                Label(darkPoster ? "深色卡片" : "浅色卡片", systemImage: darkPoster ? "moon.fill" : "sun.max.fill")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                includeBranding.toggle()
                            } label: {
                                Label(includeBranding ? "显示底栏" : "隐藏底栏", systemImage: includeBranding ? "checkmark.square.fill" : "square")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    Divider().opacity(0.4)

                    List {
                        ForEach(turns) { turn in
                            let picked = selectedIds.contains(turn.id)
                            Button {
                                if picked { selectedIds.remove(turn.id) } else { selectedIds.insert(turn.id) }
                            } label: {
                                HStack(alignment: .top, spacing: 11) {
                                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 20))
                                        .foregroundStyle(picked ? appearance.accent : Color(.tertiaryLabel))
                                        .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(turn.userText.isEmpty ? "（附件提问）" : turn.userText)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)

                                        if !turn.assistantText.isEmpty {
                                            Text(turn.assistantText)
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(3)
                                        }

                                        if turn.toolCount > 0 {
                                            Text("含 \(turn.toolCount) 次工具调用")
                                                .font(.system(size: 11))
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)

                    // 底部操作栏（显式强调色 + 自适应前景色，彻底消除极简灰深色模式白底白字）
                    HStack(spacing: 12) {
                        Button {
                            renderAndSaveToPhotos()
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedTurns.isEmpty || isRendering)
                        .opacity(selectedTurns.isEmpty || isRendering ? 0.5 : 1)

                        Button {
                            renderAndShare()
                        } label: {
                            Group {
                                if isRendering {
                                    ProgressView().tint(appearance.onAccent)
                                } else {
                                    Label("分享长图 (\(selectedTurns.count))", systemImage: "square.and.arrow.up")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(appearance.onAccent)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(appearance.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedTurns.isEmpty || isRendering)
                        .opacity(selectedTurns.isEmpty || isRendering ? 0.5 : 1)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                }
            }
            .navigationTitle("生成分享长图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                turns = extractTurns()
                if let last = turns.last {
                    selectedIds = [last.id]
                }
            }
            .sheet(isPresented: Binding(
                get: { shareImageURL != nil },
                set: { if !$0 { shareImageURL = nil } }
            )) {
                if let url = shareImageURL {
                    ActivityShareSheet(items: [url])
                }
            }
        }
    }

    private var selectedTurns: [ShareTurn] {
        turns.filter { selectedIds.contains($0.id) }
    }

    private func extractTurns() -> [ShareTurn] {
        var out: [ShareTurn] = []
        var curUser: String? = nil
        var curAsst: [String] = []
        var curTools = 0

        func flush() {
            guard let u = curUser else { return }
            let a = curAsst.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty || !a.isEmpty {
                out.append(ShareTurn(index: out.count + 1, userText: u, assistantText: a, toolCount: curTools))
            }
            curUser = nil
            curAsst = []
            curTools = 0
        }

        for it in state.items {
            switch it.kind {
            case .user(let text, _, let paths):
                flush()
                if text.isEmpty && !paths.isEmpty {
                    curUser = "已发送 \(paths.count) 个附件"
                } else {
                    curUser = text
                }
            case .assistant(let text):
                if curUser == nil { curUser = "" }
                curAsst.append(text)
            case .tool:
                curTools += 1
            default:
                break
            }
        }
        flush()
        return out
    }

    /// 限制单张长图最大回合数与总字符预算，防止超长会话位图爆内存崩溃
    private func cappedTurnsForPoster(_ source: [ShareTurn]) -> (turns: [ShareTurn], truncated: Bool) {
        let maxTurns = 15
        let maxTotalChars = 12_000
        var out: [ShareTurn] = []
        var used = 0
        var truncated = source.count > maxTurns

        for turn in source.prefix(maxTurns) {
            let remain = maxTotalChars - used
            if remain <= 200 {
                truncated = true
                break
            }
            let u = turn.userText.count > 800 ? String(turn.userText.prefix(800)) + "…" : turn.userText
            let aBudget = max(400, min(3200, remain - u.count))
            let a: String
            if turn.assistantText.count > aBudget {
                a = String(turn.assistantText.prefix(aBudget)) + "\n\n……（单轮较长已节选）"
                truncated = true
            } else {
                a = turn.assistantText
            }
            out.append(ShareTurn(index: turn.index, userText: u, assistantText: a, toolCount: turn.toolCount))
            used += u.count + a.count
        }
        return (out, truncated)
    }

    @MainActor
    private func renderCardImage() -> UIImage? {
        let capped = cappedTurnsForPoster(selectedTurns)
        let cardView = SharePosterView(
            title: state.currentSession.map { state.title(of: $0) } ?? "Antigravity 对话",
            modelName: state.currentModelName,
            turns: capped.turns,
            truncatedNotice: capped.truncated,
            includeBranding: includeBranding,
            darkTheme: darkPoster,
            accentTheme: appearance.accentTheme
        )
        .environment(\.colorScheme, darkPoster ? .dark : .light)

        let renderer = ImageRenderer(content: cardView)
        renderer.scale = 2.0
        return renderer.uiImage
    }

    private func renderAndSaveToPhotos() {
        guard !isRendering else { return }
        isRendering = true
        Task { @MainActor in
            await Task.yield()
            guard let img = renderCardImage() else {
                isRendering = false
                state.showToast("长图渲染失败")
                return
            }
            let saver = PhotoAlbumSaver { err in
                isRendering = false
                if let err {
                    state.showToast("保存相册失败，请检查相册写入权限（\(err.localizedDescription)）")
                } else {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    state.showToast("已保存高清长图到相册")
                    dismiss()
                }
            }
            saver.save(img)
        }
    }

    private func renderAndShare() {
        guard !isRendering else { return }
        isRendering = true
        Task { @MainActor in
            await Task.yield()
            guard let img = renderCardImage() else {
                isRendering = false
                state.showToast("长图渲染失败")
                return
            }
            let png = await Task.detached(priority: .userInitiated) {
                img.pngData()
            }.value
            isRendering = false
            guard let png else {
                state.showToast("长图编码失败")
                return
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Antigravity_Share_\(Int(Date().timeIntervalSince1970)).png")
            do {
                try png.write(to: url, options: .atomic)
                shareImageURL = url
            } catch {
                state.showToast("导出失败：\(error.localizedDescription)")
            }
        }
    }
}

/// 离屏渲染的精美长图海报布局（同步支持 Markdown + 行内数学公式 Unicode 化 + 主题强调色 + 浅/深双色方案）
private struct SharePosterView: View {
    let title: String
    let modelName: String
    let turns: [ChatShareCardSheet.ShareTurn]
    let truncatedNotice: Bool
    let includeBranding: Bool
    let darkTheme: Bool
    let accentTheme: AccentTheme

    private var posterAccent: Color {
        if accentTheme == .graphite {
            return darkTheme ? Color(red: 0.86, green: 0.88, blue: 0.92) : Color(red: 0.18, green: 0.20, blue: 0.24)
        }
        return accentTheme.color
    }

    private var bgColor: Color { darkTheme ? Color(red: 0.09, green: 0.10, blue: 0.12) : Color.white }
    private var primaryInk: Color { darkTheme ? Color(red: 0.93, green: 0.94, blue: 0.96) : Color(red: 0.12, green: 0.13, blue: 0.16) }
    private var secondaryInk: Color { darkTheme ? Color(red: 0.62, green: 0.65, blue: 0.72) : Color(red: 0.45, green: 0.47, blue: 0.52) }
    private var codeBg: Color { darkTheme ? Color.white.opacity(0.08) : Color(red: 0.95, green: 0.96, blue: 0.98) }
    private var bubbleBg: Color { darkTheme ? posterAccent.opacity(0.22) : posterAccent.opacity(0.11) }
    private var bubbleInk: Color { darkTheme ? Color.white : Color(red: 0.08, green: 0.12, blue: 0.22) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image("AppLogo")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(primaryInk)
                        .lineLimit(2)
                    Text(modelName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(secondaryInk)
                }
                Spacer()
            }

            Divider().opacity(darkTheme ? 0.25 : 0.35)

            ForEach(turns) { turn in
                VStack(alignment: .leading, spacing: 12) {
                    if !turn.userText.isEmpty {
                        HStack {
                            Spacer(minLength: 36)
                            Text(turn.userText)
                                .font(.system(size: 14.5, weight: .medium))
                                .lineSpacing(3)
                                .foregroundStyle(bubbleInk)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(bubbleBg)
                                )
                        }
                    }

                    if !turn.assistantText.isEmpty {
                        posterMarkdown(turn.assistantText)
                    }
                }
                if turn.id != turns.last?.id {
                    Divider().opacity(darkTheme ? 0.18 : 0.25)
                }
            }

            if truncatedNotice {
                Text("提示：因所选对话较长，海报已自动节选关键内容以保证清晰度。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(secondaryInk)
            }

            if includeBranding {
                Divider().opacity(darkTheme ? 0.25 : 0.35)
                HStack {
                    Text("Generated with Antigravity")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(secondaryInk)
                    Spacer()
                    Text(Date().formatted(date: .abbreviated, time: .shortened))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(secondaryInk.opacity(0.85))
                }
            }
        }
        .padding(22)
        .frame(width: 410)
        .background(bgColor)
    }

    @ViewBuilder
    private func posterMarkdown(_ raw: String) -> some View {
        let blocks = MarkdownParser.parse(raw)
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let lvl, let t):
                    posterInline(t, size: lvl <= 2 ? 16.5 : 15, weight: .bold)
                        .padding(.top, 4)
                case .paragraph(let t):
                    posterInline(t, size: 14.5, weight: .regular)
                case .bullets(let arr):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(arr.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 7) {
                                Text("•")
                                    .font(.system(size: 14.5, weight: .bold))
                                    .foregroundStyle(secondaryInk)
                                posterInline(item, size: 14, weight: .regular)
                            }
                        }
                    }
                case .numbered(let start, let arr):
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(arr.enumerated()), id: \.offset) { idx, item in
                            HStack(alignment: .top, spacing: 7) {
                                Text("\(start + idx).")
                                    .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(secondaryInk)
                                posterInline(item, size: 14, weight: .regular)
                            }
                        }
                    }
                case .quote(let t):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5).fill(posterAccent.opacity(0.65)).frame(width: 3)
                        posterInline(t, size: 13.5, weight: .regular, color: secondaryInk)
                    }
                case .code(let lang, let code):
                    VStack(alignment: .leading, spacing: 4) {
                        if !lang.isEmpty {
                            Text(lang.uppercased())
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(secondaryInk)
                        }
                        Text(String(code.prefix(1200)))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(primaryInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(codeBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                case .math(let tex):
                    Text(LatexToUnicode.convert(tex))
                        .font(.system(size: 15, design: .serif))
                        .foregroundStyle(primaryInk)
                case .table(let headers, let rows):
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headers.joined(separator: " | "))
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(primaryInk)
                        ForEach(Array(rows.prefix(8).enumerated()), id: \.offset) { _, r in
                            Text(r.joined(separator: " | "))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(secondaryInk)
                        }
                    }
                    .padding(8)
                    .background(codeBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                case .rule:
                    Divider().opacity(0.3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func posterInline(_ text: String, size: CGFloat, weight: Font.Weight, color: Color? = nil) -> some View {
        let segs = InlineParser.parse(text)
        var out = AttributedString()
        let baseColor = color ?? primaryInk
        for seg in segs {
            switch seg {
            case .text(let t, let bold, let code):
                var a = AttributedString(t)
                if code {
                    a.font = .system(size: max(11.5, size - 1.5), design: .monospaced)
                    a.foregroundColor = posterAccent
                    a.backgroundColor = codeBg
                } else {
                    a.font = .system(size: size, weight: bold ? .semibold : weight)
                    a.foregroundColor = baseColor
                }
                out.append(a)
            case .math(let tex):
                var a = AttributedString(LatexToUnicode.convert(tex))
                a.font = .system(size: size + 0.5, design: .serif)
                a.foregroundColor = baseColor
                out.append(a)
            case .image(let p):
                var a = AttributedString("[\((p as NSString).lastPathComponent)]")
                a.font = .system(size: max(11.5, size - 1.5), design: .monospaced)
                a.foregroundColor = secondaryInk
                out.append(a)
            }
        }
        return Text(out)
            .lineSpacing(4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
