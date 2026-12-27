import SwiftUI
import UIKit

// MARK: - 富文本渲染（Stitch Obsidian Studio 排版 + 零订阅 O(1) 富文本缓存）

struct MarkdownView: View {
    let text: String
    /// 正在流式输出：用 SwiftUI 渲染保证高度同步、贴底跟手；结束后再切 UIKit 提供选择
    var isLive: Bool = false
    var appearance: AppearanceSnapshot = .default

    var body: some View {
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
            ParagraphView(
                text: t,
                isLive: isLive,
                baseFontSize: appearance.headingSize(level),
                baseBold: level <= 2,
                appearance: appearance
            )
            .padding(.top, level <= 2 ? 12 : 8)

        case .paragraph(let t):
            if let callout = Callout.parse(t) {
                CalloutView(isLive: isLive, callout: callout, appearance: appearance)
            } else {
                ParagraphView(text: t, isLive: isLive, appearance: appearance)
            }

        case .bullets(let arr):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(arr.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 9) {
                        Circle()
                            .fill(AgyTheme.textTertiary)
                            .frame(width: 5, height: 5)
                            .padding(.top, max(6, (appearance.bodySize * 0.45).rounded()))
                        ParagraphView(text: item, isLive: isLive, appearance: appearance)
                    }
                }
            }

        case .numbered(let start, let arr):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(arr.enumerated()), id: \.offset) { idx, item in
                    HStack(alignment: .top, spacing: 9) {
                        Text("\(start + idx).")
                            .font(.system(size: appearance.bodySize - 0.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AgyTheme.textSecondary)
                            .frame(minWidth: 22, alignment: .leading)
                            .padding(.top, 0.5)
                        ParagraphView(text: item, isLive: isLive, appearance: appearance)
                    }
                }
            }

        case .quote(let t):
            if let callout = Callout.parse(t) {
                CalloutView(isLive: isLive, callout: callout, appearance: appearance)
            } else {
                ParagraphView(
                    text: t,
                    isLive: isLive,
                    textUIColor: AgyTheme.textSecondaryUI,
                    textColorTag: "sec",
                    appearance: appearance
                )
                .foregroundStyle(AgyTheme.textSecondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(appearance.accent.opacity(0.65))
                        .frame(width: 2.5)
                }
                .padding(.vertical, 2)
            }

        case .code(let lang, let code):
            CodeBlockView(lang: lang, code: code, appearance: appearance)

        case .math(let tex):
            if LatexToUnicode.canSimplify(tex) {
                Text(LatexToUnicode.convert(tex))
                    .font(.system(size: appearance.mathSize, design: .serif))
                    .foregroundStyle(AgyTheme.textPrimary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 6)
            } else {
                MathView(latex: tex, display: true, fontSize: appearance.mathSize)
                    .frame(maxWidth: .infinity)
            }

        case .table(let headers, let rows):
            TableBlockView(headers: headers, rows: rows, appearance: appearance)

        case .rule:
            Rectangle()
                .fill(AgyTheme.hairline)
                .frame(height: 0.6)
                .padding(.vertical, 6)
        }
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
        guard first.hasPrefix("[!"), first.hasSuffix("]") else { return nil }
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
            return Callout(kind: kind, title: title, body: body, useAccent: true, fixedColor: AgyTheme.emberCoral, icon: "lightbulb")
        case "WARNING", "CAUTION":
            return Callout(kind: kind, title: title, body: body, useAccent: false, fixedColor: AgyTheme.amber, icon: "exclamationmark.triangle")
        case "IMPORTANT":
            return Callout(kind: kind, title: title, body: body, useAccent: false, fixedColor: AgyTheme.crimson, icon: "exclamationmark.circle")
        default:
            return Callout(kind: kind, title: title, body: body, useAccent: false, fixedColor: .blue, icon: "info.circle")
        }
    }
}

struct CalloutView: View {
    var isLive: Bool = false
    let callout: Callout
    var appearance: AppearanceSnapshot = .default

    private var tintColor: Color {
        callout.useAccent ? appearance.accent : callout.fixedColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: callout.icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(callout.title ?? callout.kind.capitalized)
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(tintColor)

            if !callout.body.isEmpty {
                ParagraphView(
                    text: callout.body,
                    isLive: isLive,
                    textUIColor: AgyTheme.textSecondaryUI,
                    textColorTag: "sec",
                    appearance: appearance
                )
                .foregroundStyle(AgyTheme.textSecondary)
            }
        }
        .padding(.vertical, 1)
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(tintColor.opacity(0.85))
                .frame(width: 2.5)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AgyTheme.hairline, lineWidth: 0.7)
        )
    }
}

/// 段落富文本缓存：避免历史消息滚动/重绘时重复构建 NSAttributedString / AttributedString 与链接检测
private enum ParagraphAttrCache {
    static let cache: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 600
        c.totalCostLimit = 10 * 1024 * 1024
        return c
    }()

    final class SwiftUIAttrBox: NSObject {
        let value: AttributedString
        init(_ v: AttributedString) { self.value = v }
    }

    static let swiftUICache: NSCache<NSString, SwiftUIAttrBox> = {
        let c = NSCache<NSString, SwiftUIAttrBox>()
        c.countLimit = 600
        c.totalCostLimit = 10 * 1024 * 1024
        return c
    }()

    static let linkDetector: NSDataDetector? = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}

/// 段落：原生 UIKit NSAttributedString 完整保留粗体/标题字重/行内代码/行内公式，混排图片不丢失
struct ParagraphView: View {
    let text: String
    var isLive: Bool = false
    var baseFontSize: CGFloat? = nil
    var baseBold: Bool = false
    var textUIColor: UIColor = AgyTheme.textPrimaryUI
    var textColorTag: String = "pri"
    var appearance: AppearanceSnapshot = .default

    private enum ParagraphRun {
        case inline([InlineSeg])
        case image(String)
    }

    private var effectiveBodySize: CGFloat { baseFontSize ?? appearance.bodySize }

    private func buildRuns(from segs: [InlineSeg]) -> [ParagraphRun] {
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

    private func makeSwiftUIAttributed(_ inputSegs: [InlineSeg], cacheKey: String? = nil, detectLinks: Bool = false) -> AttributedString {
        if let cacheKey, let hit = ParagraphAttrCache.swiftUICache.object(forKey: cacheKey as NSString) {
            return hit.value
        }

        var out = AttributedString()
        let bodyPt = effectiveBodySize
        let codePt = appearance.inlineCodeSize
        let mathPt = appearance.mathSize
        let accent = appearance.accent
        for seg in inputSegs {
            switch seg {
            case .text(let t, let bold, let code):
                var a = AttributedString(code ? " \(t) " : t)
                if code {
                    a.font = .system(size: codePt, weight: .medium, design: .monospaced)
                    a.foregroundColor = accent
                    a.backgroundColor = AgyTheme.inlineCodeBg
                } else {
                    let weight: Font.Weight = baseBold ? .bold : (bold ? .semibold : .regular)
                    a.font = .system(size: bodyPt, weight: weight)
                    if detectLinks,
                       (t.contains("://") || t.contains("www.") || t.contains("mailto:")),
                       let detector = ParagraphAttrCache.linkDetector {
                        let ns = t as NSString
                        let matches = detector.matches(in: t, options: [], range: NSRange(location: 0, length: ns.length))
                        for m in matches {
                            guard let url = m.url,
                                  let strRange = Range(m.range, in: t),
                                  let lower = AttributedString.Index(strRange.lowerBound, within: a),
                                  let upper = AttributedString.Index(strRange.upperBound, within: a) else { continue }
                            a[lower..<upper].link = url
                            a[lower..<upper].foregroundColor = accent
                        }
                    }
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
        if let cacheKey {
            ParagraphAttrCache.swiftUICache.setObject(ParagraphAttrCache.SwiftUIAttrBox(out), forKey: cacheKey as NSString)
        }
        return out
    }

    private func cacheKey(for rawKey: String) -> String {
        let bp = Int((effectiveBodySize * 10).rounded())
        return "\(bp)|\(baseBold ? 1 : 0)|\(appearance.fontScale.rawValue)|\(appearance.accentTheme.rawValue)|\(textColorTag)|\(rawKey)"
    }

    /// 直接构建原生 UIKit NSMutableAttributedString（带 O(1) 缓存），保留全部字重/行内代码/公式样式并自适应深浅色
    private func makeNSAttributed(_ inputSegs: [InlineSeg], cacheKey: String?, lineGap: CGFloat = 5.5) -> NSAttributedString {
        if let cacheKey, let hit = ParagraphAttrCache.cache.object(forKey: cacheKey as NSString) {
            return hit
        }

        let out = NSMutableAttributedString()
        let bodyPt = effectiveBodySize
        let codePt = appearance.inlineCodeSize
        let mathPt = appearance.mathSize
        let accentUI = appearance.accentUIColor
        let codeBgUI = AgyTheme.inlineCodeBgUI

        let regularFont = UIFont.systemFont(ofSize: bodyPt, weight: baseBold ? .bold : .regular)
        let boldFont = UIFont.systemFont(ofSize: bodyPt, weight: baseBold ? .bold : .semibold)
        let codeFont = UIFont.monospacedSystemFont(ofSize: codePt, weight: .medium)
        var mathFont: UIFont? = nil

        for seg in inputSegs {
            switch seg {
            case .text(let t, let bold, let code):
                if code {
                    out.append(NSAttributedString(string: " \(t) ", attributes: [
                        .font: codeFont,
                        .foregroundColor: accentUI,
                        .backgroundColor: codeBgUI,
                    ]))
                } else {
                    out.append(NSAttributedString(string: t, attributes: [
                        .font: bold ? boldFont : regularFont,
                        .foregroundColor: textUIColor,
                    ]))
                }
            case .math(let tex):
                if mathFont == nil {
                    let baseSerifDesc = UIFont.systemFont(ofSize: mathPt).fontDescriptor
                    let serifDesc = baseSerifDesc.withDesign(.serif) ?? baseSerifDesc
                    mathFont = UIFont(descriptor: serifDesc, size: mathPt)
                }
                let uni = LatexToUnicode.convert(tex)
                out.append(NSAttributedString(string: uni, attributes: [
                    .font: mathFont!,
                    .foregroundColor: textUIColor,
                ]))
            case .image:
                continue
            }
        }

        if lineGap > 0 && out.length > 0 {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = lineGap
            style.paragraphSpacing = 6
            out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        }

        let immutable = NSAttributedString(attributedString: out)
        if let cacheKey {
            ParagraphAttrCache.cache.setObject(immutable, forKey: cacheKey as NSString, cost: out.length * 4)
        }
        return immutable
    }

    @ViewBuilder
    private func inlineRunView(_ runSegs: [InlineSeg], rawCacheSource: String?) -> some View {
        if isLive {
            Text(makeSwiftUIAttributed(runSegs, cacheKey: nil, detectLinks: false))
                .foregroundStyle(Color(uiColor: textUIColor))
                .lineSpacing(5.5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if #available(iOS 16.0, *) {
            let key = rawCacheSource.map { cacheKey(for: $0) }
            SelectableText(
                attributed: makeNSAttributed(runSegs, cacheKey: key, lineGap: 5.5),
                fallbackFontSize: effectiveBodySize,
                tintColor: appearance.accentUIColor,
                isPreNormalized: true,
                measurementCacheKey: (rawCacheSource?.count ?? 9999) <= 1800 ? key : nil
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // iOS 15 零 UITextView 高性能路径：缓存 AttributedString + 原生可点击链接，彻底消灭每屏十余个 UITextView 引发的滚动卡顿与高度重排跳帧
            let key = rawCacheSource.map { "su|\(cacheKey(for: $0))" }
            Text(makeSwiftUIAttributed(runSegs, cacheKey: key, detectLinks: true))
                .foregroundStyle(Color(uiColor: textUIColor))
                .lineSpacing(5.5)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    var body: some View {
        let parsedSegs = InlineParser.parse(text)
        let containsImg = parsedSegs.contains { if case .image = $0 { return true } else { return false } }
        if containsImg {
            let runs = buildRuns(from: parsedSegs)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(runs.enumerated()), id: \.offset) { idx, run in
                    switch run {
                    case .inline(let runSegs):
                        inlineRunView(runSegs, rawCacheSource: "\(text)#\(idx)")
                    case .image(let path):
                        AuthImage(path: path, maxWidth: 260, maxHeight: 320, corner: 12)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            inlineRunView(parsedSegs, rawCacheSource: text)
        }
    }
}

// MARK: - 代码块（Stitch 单框双层结构：大写等宽语言顶栏 + 高对比代码体 + 一键复制/预览）

struct CodeBlockView: View {
    let lang: String
    let code: String
    var appearance: AppearanceSnapshot = .default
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
                    .tracking(0.6)
                    .foregroundStyle(AgyTheme.textSecondary)
                Spacer()
                if let p = previewKind {
                    Button {
                        previewContent = p
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("预览")
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appearance.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(appearance.accent.opacity(0.13), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    UIPasteboard.general.string = code
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(copied ? "已复制" : "复制")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copied ? AgyTheme.mint : AgyTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(AgyTheme.surfaceCodeHeader)

            Rectangle()
                .fill(AgyTheme.hairline)
                .frame(height: 0.6)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: appearance.codeBlockSize, design: .monospaced))
                    .lineSpacing(3.5)
                    .foregroundStyle(AgyTheme.textPrimary)
                    .textSelection(.enabled)
                    .padding(13)
            }
            .background(AgyTheme.surfaceCodeBody)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(AgyTheme.hairline, lineWidth: 0.75)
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

    private var normalizedPath: String {
        APIClient.normalizeImageTarget(path)
    }

    private var displayName: String {
        let target = normalizedPath
        if let url = APIClient.remoteHTTPURL(from: target) {
            let last = url.lastPathComponent
            if !last.isEmpty && last != "/" { return last }
            return url.host ?? target
        }
        return (target as NSString).lastPathComponent
    }

    @ViewBuilder
    private func imagePreview(_ img: UIImage) -> some View {
        let base = Image(uiImage: img)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxWidth: maxWidth, maxHeight: maxHeight, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(AgyTheme.hairline, lineWidth: 0.7)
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
                    .fill(AgyTheme.surface)
                    .frame(maxWidth: maxWidth == .infinity ? 220 : maxWidth, alignment: .leading)
                    .frame(height: 120)
                    .overlay(
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .stroke(AgyTheme.hairline, lineWidth: 0.6)
                    )
                    .overlay(ProgressView().scaleEffect(0.85))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                    Text(displayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 12))
                .foregroundStyle(AgyTheme.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: 46)
                .background(AgyTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(AgyTheme.hairline, lineWidth: 0.6)
                )
            }
        }
        .task(id: "\(APIClient.shared.baseURLString)|\(taskId ?? "")|\(normalizedPath)") {
            let target = normalizedPath
            let isRemote = APIClient.remoteHTTPURL(from: target) != nil
            let currentBase = isRemote ? "remote" : APIClient.shared.baseURLString
            if let hit = ImageCache.shared.get(target, taskId: isRemote ? nil : taskId, base: currentBase) {
                image = hit
                loading = false
                return
            }
            image = nil
            loading = true
            let isBareName = !isRemote && !target.contains("/")
            let img: UIImage?
            if isBareName, let tid = taskId {
                img = await APIClient.shared.loadTaskImage(taskId: tid, name: target, width: thumbWidth)
            } else {
                img = await APIClient.shared.loadImage(path: target, width: thumbWidth)
            }
            if let img { ImageCache.shared.set(img, for: target, taskId: isRemote ? nil : taskId, base: currentBase) }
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
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.14), in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
                        }
                        .padding(.leading, 16)
                        .padding(.top, 10)
                        Spacer()
                        Button { showFull = false } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.14), in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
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
    var appearance: AppearanceSnapshot = .default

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
                            .foregroundStyle(AgyTheme.textPrimary)
                            .frame(minWidth: 96, alignment: .leading)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8.5)
                        if idx < headers.count - 1 {
                            Rectangle().fill(AgyTheme.hairline).frame(width: 0.6)
                        }
                    }
                }
                .background(AgyTheme.surfaceCodeHeader)

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    Rectangle().fill(AgyTheme.hairline).frame(height: 0.6)
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(0..<headers.count, id: \.self) { cIdx in
                            let val = cIdx < row.count ? row[cIdx] : ""
                            Text(val)
                                .font(.system(size: cellFontSize))
                                .foregroundStyle(AgyTheme.textPrimary)
                                .frame(minWidth: 96, alignment: .leading)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7.5)
                            if cIdx < headers.count - 1 {
                                Rectangle().fill(AgyTheme.hairline.opacity(0.7)).frame(width: 0.6)
                            }
                        }
                    }
                    .background(rIdx % 2 == 1 ? AgyTheme.surface : AgyTheme.surfaceCodeBody)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(AgyTheme.hairline, lineWidth: 0.75)
            )
        }
    }
}
