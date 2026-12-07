import SwiftUI
import UIKit

// MARK: - 富文本渲染

struct MarkdownView: View {
    let text: String
    /// 正在流式输出：用 SwiftUI 渲染保证高度同步、贴底跟手；结束后再切 UIKit 提供选择
    var isLive: Bool = false
    @ObservedObject private var appearance = AppearanceSettings.shared

    var body: some View {
        // MarkdownParser.parse 内置 O(1) NSCache 缓存；直接同步读取可彻底消除
        // 「isLive 从 true 变 false 时 blocks 仍为 [] 导致整条回复瞬间白屏」与
        // 「LazyVStack 滚动缓存未命中先 0 高度占位再撑开导致的整页空白」两类白屏。
        let shown = MarkdownParser.parse(text)
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MDBlock) -> some View {
        switch block {
        case .heading(let level, let t):
            ParagraphView(text: t, isLive: isLive, baseFontSize: headingSize(level), baseBold: level <= 2)
                .padding(.top, level <= 2 ? 14 : 10)

        case .paragraph(let t):
            if let callout = Callout.parse(t) {
                CalloutView(isLive: isLive, callout: callout)
            } else {
                ParagraphView(text: t, isLive: isLive)
            }

        case .bullets(let arr):
            VStack(alignment: .leading, spacing: 11) {
                ForEach(Array(arr.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle()
                            .fill(Color.secondary.opacity(0.55))
                            .frame(width: 5.5, height: 5.5)
                            .offset(y: -3)
                        ParagraphView(text: item, isLive: isLive)
                    }
                }
            }

        case .numbered(let start, let arr):
            VStack(alignment: .leading, spacing: 11) {
                ForEach(Array(arr.enumerated()), id: \.offset) { idx, item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text("\(start + idx).")
                            .font(.system(size: appearance.bodySize, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 20, alignment: .leading)
                        ParagraphView(text: item, isLive: isLive)
                    }
                }
            }

        case .quote(let t):
            if let callout = Callout.parse(t) {
                CalloutView(isLive: isLive, callout: callout)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(appearance.accent.opacity(0.6))
                        .frame(width: 3)
                    ParagraphView(text: t, isLive: isLive, textUIColor: .secondaryLabel)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 2)
            }

        case .code(let lang, let code):
            CodeBlockView(lang: lang, code: code)

        case .math(let tex):
            if LatexToUnicode.canSimplify(tex) {
                Text(LatexToUnicode.convert(tex))
                    .font(.system(size: appearance.mathSize, design: .serif))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 6)
            } else {
                MathView(latex: tex, display: true, fontSize: appearance.mathSize)
                    .frame(maxWidth: .infinity)
            }

        case .table(let headers, let rows):
            TableBlockView(headers: headers, rows: rows)

        case .rule:
            Divider().opacity(0.4).padding(.vertical, 4)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        appearance.headingSize(level)
    }
}

// MARK: - 提示块（[!TIP] / [!NOTE] / [!WARNING]）

struct Callout {
    let kind: String
    let title: String?
    let body: String
    let useAccent: Bool
    let fixedColor: Color
    let icon: String

    static func parse(_ raw: String) -> Callout? {
        let lines = raw.components(separatedBy: "\n")
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces) else { return nil }
        guard first.hasPrefix("[!") , first.hasSuffix("]") else { return nil }
        let kind = String(first.dropFirst(2).dropLast()).uppercased()
        guard ["TIP", "NOTE", "WARNING", "IMPORTANT", "CAUTION"].contains(kind) else { return nil }

        var rest: [String] = Array(lines.dropFirst())
        var title: String? = nil
        if let f = rest.first {
            let ft = f.trimmingCharacters(in: .whitespaces)
            if !ft.isEmpty, ft.hasSuffix("：") || ft.hasSuffix(":") {
                title = String(ft.dropLast())
                rest.removeFirst()
            }
        }
        let body = rest.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        switch kind {
        case "TIP":
            return Callout(kind: kind, title: title, body: body, useAccent: true, fixedColor: .blue, icon: "lightbulb")
        case "WARNING", "CAUTION":
            return Callout(kind: kind, title: title, body: body, useAccent: false, fixedColor: .orange, icon: "exclamationmark.triangle")
        case "IMPORTANT":
            return Callout(kind: kind, title: title, body: body, useAccent: false, fixedColor: .red, icon: "exclamationmark.circle")
        default:
            return Callout(kind: kind, title: title, body: body, useAccent: false, fixedColor: .blue, icon: "info.circle")
        }
    }
}

struct CalloutView: View {
    var isLive: Bool = false
    let callout: Callout
    @ObservedObject private var appearance = AppearanceSettings.shared

    private var tintColor: Color {
        callout.useAccent ? appearance.accent : callout.fixedColor
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(tintColor.opacity(0.75))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: callout.icon)
                        .font(.system(size: 11, weight: .semibold))
                    Text(callout.title ?? callout.kind.capitalized)
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(tintColor)

                if !callout.body.isEmpty {
                    ParagraphView(text: callout.body, isLive: isLive, textUIColor: .secondaryLabel)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 段落：原生 UIKit NSAttributedString 完整保留粗体/标题字重/行内代码/行内公式，混排图片不丢失
struct ParagraphView: View {
    let text: String
    var isLive: Bool = false
    var baseFontSize: CGFloat? = nil
    var baseBold: Bool = false
    var textUIColor: UIColor = .label
    @ObservedObject private var appearance = AppearanceSettings.shared

    private enum ParagraphRun {
        case inline([InlineSeg])
        case image(String)
    }

    private var effectiveBodySize: CGFloat { baseFontSize ?? appearance.bodySize }

    private var segs: [InlineSeg] { InlineParser.parse(text) }

    private var hasImage: Bool {
        segs.contains { if case .image = $0 { return true } else { return false } }
    }

    private var runs: [ParagraphRun] {
        var out: [ParagraphRun] = []
        var buf: [InlineSeg] = []
        func flush() {
            let meaningful = buf.contains { seg in
                switch seg {
                case .text(let t, _, _): return !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                case .math: return true
                case .image: return false
                }
            }
            if meaningful {
                out.append(.inline(buf))
            }
            buf.removeAll()
        }
        for seg in segs {
            if case .image(let p) = seg {
                flush()
                out.append(.image(p))
            } else {
                buf.append(seg)
            }
        }
        flush()
        return out
    }

    private func makeSwiftUIAttributed(_ inputSegs: [InlineSeg]) -> AttributedString {
        var out = AttributedString()
        let bodyPt = effectiveBodySize
        let codePt = appearance.inlineCodeSize
        let mathPt = appearance.mathSize
        let accent = appearance.accent
        for seg in inputSegs {
            switch seg {
            case .text(let t, let bold, let code):
                var a = AttributedString(t)
                if code {
                    a.font = .system(size: codePt, design: .monospaced)
                    a.foregroundColor = accent
                    a.backgroundColor = Color(.secondarySystemBackground)
                } else {
                    let weight: Font.Weight = baseBold ? .bold : (bold ? .semibold : .regular)
                    a.font = .system(size: bodyPt, weight: weight)
                }
                out.append(a)
            case .math(let tex):
                var a = AttributedString(LatexToUnicode.convert(tex))
                a.font = .system(size: mathPt, design: .serif)
                out.append(a)
            case .image:
                continue
            }
        }
        return out
    }

    /// 直接构建原生 UIKit NSMutableAttributedString，彻底避免 SwiftUI AttributedString 转 NSAttributedString 丢失字重/代码/公式样式
    private func makeNSAttributed(_ inputSegs: [InlineSeg], lineGap: CGFloat = 6) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let bodyPt = effectiveBodySize
        let codePt = appearance.inlineCodeSize
        let mathPt = appearance.mathSize
        let accentUI = appearance.accentUIColor
        let codeBgUI = UIColor.secondarySystemBackground

        let baseSerifDesc = UIFont.systemFont(ofSize: mathPt).fontDescriptor
        let serifDesc = baseSerifDesc.withDesign(.serif) ?? baseSerifDesc
        let mathFont = UIFont(descriptor: serifDesc, size: mathPt)
        let codeFont = UIFont.monospacedSystemFont(ofSize: codePt, weight: .regular)

        for seg in inputSegs {
            switch seg {
            case .text(let t, let bold, let code):
                if code {
                    out.append(NSAttributedString(string: t, attributes: [
                        .font: codeFont,
                        .foregroundColor: accentUI,
                        .backgroundColor: codeBgUI,
                    ]))
                } else {
                    let weight: UIFont.Weight = baseBold ? .bold : (bold ? .semibold : .regular)
                    let font = UIFont.systemFont(ofSize: bodyPt, weight: weight)
                    out.append(NSAttributedString(string: t, attributes: [
                        .font: font,
                        .foregroundColor: textUIColor,
                    ]))
                }
            case .math(let tex):
                let uni = LatexToUnicode.convert(tex)
                out.append(NSAttributedString(string: uni, attributes: [
                    .font: mathFont,
                    .foregroundColor: textUIColor,
                ]))
            case .image:
                continue
            }
        }

        if lineGap > 0 && out.length > 0 {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineGap
            style.paragraphSpacing = 7
            out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        }
        return out
    }

    @ViewBuilder
    private func inlineRunView(_ runSegs: [InlineSeg]) -> some View {
        if isLive {
            Text(makeSwiftUIAttributed(runSegs))
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            SelectableText(
                attributed: makeNSAttributed(runSegs, lineGap: 6),
                fallbackFontSize: effectiveBodySize,
                tintColor: appearance.accentUIColor
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        if hasImage {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
                    switch run {
                    case .inline(let runSegs):
                        inlineRunView(runSegs)
                    case .image(let path):
                        AuthImage(path: path, maxWidth: 260, maxHeight: 320, corner: 10)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            inlineRunView(segs)
        }
    }

    @ViewBuilder
    private func segView(_ seg: InlineSeg) -> some View {
        switch seg {
        case .text(let t, let bold, let code):
            if code {
                Text(t)
                    .font(.system(size: appearance.inlineCodeSize, design: .monospaced))
                    .foregroundStyle(appearance.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                Text(t)
                    .font(.system(size: effectiveBodySize, weight: (bold || baseBold) ? .semibold : .regular))
            }

        case .math(let tex):
            MathView(latex: tex, display: false, fontSize: appearance.mathSize)

        case .image(let path):
            AuthImage(path: path, maxWidth: 260, maxHeight: 320, corner: 10)
        }
    }
}

// MARK: - 代码块

struct CodeBlockView: View {
    let lang: String
    let code: String
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var copied = false
    @State private var previewContent: WebPreviewContent? = nil

    private var previewKind: WebPreviewContent? {
        let low = lang.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if low == "svg" || trimmed.hasPrefix("<svg") {
            return .svg(code: code, title: "SVG 实时预览")
        }
        if low == "html" || low == "htm" || trimmed.hasPrefix("<!doctype html") || trimmed.hasPrefix("<html") {
            return .html(code: code, title: "HTML 实时预览")
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(lang.isEmpty ? "CODE" : lang.uppercased())
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                if let p = previewKind {
                    Button {
                        previewContent = p
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "play.rectangle.fill")
                            Text("预览")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appearance.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(appearance.accent.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        Text(copied ? "已复制" : "复制")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.035))

            Divider().opacity(0.35)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: appearance.codeBlockSize, design: .monospaced))
                    .lineSpacing(3)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .background(Color(.secondarySystemBackground).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color(.separator).opacity(0.24), lineWidth: 0.5)
        )
        .sheet(item: $previewContent) { c in
            WebPreviewSheet(content: c)
        }
    }
}

// MARK: - 带鉴权的图片

struct AuthImage: View {
    let path: String
    /// 只传了文件名时，用它拼 /api/files?id=&name=
    var taskId: String? = nil
    /// 最大展示宽度（默认铺满可用宽度）
    var maxWidth: CGFloat = .infinity
    /// 最大展示高度：长图压到这条线以下，防止一图占几屏空白
    var maxHeight: CGFloat = 460
    var corner: CGFloat = 12
    /// 列表里用缩略图，点开才拉原图
    var thumbWidth: Int = 720
    /// 是否启用图片自身的长按菜单（嵌套在含气泡菜单的 List 行内时需关闭，避免抢占整行上下文菜单）
    var enableContextMenu: Bool = true

    @State private var image: UIImage?
    @State private var loading = true
    @State private var showFull = false

    @ViewBuilder
    private func imagePreview(_ img: UIImage) -> some View {
        let base = Image(uiImage: img)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
            .onTapGesture { showFull = true }

        if enableContextMenu {
            base.contextMenu {
                Button {
                    UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                } label: {
                    Label("保存到相册", systemImage: "square.and.arrow.down")
                }
            }
        } else {
            base
        }
    }

    var body: some View {
        Group {
            if let img = image {
                imagePreview(img)
            } else if loading {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
                    .frame(maxWidth: maxWidth == .infinity ? 220 : maxWidth, alignment: .leading)
                    .frame(height: 120)
                    .overlay(ProgressView().scaleEffect(0.85))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                    Text((path as NSString).lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .frame(height: 46)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
        .task(id: "\(APIClient.shared.baseURLString)|\(taskId ?? "")|\(path)") {
            let currentBase = APIClient.shared.baseURLString
            // 内存缓存命中：同步取出，不闪 loading
            if let hit = ImageCache.shared.get(path, taskId: taskId, base: currentBase) {
                image = hit
                loading = false
                return
            }
            image = nil
            loading = true
            let isBareName = !path.contains("/")
            let img: UIImage?
            if isBareName, let tid = taskId {
                img = await APIClient.shared.loadTaskImage(taskId: tid, name: path, width: thumbWidth)
            } else {
                img = await APIClient.shared.loadImage(path: path, width: thumbWidth)
            }
            if let img { ImageCache.shared.set(img, for: path, taskId: taskId, base: currentBase) }
            await MainActor.run {
                image = img
                loading = false
            }
        }
        .fullScreenCover(isPresented: $showFull) {
            ZStack {
                Color.black.ignoresSafeArea()
                if let img = image {
                    Image(uiImage: img).resizable().scaledToFit()
                }
                VStack {
                    HStack {
                        Button {
                            if let img = image {
                                UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                            }
                            showFull = false
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .padding(.leading, 16)
                        .padding(.top, 10)
                        Spacer()
                        Button { showFull = false } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .padding(.trailing, 16)
                        .padding(.top, 10)
                    }
                    Spacer()
                }
            }
        }
    }
}

// MARK: - 原生 GFM 表格渲染

struct TableBlockView: View {
    let headers: [String]
    let rows: [[String]]
    @ObservedObject private var appearance = AppearanceSettings.shared

    private var cellFontSize: CGFloat {
        (13.5 * appearance.scale).rounded(.toNearestOrAwayFromZero)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { idx, cell in
                        Text(cell)
                            .font(.system(size: cellFontSize, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: 96, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                        if idx < headers.count - 1 {
                            Divider().opacity(0.35)
                        }
                    }
                }
                .background(Color(.secondarySystemBackground))

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    Divider().opacity(0.35)
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(0..<headers.count, id: \.self) { cIdx in
                            let val = cIdx < row.count ? row[cIdx] : ""
                            Text(val)
                                .font(.system(size: cellFontSize))
                                .foregroundStyle(.primary)
                                .frame(minWidth: 96, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                            if cIdx < headers.count - 1 {
                                Divider().opacity(0.25)
                            }
                        }
                    }
                    .background(rIdx % 2 == 1 ? Color(.secondarySystemBackground).opacity(0.35) : Color.clear)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color(.separator).opacity(0.35), lineWidth: 0.6)
            )
        }
    }
}
