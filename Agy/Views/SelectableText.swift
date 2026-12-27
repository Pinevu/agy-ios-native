import SwiftUI
import UIKit

/// UIKit 文本视图：选择和复制由系统处理，不跟外层滚动手势抢。
/// 性能优化：
/// 1. 仅当段落包含链接特征时才启用 NSDataDetector，避免 95% 纯文本段落滚动时同步跑链接正则；
/// 2. 已预规范化的富文本跳过二次 NSMutableAttributedString 拷贝与双遍属性枚举；
/// 3. 全局有界行高缓存（按样式键 + 宽度），复用 List Cell 时实现 O(1) 尺寸回传。
struct SelectableText: UIViewRepresentable {
    let attributed: NSAttributedString
    var fallbackFontSize: CGFloat = 15.5
    var tintColor: UIColor? = nil
    var isPreNormalized: Bool = false
    var measurementCacheKey: String? = nil

    private static let heightCache: NSCache<NSString, NSNumber> = {
        let c = NSCache<NSString, NSNumber>()
        c.countLimit = 800
        return c
    }()

    private static func mayContainLink(_ str: String) -> Bool {
        str.contains("://") || str.contains("www.") || str.contains("mailto:")
    }

    func makeUIView(context: Context) -> SelectableLabel {
        let v = SelectableLabel()
        v.backgroundColor = .clear
        v.font = .systemFont(ofSize: fallbackFontSize)
        v.textColor = AgyTheme.textPrimaryUI
        if let tc = tintColor { v.tintColor = tc }
        v.isEditable = false
        v.isSelectable = true
        v.isScrollEnabled = false
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.textContainer.lineBreakMode = .byWordWrapping
        v.dataDetectorTypes = Self.mayContainLink(attributed.string) ? [.link] : []
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return v
    }

    func updateUIView(_ uiView: SelectableLabel, context: Context) {
        if let tc = tintColor, uiView.tintColor != tc {
            uiView.tintColor = tc
        }
        let wantLinks: UIDataDetectorTypes = Self.mayContainLink(attributed.string) ? [.link] : []
        if uiView.dataDetectorTypes != wantLinks {
            uiView.dataDetectorTypes = wantLinks
        }
        if let cached = context.coordinator.cachedSource,
           (cached === attributed || cached.isEqual(to: attributed)),
           context.coordinator.cachedFallbackSize == fallbackFontSize,
           context.coordinator.matchesLastApplied(uiView) {
            return
        }
        context.coordinator.cachedSource = attributed
        context.coordinator.cachedFallbackSize = fallbackFontSize

        let normalized = isPreNormalized ? attributed : Self.normalized(attributed, fallbackSize: fallbackFontSize)
        if uiView.attributedText.isEqual(to: normalized) {
            context.coordinator.applied = normalized
            return
        }
        uiView.attributedText = normalized
        context.coordinator.applied = normalized
        context.coordinator.invalidateMeasurement()
        uiView.invalidateIntrinsicContentSize()
    }

    @available(iOS 16.0, *)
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
           (src === attributed || src.isEqual(to: attributed)),
           let h = c.measuredHeight {
            return CGSize(width: width, height: h)
        }

        let widthBucket = Int((width * 2).rounded())
        let fullCacheKey: NSString? = measurementCacheKey.map { "\($0)|w\(widthBucket)" as NSString }
        if let key = fullCacheKey, let cachedHeight = Self.heightCache.object(forKey: key) {
            let h = CGFloat(cachedHeight.doubleValue)
            c.measuredSource = attributed
            c.measuredWidth = width
            c.measuredFallbackSize = fallbackFontSize
            c.measuredHeight = h
            return CGSize(width: width, height: h)
        }

        let targetAttr = isPreNormalized ? attributed : Self.normalized(attributed, fallbackSize: fallbackFontSize)
        let rect = targetAttr
            .boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading],
                          context: nil)
        let h = max(21, ceil(rect.height) + 4)
        c.measuredSource = attributed
        c.measuredWidth = width
        c.measuredFallbackSize = fallbackFontSize
        c.measuredHeight = h
        if let key = fullCacheKey {
            Self.heightCache.setObject(NSNumber(value: Double(h)), forKey: key)
        }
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
                out.addAttribute(.foregroundColor, value: AgyTheme.textPrimaryUI, range: range)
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
            return view.attributedText === applied || view.attributedText.isEqual(to: applied)
        }
    }
}

/// 关闭自身滚动，把滚动交给外层 SwiftUI ScrollView（兼容 iOS 15 自动多行折行高度测量）
final class SelectableLabel: UITextView {
    private var lastMeasuredWidth: CGFloat = 0
    private var cachedHeight: CGFloat = 21

    override var canBecomeFirstResponder: Bool { true }

    override var attributedText: NSAttributedString! {
        didSet {
            if #unavailable(iOS 16.0) {
                lastMeasuredWidth = 0
            }
        }
    }

    override var intrinsicContentSize: CGSize {
        if #available(iOS 16.0, *) {
            return super.intrinsicContentSize
        }
        let w = bounds.width > 20 ? bounds.width : min(788, max(200, UIScreen.main.bounds.width - 32))
        if abs(w - lastMeasuredWidth) > 0.5 || cachedHeight <= 0 {
            lastMeasuredWidth = w
            let fitted = sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude))
            cachedHeight = max(21, ceil(fitted.height))
        }
        return CGSize(width: UIView.noIntrinsicMetric, height: cachedHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if #unavailable(iOS 16.0) {
            if bounds.width > 20 && abs(bounds.width - lastMeasuredWidth) > 1.0 {
                invalidateIntrinsicContentSize()
            }
        }
    }
}
