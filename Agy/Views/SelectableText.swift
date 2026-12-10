import SwiftUI
import UIKit

/// UIKit 文本视图：选择和复制由系统处理，不跟外层滚动手势抢。
/// SwiftUI 的 textSelection 在 ScrollView 里选区不跟手，所以纯文本段落走这里。
struct SelectableText: UIViewRepresentable {
    let attributed: NSAttributedString
    var fallbackFontSize: CGFloat = 16.5
    var tintColor: UIColor? = nil

    func makeUIView(context: Context) -> SelectableLabel {
        let v = SelectableLabel()
        v.backgroundColor = .clear
        v.font = .systemFont(ofSize: fallbackFontSize)
        v.textColor = .label
        if let tc = tintColor { v.tintColor = tc }
        v.isEditable = false
        v.isSelectable = true
        v.isScrollEnabled = false
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.textContainer.lineBreakMode = .byWordWrapping
        v.dataDetectorTypes = [.link]
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateUIView(_ uiView: SelectableLabel, context: Context) {
        if let tc = tintColor, uiView.tintColor != tc {
            uiView.tintColor = tc
        }
        if let cached = context.coordinator.cachedSource,
           cached.isEqual(to: attributed),
           context.coordinator.cachedFallbackSize == fallbackFontSize,
           context.coordinator.matchesLastApplied(uiView) {
            return
        }
        context.coordinator.cachedSource = attributed
        context.coordinator.cachedFallbackSize = fallbackFontSize

        let normalized = Self.normalized(attributed, fallbackSize: fallbackFontSize)
        if uiView.attributedText.isEqual(to: normalized) { return }
        uiView.attributedText = normalized
        context.coordinator.applied = normalized
        context.coordinator.invalidateMeasurement()
        uiView.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SelectableLabel, context: Context) -> CGSize? {
        let winW = uiView.window?.bounds.width ?? 0
        let fallbackWidth = min(788, max(200, (winW > 20 ? winW : UIScreen.main.bounds.width) - 32))
        let width: CGFloat
        if let pw = proposal.width, pw.isFinite, pw > 20 {
            width = pw
        } else {
            width = fallbackWidth
        }
        let c = context.coordinator

        if c.measuredWidth == width,
           c.measuredFallbackSize == fallbackFontSize,
           let src = c.measuredSource,
           src.isEqual(to: attributed),
           let h = c.measuredHeight {
            return CGSize(width: width, height: h)
        }

        let rect = Self.normalized(attributed, fallbackSize: fallbackFontSize)
            .boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading],
                          context: nil)
        let h = max(22, ceil(rect.height) + 4)
        c.measuredSource = attributed
        c.measuredWidth = width
        c.measuredFallbackSize = fallbackFontSize
        c.measuredHeight = h
        return CGSize(width: width, height: h)
    }

    /// 仅补全缺失的字体与前景色（保留 6 档字号缩放、标题字号及行内代码字号），避免深色模式下落回纯黑。
    private static func normalized(_ src: NSAttributedString, fallbackSize: CGFloat) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: src)
        let full = NSRange(location: 0, length: out.length)
        out.enumerateAttribute(.font, in: full, options: []) { value, range, _ in
            if value == nil {
                out.addAttribute(.font, value: UIFont.systemFont(ofSize: fallbackSize), range: range)
            }
        }
        out.enumerateAttribute(.foregroundColor, in: full, options: []) { value, range, _ in
            if value == nil {
                out.addAttribute(.foregroundColor, value: UIColor.label, range: range)
            }
        }
        return out
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var cachedSource: NSAttributedString?
        var cachedFallbackSize: CGFloat?
        var applied: NSAttributedString?
        var measuredSource: NSAttributedString?
        var measuredWidth: CGFloat?
        var measuredFallbackSize: CGFloat?
        var measuredHeight: CGFloat?

        func invalidateMeasurement() {
            measuredSource = nil
            measuredWidth = nil
            measuredFallbackSize = nil
            measuredHeight = nil
        }

        func matchesLastApplied(_ view: UITextView) -> Bool {
            guard let applied else { return false }
            return view.attributedText.isEqual(to: applied)
        }
    }
}

/// 关闭自身滚动，把滚动交给外层 SwiftUI ScrollView
final class SelectableLabel: UITextView {
    override var canBecomeFirstResponder: Bool { true }
}
