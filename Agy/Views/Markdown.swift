import SwiftUI
import UIKit

// MARK: - 块级解析

enum MDBlock: Identifiable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bullets([String])
    case numbered(start: Int, items: [String])
    case quote(String)
    case code(lang: String, code: String)
    case math(String)
    case table(headers: [String], rows: [[String]])
    case rule

    var id: String {
        switch self {
        case .heading(let l, let t): return "h\(l)-\(t.hashValue)"
        case .paragraph(let t): return "p-\(t.hashValue)"
        case .bullets(let a): return "ul-\(a.joined().hashValue)"
        case .numbered(let st, let a): return "ol-\(st)-\(a.joined().hashValue)"
        case .quote(let t): return "q-\(t.hashValue)"
        case .code(let l, let c): return "c-\(l)-\(c.hashValue)"
        case .math(let t): return "m-\(t.hashValue)"
        case .table(let h, let r): return "tbl-\(h.joined().hashValue)-\(r.count)"
        case .rule: return "hr"
        }
    }
}

/// 预编译静态正则，避免在主线程滚动/解析循环中反复编译 NSRegularExpression
private enum MarkdownRegex {
    static let mathCommand = try! NSRegularExpression(pattern: "\\\\[a-zA-Z]{2,}")
    static let mathOperator = try! NSRegularExpression(pattern: "[\\^_=<>±×÷≤≥≠∞∑∫√]")
    static let mathSingleLetter = try! NSRegularExpression(pattern: "^[a-zA-Z]$")
    static let mathSmallInt = try! NSRegularExpression(pattern: "^[0-9]{1,4}$")
    static let orderedPrefix = try! NSRegularExpression(pattern: #"^\d+\.\s"#)
    static let orderedDigits = try! NSRegularExpression(pattern: #"^\d+"#)

    static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    static func firstRange(_ regex: NSRegularExpression, in text: String) -> Range<String.Index>? {
        let nsRange = NSRange(location: 0, length: (text as NSString).length)
        guard let m = regex.firstMatch(in: text, options: [], range: nsRange) else { return nil }
        return Range(m.range, in: text)
    }
}

/// 判断一段 $...$ 是否真的像公式，避免把价格、普通美元符号喂给渲染器（会崩）
func looksLikeMath(_ tex: String) -> Bool {
    let t = tex.trimmingCharacters(in: .whitespacesAndNewlines)
    if t.isEmpty || t.count > 240 { return false }
    // 有反斜杠命令 = 一定是公式（哪怕里面夹了中文，如 \text{ 或 }）
    if MarkdownRegex.matches(MarkdownRegex.mathCommand, in: t) { return true }

    // 没有命令时才把中文当误判
    for sc in t.unicodeScalars {
        let v = sc.value
        if (0x4E00...0x9FFF).contains(v) || (0x3040...0x30FF).contains(v) { return false }
    }
    // 括号必须配对，否则渲染器可能直接崩
    var openBraces = 0
    var closeBraces = 0
    for ch in t {
        if ch == "{" { openBraces += 1 }
        else if ch == "}" { closeBraces += 1 }
    }
    if openBraces != closeBraces { return false }
    if t.contains("\\begin") && !t.contains("\\end") { return false }
    if MarkdownRegex.matches(MarkdownRegex.mathOperator, in: t) { return true }
    if MarkdownRegex.matches(MarkdownRegex.mathSingleLetter, in: t) { return true }
    if MarkdownRegex.matches(MarkdownRegex.mathSmallInt, in: t) { return true }
    return false
}

enum MarkdownParser {
    /// 流式消息每帧都会重算 body；没有缓存就会把整段文本重新解析一遍，
    /// 键盘输入和滚动都跟着变卡。按原文缓存，命中直接复用。
    private final class CacheBox: NSObject {
        let blocks: [MDBlock]
        init(_ b: [MDBlock]) { blocks = b }
    }
    private static let cache: NSCache<NSString, CacheBox> = {
        let c = NSCache<NSString, CacheBox>()
        c.countLimit = 160
        c.totalCostLimit = 12 * 1024 * 1024
        return c
    }()

    /// 只查缓存，不解析。用于视图初始化时先占住正确高度，避免先空后填的跳动。
    static func cached(_ src: String) -> [MDBlock]? {
        cache.object(forKey: src as NSString)?.blocks
    }

    static func parse(_ src: String, useCache: Bool = true) -> [MDBlock] {
        if !useCache { return parseUncached(src) }
        let key = src as NSString
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let out = parseUncached(src)
        cache.setObject(CacheBox(out), forKey: key, cost: src.utf8.count)
        return out
    }

    /// 流式输出增量拆分：定位最后一个位于代码围栏/公式块之外的 `\n\n` 段落边界，
    /// 使已完成前缀 100% 命中缓存且不随新字重算，把流式解析复杂度降到 O(1)/帧。
    static func splitStablePrefix(forStreaming src: String) -> (stable: String, tail: String) {
        guard src.contains("\n\n") else { return ("", src) }
        var inCodeFence = false
        var inMathBlock = false
        var lastBoundary: String.Index? = nil
        var idx = src.startIndex
        var lineStart = src.startIndex
        var prevLineWasBlank = false

        while idx < src.endIndex {
            let nl = src[idx...].firstIndex(of: "\n") ?? src.endIndex
            let trimmed = src[lineStart..<nl].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inCodeFence.toggle()
            } else if !inCodeFence && trimmed == "$$" {
                inMathBlock.toggle()
            }

            let isBlank = trimmed.isEmpty
            if !inCodeFence && !inMathBlock && isBlank && !prevLineWasBlank {
                if nl < src.endIndex {
                    lastBoundary = src.index(after: nl)
                }
            }
            prevLineWasBlank = isBlank
            if nl < src.endIndex {
                lineStart = src.index(after: nl)
                idx = lineStart
            } else {
                break
            }
        }

        guard let boundary = lastBoundary, boundary > src.startIndex, boundary < src.endIndex else {
            return ("", src)
        }
        return (String(src[..<boundary]), String(src[boundary...]))
    }

    /// 轻量稳态化流式尾段：闭合尚未输完的成对 `**` 或单行 `` ` ``，减少流式期间标记符闪烁跳动
    static func stabilizeStreamingTail(_ tail: String) -> String {
        guard !tail.isEmpty else { return tail }
        // 位于未闭合代码围栏内时原样透传
        let fenceCount = tail.components(separatedBy: "```").count - 1
        if fenceCount % 2 == 1 { return tail }

        var out = tail
        // 检查最后一段非空行内是否有未闭合的 `**`（排除代码块后）
        let backtickCount = out.reduce(0) { $1 == "`" ? $0 + 1 : $0 }
        if backtickCount % 2 == 1 {
            if out.hasSuffix("`") {
                out.removeLast()
            } else {
                out.append("`")
            }
        } else {
            let boldCount = out.components(separatedBy: "**").count - 1
            if boldCount % 2 == 1 {
                if out.hasSuffix("**") {
                    out.removeLast(2)
                } else if !out.hasSuffix("\n") {
                    out.append("**")
                }
            }
        }
        return out
    }

    private static func parseUncached(_ src: String) -> [MDBlock] {
        var blocks: [MDBlock] = []
        let lines = src.components(separatedBy: "\n")
        var i = 0

        func flushParagraph(_ buf: inout [String]) {
            let text = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { blocks.append(.paragraph(text)) }
            buf.removeAll()
        }

        var para: [String] = []

        while i < lines.count {
            let raw = lines[i]
            let line = raw.trimmingCharacters(in: .whitespaces)

            // 代码围栏
            if line.hasPrefix("```") {
                flushParagraph(&para)
                let lang = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count {
                    let l = lines[i]
                    if l.trimmingCharacters(in: .whitespaces).hasPrefix("```") { break }
                    code.append(l)
                    i += 1
                }
                blocks.append(.code(lang: lang, code: code.joined(separator: "\n")))
                i += 1
                continue
            }

            // MEDIA:/abs/path.png 与 [附件] /abs/path.png —— 对齐 Web 端本地图片路径直渲染（位于代码围栏之外）
            if line.range(of: #"^(?:MEDIA:|\[附件\])\s*(?:file://)?(/[^<>"'()\s]+\.(?:png|jpg|jpeg|webp|gif))$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                flushParagraph(&para)
                let cleaned = line
                    .replacingOccurrences(of: #"^(?:MEDIA:|\[附件\])\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
                let normalized = APIClient.normalizeImageTarget(cleaned)
                if !normalized.isEmpty {
                    blocks.append(.paragraph("![图片](\(normalized))"))
                }
                i += 1
                continue
            }

            // 数学块 $$
            if line.hasPrefix("$$") {
                flushParagraph(&para)
                let body = String(line.dropFirst(2))
                if body.hasSuffix("$$"), body.count >= 2 {
                    let tex = String(body.dropLast(2))
                    if looksLikeMath(tex) {
                        blocks.append(.math(tex))
                    } else {
                        blocks.append(.paragraph(tex))
                    }
                    i += 1
                    continue
                }
                var acc: [String] = body.isEmpty ? [] : [body]
                i += 1
                var closed = false
                while i < lines.count {
                    let l = lines[i].trimmingCharacters(in: .whitespaces)
                    if l.hasSuffix("$$") {
                        let t = String(l.dropLast(2))
                        if !t.isEmpty { acc.append(t) }
                        closed = true
                        i += 1
                        break
                    }
                    acc.append(lines[i])
                    i += 1
                }
                if closed {
                    let tex = acc.joined(separator: "\n")
                    if looksLikeMath(tex) {
                        blocks.append(.math(tex))
                    } else {
                        blocks.append(.paragraph(tex))
                    }
                }
                continue
            }

            // 标题
            if line.hasPrefix("#") {
                var level = 0
                for ch in line { if ch == "#" { level += 1 } else { break } }
                if level >= 1 && level <= 4 && line.count > level {
                    flushParagraph(&para)
                    let t = String(line.dropFirst(level)).trimmingCharacters(in: .whitespaces)
                    blocks.append(.heading(level: level, text: t))
                    i += 1
                    continue
                }
            }

            // 分隔线
            if line == "---" || line == "***" {
                flushParagraph(&para)
                blocks.append(.rule)
                i += 1
                continue
            }

            // GFM 表格（| col1 | col2 | + | --- | --- |）
            if line.contains("|"),
               i + 1 < lines.count,
               Self.isTableSeparator(lines[i + 1]) {
                flushParagraph(&para)
                let headers = Self.splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rl = lines[i].trimmingCharacters(in: .whitespaces)
                    if rl.isEmpty || !rl.contains("|") { break }
                    rows.append(Self.splitTableRow(rl))
                    i += 1
                }
                if !headers.isEmpty {
                    blocks.append(.table(headers: headers, rows: rows))
                }
                continue
            }

            // 引用
            if line.hasPrefix("> ") || line == ">" {
                flushParagraph(&para)
                var acc: [String] = []
                while i < lines.count {
                    let l = lines[i].trimmingCharacters(in: .whitespaces)
                    guard l.hasPrefix(">") else { break }
                    acc.append(String(l.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(acc.joined(separator: "\n")))
                continue
            }

            // 无序列表
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                flushParagraph(&para)
                var acc: [String] = []
                while i < lines.count {
                    let l = lines[i].trimmingCharacters(in: .whitespaces)
                    if l.hasPrefix("- ") || l.hasPrefix("* ") || l.hasPrefix("• ") {
                        acc.append(String(l.dropFirst(2)))
                        i += 1
                    } else if l.isEmpty {
                        break
                    } else if !acc.isEmpty
                                && !l.hasPrefix("- ") && !l.hasPrefix("* ")
                                && !l.hasPrefix("+ ") && !l.hasPrefix(">")
                                && !l.hasPrefix("#") && !l.hasPrefix("```")
                                && !MarkdownRegex.matches(MarkdownRegex.orderedPrefix, in: l) {
                        acc[acc.count - 1] += "\n" + l
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bullets(acc))
                continue
            }

            // 有序列表
            if MarkdownRegex.matches(MarkdownRegex.orderedPrefix, in: line) {
                flushParagraph(&para)
                var acc: [String] = []
                // 取这一组第一个条目的源码编号，保证「1. 2.」连续不打回 1
                var start = 1
                if let sp = MarkdownRegex.firstRange(MarkdownRegex.orderedDigits, in: line) {
                    start = Int(line[sp]) ?? 1
                }
                while i < lines.count {
                    let l = lines[i].trimmingCharacters(in: .whitespaces)
                    if let r = MarkdownRegex.firstRange(MarkdownRegex.orderedPrefix, in: l) {
                        acc.append(String(l[r.upperBound...]))
                        i += 1
                    } else if l.isEmpty {
                        break
                    } else if !acc.isEmpty
                                && !l.hasPrefix("- ") && !l.hasPrefix("* ")
                                && !l.hasPrefix("+ ") && !l.hasPrefix(">")
                                && !l.hasPrefix("#") && !l.hasPrefix("```") {
                        acc[acc.count - 1] += "\n" + l
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.numbered(start: start, items: acc))
                continue
            }

            if line.isEmpty {
                flushParagraph(&para)
                i += 1
                continue
            }

            para.append(raw)
            i += 1
        }

        flushParagraph(&para)
        return blocks
    }

    private static func isTableSeparator(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.contains("|") && s.contains("-") else { return false }
        let cells = splitTableRow(s)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let stripped = cell.replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "-", with: "")
                .trimmingCharacters(in: .whitespaces)
            return stripped.isEmpty && cell.contains("-")
        }
    }

    private static func splitTableRow(_ raw: String) -> [String] {
        var s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

// MARK: - 行内解析

enum InlineSeg: Identifiable {
    case text(String, bold: Bool, code: Bool)
    case math(String)
    case image(String)

    var id: String {
        switch self {
        case .text(let t, let b, let c): return "t\(t.hashValue)\(b)\(c)"
        case .math(let m): return "m\(m.hashValue)"
        case .image(let p): return "i\(p.hashValue)"
        }
    }
}

enum InlineParser {
    private final class CacheBox: NSObject {
        let segs: [InlineSeg]
        init(_ s: [InlineSeg]) { segs = s }
    }

    private static let cache: NSCache<NSString, CacheBox> = {
        let c = NSCache<NSString, CacheBox>()
        c.countLimit = 600
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    static func parse(_ s: String) -> [InlineSeg] {
        let key = s as NSString
        if let hit = cache.object(forKey: key) { return hit.segs }
        let out = parseUncached(s)
        cache.setObject(CacheBox(out), forKey: key, cost: s.utf8.count)
        return out
    }

    private static func parseUncached(_ s: String) -> [InlineSeg] {
        var segs: [InlineSeg] = []
        var buf = ""
        let chars = Array(s)
        var i = 0

        func flush() {
            if !buf.isEmpty { segs.append(.text(buf, bold: false, code: false)); buf = "" }
        }

        while i < chars.count {
            let c = chars[i]

            // 图片 ![alt](path)
            if c == "!" && i + 1 < chars.count && chars[i + 1] == "[" {
                if let close = indexOf("]", in: chars, from: i + 2),
                   close + 1 < chars.count, chars[close + 1] == "(",
                   let end = indexOf(")", in: chars, from: close + 2) {
                    flush()
                    let rawPath = String(chars[(close + 2)..<end])
                    let path = APIClient.normalizeImageTarget(rawPath)
                    if !path.isEmpty {
                        segs.append(.image(path))
                    }
                    i = end + 1
                    continue
                }
            }

            // 块公式 $$...$$ 出现在行内时，作为整段公式
            if c == "$" && i + 1 < chars.count && chars[i + 1] == "$" {
                if let end = indexOfSeq("$$", in: chars, from: i + 2), end > i + 2 {
                    let tex = String(chars[(i + 2)..<end])
                    flush()
                    segs.append(.math(tex))
                    i = end + 2
                    continue
                }
            }

            // 数学 $...$
            if c == "$" {
                if let end = indexOf("$", in: chars, from: i + 1), end > i + 1 {
                    let tex = String(chars[(i + 1)..<end])
                    if !tex.contains("\n") {
                        flush()
                        if looksLikeMath(tex) {
                            segs.append(.math(tex))
                        } else {
                            segs.append(.text("$" + tex + "$", bold: false, code: false))
                        }
                        i = end + 1
                        continue
                    }
                }
            }

            // 行内代码 `...`
            if c == "`" {
                if let end = indexOf("`", in: chars, from: i + 1) {
                    flush()
                    segs.append(.text(String(chars[(i + 1)..<end]), bold: false, code: true))
                    i = end + 1
                    continue
                }
            }

            // 粗体 **...**（兼容 **`code`** 嵌套行内代码，不露出原始反引号）
            if c == "*" && i + 1 < chars.count && chars[i + 1] == "*" {
                if let end = indexOfSeq("**", in: chars, from: i + 2) {
                    flush()
                    let inner = String(chars[(i + 2)..<end])
                    if inner.count >= 3, inner.hasPrefix("`"), inner.hasSuffix("`"),
                       !inner.dropFirst().dropLast().contains("`") {
                        segs.append(.text(String(inner.dropFirst().dropLast()), bold: true, code: true))
                    } else {
                        segs.append(.text(inner, bold: true, code: false))
                    }
                    i = end + 2
                    continue
                }
            }

            // 链接 [text](url) → 只保留文字
            if c == "[" {
                if let close = indexOf("]", in: chars, from: i + 1),
                   close + 1 < chars.count, chars[close + 1] == "(",
                   let end = indexOf(")", in: chars, from: close + 2) {
                    flush()
                    let label = String(chars[(i + 1)..<close])
                    segs.append(.text(label, bold: false, code: false))
                    i = end + 1
                    continue
                }
            }

            buf.append(c)
            i += 1
        }

        flush()
        return segs
    }

    private static func indexOf(_ target: Character, in chars: [Character], from: Int) -> Int? {
        var i = from
        while i < chars.count {
            if chars[i] == target { return i }
            i += 1
        }
        return nil
    }

    private static func indexOfSeq(_ target: String, in chars: [Character], from: Int) -> Int? {
        let t = Array(target)
        let tCount = t.count
        guard tCount > 0, from >= 0 else { return nil }
        let limit = chars.count - tCount
        guard from <= limit else { return nil }
        var i = from
        while i <= limit {
            var matched = true
            var k = 0
            while k < tCount {
                if chars[i + k] != t[k] {
                    matched = false
                    break
                }
                k += 1
            }
            if matched { return i }
            i += 1
        }
        return nil
    }
}

// MARK: - 自动换行布局（用于行内公式混排）

struct FlowLayout: Layout {
    var spacing: CGFloat = 3
    var lineSpacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rawW = proposal.width
        let maxW = (rawW != nil && rawW!.isFinite && rawW! > 20) ? rawW! : min(788, max(200, UIScreen.main.bounds.width - 32))
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0
        for sv in subviews {
            let s = sv.sizeThatFits(.unspecified)
            if x + s.width > maxW, x > 0 {
                x = 0
                y += lineH + lineSpacing
                lineH = 0
            }
            x += s.width + spacing
            lineH = max(lineH, s.height)
        }
        return CGSize(width: maxW, height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        for sv in subviews {
            let s = sv.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += lineH + lineSpacing
                lineH = 0
            }
            sv.place(at: CGPoint(x: x, y: y),
                     anchor: .topLeading,
                     proposal: ProposedViewSize(s))
            x += s.width + spacing
            lineH = max(lineH, s.height)
        }
    }
}
