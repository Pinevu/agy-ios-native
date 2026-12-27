import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - iOS 15.0+ 轻量兼容垫片（专为 iOS 15.0 / 15.1.1 TrollStore 巨魔机深度适配，同时在 iOS 16+ 保留原生 API）

/// 启动时一次性配置 iOS 15 全局 UIKit 外观基线，解决导航栏透明跳变、TextEditor 灰白底色与滚动收键盘问题
enum AgyIOS15Appearance {
    private static var configured = false

    static func configureIfNeeded() {
        guard !configured else { return }
        configured = true

        if #unavailable(iOS 16.0) {
            let nav = UINavigationBarAppearance()
            nav.configureWithOpaqueBackground()
            nav.backgroundColor = AgyTheme.canvasUI
            nav.shadowColor = AgyTheme.hairlineUI
            nav.titleTextAttributes = [
                .foregroundColor: AgyTheme.textPrimaryUI
            ]
            nav.largeTitleTextAttributes = [
                .foregroundColor: AgyTheme.textPrimaryUI
            ]
            UINavigationBar.appearance().standardAppearance = nav
            UINavigationBar.appearance().scrollEdgeAppearance = nav
            UINavigationBar.appearance().compactAppearance = nav
            if #available(iOS 15.0, *) {
                UINavigationBar.appearance().compactScrollEdgeAppearance = nav
            }

            // 消除 iOS 15 TextEditor 内部 UITextView 默认不透明白/黑底块
            UITextView.appearance().backgroundColor = .clear

            // 消除 iOS 15 List(.plain) 顶部多余分组留白
            if #available(iOS 15.0, *) {
                UITableView.appearance().sectionHeaderTopPadding = 6
            }
        }
    }
}

/// 统一导航容器：iOS 16+ 使用 NavigationStack，iOS 15 回退为 single-column NavigationView
struct AgyNavStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                content()
            }
        } else {
            NavigationView {
                content()
            }
            .navigationViewStyle(.stack)
        }
    }
}

enum AgyDetent: Hashable {
    case medium
    case large
    case height(CGFloat)

    @available(iOS 16.0, *)
    var native: PresentationDetent {
        switch self {
        case .medium: return .medium
        case .large: return .large
        case .height(let h): return .height(h)
        }
    }
}

// MARK: - iOS 15 原生 UISheetPresentationController 半屏适配

private struct AgySheetPresentationBridge: UIViewControllerRepresentable {
    let detents: [AgyDetent]?
    let showGrabber: Bool?

    func makeUIViewController(context: Context) -> BridgeVC {
        BridgeVC(detents: detents, showGrabber: showGrabber)
    }

    func updateUIViewController(_ uiViewController: BridgeVC, context: Context) {
        uiViewController.detents = detents
        uiViewController.showGrabber = showGrabber
        uiViewController.applyConfiguration()
    }

    final class BridgeVC: UIViewController {
        var detents: [AgyDetent]?
        var showGrabber: Bool?
        private var lastDetentSignature: String?

        init(detents: [AgyDetent]?, showGrabber: Bool?) {
            self.detents = detents
            self.showGrabber = showGrabber
            super.init(nibName: nil, bundle: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyConfiguration()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyConfiguration()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyConfiguration()
        }

        func applyConfiguration() {
            guard #available(iOS 15.0, *) else { return }
            var current: UIViewController? = self
            var sheet: UISheetPresentationController?
            while let vc = current {
                if let spc = vc.sheetPresentationController {
                    sheet = spc
                    break
                }
                current = vc.parent
            }
            guard let spc = sheet else { return }

            if let detents, !detents.isEmpty {
                var wantsMedium = false
                var wantsLarge = false
                for d in detents {
                    switch d {
                    case .medium:
                        wantsMedium = true
                    case .large:
                        wantsLarge = true
                    case .height(let h):
                        if h <= 500 {
                            wantsMedium = true
                        } else {
                            wantsLarge = true
                        }
                    }
                }
                var mapped: [UISheetPresentationController.Detent] = []
                if wantsMedium { mapped.append(.medium()) }
                if wantsLarge || mapped.isEmpty { mapped.append(.large()) }
                let sig = "\(wantsMedium)-\(wantsLarge)"
                if !mapped.isEmpty && lastDetentSignature != sig {
                    lastDetentSignature = sig
                    spc.detents = mapped
                }
                spc.prefersScrollingExpandsWhenScrolledToEdge = true
                spc.prefersEdgeAttachedInCompactHeight = true
                spc.preferredCornerRadius = 20
            }

            if let showGrabber {
                spc.prefersGrabberVisible = showGrabber
            }
        }
    }
}

// MARK: - iOS 15 精准定位宿主 UITableView / UIScrollView（隐藏背景、开启交互式收键盘、监听用户拖拽）

private final class AgyHostScrollFinderView: UIView {
    var hideTableBackground: Bool = false
    var interactiveKeyboardDismiss: Bool = false
    var onUserScrollUp: (() -> Void)?
    var onUserScrollDown: (() -> Void)?

    private weak var attachedScrollView: UIScrollView?
    private var lastPanY: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        scheduleAttach()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        guard superview != nil else { return }
        scheduleAttach()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachIfNeeded()
    }

    private func scheduleAttach() {
        attachIfNeeded()
        DispatchQueue.main.async { [weak self] in
            self?.attachIfNeeded()
        }
    }

    func attachIfNeeded() {
        guard let scrollView = findTargetScrollView() else { return }
        if hideTableBackground {
            if let tv = scrollView as? UITableView {
                if tv.backgroundColor != .clear {
                    tv.backgroundColor = .clear
                }
                if tv.backgroundView != nil {
                    tv.backgroundView = nil
                }
            } else if scrollView.backgroundColor != .clear {
                scrollView.backgroundColor = .clear
            }
        }
        if interactiveKeyboardDismiss && scrollView.keyboardDismissMode != .interactive {
            scrollView.keyboardDismissMode = .interactive
        }
        if onUserScrollUp != nil || onUserScrollDown != nil {
            if attachedScrollView !== scrollView {
                attachedScrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
                scrollView.panGestureRecognizer.addTarget(self, action: #selector(handlePan(_:)))
                attachedScrollView = scrollView
            }
        }
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        guard let sv = attachedScrollView else { return }
        let translationY = gr.translation(in: sv).y
        switch gr.state {
        case .began:
            lastPanY = translationY
        case .changed:
            let dy = translationY - lastPanY
            // 手指往下拉（查看更早历史消息）
            if dy > 10 {
                lastPanY = translationY
                onUserScrollUp?()
            } else if dy < -12 {
                lastPanY = translationY
                onUserScrollDown?()
            }
        default:
            break
        }
    }

    private func findTargetScrollView() -> UIScrollView? {
        // 1. 先检查父级链路
        var ancestor = superview
        while let cur = ancestor {
            if let sv = cur as? UIScrollView {
                return sv
            }
            // 2. 检查同级视图内部是否直接包着 UITableView / UIScrollView（SwiftUI .background 挂在 List / ScrollView 上时常见结构）
            for sibling in cur.subviews where sibling !== self {
                if let sv = findScrollView(in: sibling, maxDepth: 8) {
                    return sv
                }
            }
            ancestor = cur.superview
        }
        return nil
    }

    private func findScrollView(in view: UIView, maxDepth: Int) -> UIScrollView? {
        if let tv = view as? UITableView { return tv }
        if !hideTableBackground, let sv = view as? UIScrollView { return sv }
        guard maxDepth > 0 else { return nil }
        for sub in view.subviews {
            if let found = findScrollView(in: sub, maxDepth: maxDepth - 1) {
                return found
            }
        }
        if hideTableBackground, let sv = view as? UIScrollView { return sv }
        return nil
    }

    deinit {
        attachedScrollView?.panGestureRecognizer.removeTarget(self, action: #selector(handlePan(_:)))
    }
}

private struct AgyScrollBridgeRepresentable: UIViewRepresentable {
    var hideTableBackground: Bool = false
    var interactiveKeyboardDismiss: Bool = false
    var onUserScrollUp: (() -> Void)? = nil
    var onUserScrollDown: (() -> Void)? = nil

    func makeUIView(context: Context) -> AgyHostScrollFinderView {
        let v = AgyHostScrollFinderView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.hideTableBackground = hideTableBackground
        v.interactiveKeyboardDismiss = interactiveKeyboardDismiss
        v.onUserScrollUp = onUserScrollUp
        v.onUserScrollDown = onUserScrollDown
        return v
    }

    func updateUIView(_ uiView: AgyHostScrollFinderView, context: Context) {
        uiView.hideTableBackground = hideTableBackground
        uiView.interactiveKeyboardDismiss = interactiveKeyboardDismiss
        uiView.onUserScrollUp = onUserScrollUp
        uiView.onUserScrollDown = onUserScrollDown
        uiView.attachIfNeeded()
    }
}

extension View {
    @ViewBuilder
    func agyPresentationDetents(_ detents: Set<AgyDetent>) -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents(Set(detents.map(\.native)))
        } else {
            self.background(
                AgySheetPresentationBridge(detents: Array(detents), showGrabber: nil)
                    .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    func agyDragIndicatorVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDragIndicator(.visible)
        } else {
            self.background(
                AgySheetPresentationBridge(detents: nil, showGrabber: true)
                    .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    func agyScrollContentBackgroundHidden() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self.background(
                AgyScrollBridgeRepresentable(hideTableBackground: true)
                    .allowsHitTesting(false)
            )
        }
    }

    @ViewBuilder
    func agyScrollDismissesKeyboardInteractively() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self.background(
                AgyScrollBridgeRepresentable(interactiveKeyboardDismiss: true)
                    .allowsHitTesting(false)
            )
        }
    }

    /// 零手势冲突地监听原生 UIScrollView 拖拽方向（替代会拖卡 iOS 15 滚动的 simultaneousGesture(DragGesture)）
    func agyObserveScrollDrag(
        onUserScrollUp: @escaping () -> Void,
        onUserScrollDown: @escaping () -> Void
    ) -> some View {
        self.background(
            AgyScrollBridgeRepresentable(
                interactiveKeyboardDismiss: true,
                onUserScrollUp: onUserScrollUp,
                onUserScrollDown: onUserScrollDown
            )
            .allowsHitTesting(false)
        )
    }

    @ViewBuilder
    func agyToolbarBackgroundVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.toolbarBackground(.visible, for: .navigationBar)
        } else {
            self
        }
    }

    func agyToolbar<Content: ToolbarContent>(@ToolbarContentBuilder content: () -> Content) -> some View {
        self.toolbar(content: content)
    }

    @ViewBuilder
    func agyToolbarItem<C: View>(visible: Bool, placement: ToolbarItemPlacement, @ViewBuilder content: @escaping () -> C) -> some View {
        if visible {
            self.toolbar {
                ToolbarItem(placement: placement) {
                    content()
                }
            }
        } else {
            self
        }
    }
}

/// 兼容 iOS 15 的键值行（替代 iOS 16+ LabeledContent）
struct AgyLabeledRow: View {
    let title: String
    let value: String

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

/// 统一的下拉菜单值胶囊（解决 iOS 15 下 Form/List 内 Picker(.menu) 丢标题丢图标、变裸蓝字的缺陷）
struct AgyMenuPillLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: 4.5) {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(AgyTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(AgyTheme.textTertiary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(AgyTheme.surfacePill, in: Capsule())
        .overlay(Capsule().stroke(AgyTheme.hairline, lineWidth: 0.6))
        .contentShape(Capsule())
    }
}

/// 兼容 iOS 15 的表单下拉选择行（左标题、右胶囊 Menu，杜绝 iOS 15 丢失标题）
struct AgyFormMenuPicker<SelectionValue: Hashable>: View {
    let title: String
    @Binding var selection: SelectionValue
    let options: [(value: SelectionValue, label: String)]
    var onChange: ((SelectionValue) -> Void)? = nil

    private var currentLabel: String {
        options.first(where: { $0.value == selection })?.label ?? ""
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(AgyTheme.textPrimary)
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 8)

            Menu {
                ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                    Button {
                        if selection != opt.value {
                            selection = opt.value
                            onChange?(opt.value)
                        }
                    } label: {
                        if selection == opt.value {
                            Label(opt.label, systemImage: "checkmark")
                        } else {
                            Text(opt.label)
                        }
                    }
                }
            } label: {
                AgyMenuPillLabel(text: currentLabel)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 1)
    }
}

/// 兼容 iOS 15 的日期格式化工具（替代 Date.formatted(date:time:)）
enum AgyDateFormat {
    private static let shortDateTimeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private static let numericDateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()

    static func shortDateTime(_ date: Date) -> String {
        shortDateTimeFmt.string(from: date)
    }

    static func numericDate(_ date: Date) -> String {
        numericDateFmt.string(from: date)
    }
}

// MARK: - iOS 15 稳定多行自适应输入框（彻底修复键盘无法弹出、高度坍缩、占位文字错位）

/// 兼容 iOS 15 的多行自适应输入框（iOS 16+ 用原生 TextField(axis: .vertical)，iOS 15 用精确高度管理的 UITextView）
struct AgyMultilineTextField: View {
    let placeholder: String
    @Binding var text: String
    var minLines: Int = 1
    var maxLines: Int = 5
    var font: Font = .system(size: 16)
    var uiFont: UIFont = .systemFont(ofSize: 16)
    var isFocused: Binding<Bool>? = nil
    var disableAutoCaps: Bool = false
    var disableAutocorrection: Bool = false

    @State private var measuredHeight: CGFloat = 0

    private var verticalInset: CGFloat { 7 }

    private var minHeight: CGFloat {
        ceil(uiFont.lineHeight * CGFloat(max(1, minLines)) + verticalInset * 2)
    }

    private var maxHeight: CGFloat {
        ceil(uiFont.lineHeight * CGFloat(max(minLines, maxLines)) + verticalInset * 2)
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            TextField(placeholder, text: $text, axis: .vertical)
                .font(font)
                .lineLimit(minLines...maxLines)
        } else {
            let activeH = max(minHeight, min(maxHeight, measuredHeight > 0 ? measuredHeight : minHeight))
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(font)
                        .foregroundStyle(Color(.placeholderText))
                        .padding(.top, verticalInset)
                        .allowsHitTesting(false)
                }
                AgyGrowingTextView(
                    text: $text,
                    calculatedHeight: $measuredHeight,
                    font: uiFont,
                    tintColor: nil,
                    verticalInset: verticalInset,
                    minHeight: minHeight,
                    maxHeight: maxHeight,
                    isFocused: isFocused,
                    disableAutoCaps: disableAutoCaps,
                    disableAutocorrection: disableAutocorrection
                )
                .frame(height: activeH)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 专供聊天底栏使用的 iOS 15 自适应多行输入框：
/// 1. 单行时严格 40pt 垂直居中，与两侧 40pt 圆形按钮像素级齐平；
/// 2. 外层任意区域轻触即可唤起键盘，绝不被未绑定 @FocusState 误杀；
/// 3. 超过 5 行后平滑切入内部滚动，不坍缩、不跳动。
struct AgyComposerInputView: View {
    @Binding var text: String
    let fontSize: CGFloat
    var tintColor: UIColor? = nil
    let isFocused: Binding<Bool>

    @State private var measuredHeight: CGFloat = 40

    private var uiFont: UIFont { .systemFont(ofSize: fontSize) }
    private var minHeight: CGFloat { 40 }
    private var verticalInset: CGFloat {
        max(6, ((minHeight - uiFont.lineHeight) * 0.5).rounded(.down))
    }
    private var maxHeight: CGFloat {
        ceil(uiFont.lineHeight * 5 + verticalInset * 2)
    }

    var body: some View {
        let activeH = max(minHeight, min(maxHeight, measuredHeight > 0 ? measuredHeight : minHeight))
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text("询问 Antigravity")
                    .font(.system(size: fontSize))
                    .foregroundStyle(Color(.placeholderText))
                    .lineLimit(1)
                    .padding(.top, verticalInset)
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
            }
            AgyGrowingTextView(
                text: $text,
                calculatedHeight: $measuredHeight,
                font: uiFont,
                tintColor: tintColor,
                verticalInset: verticalInset,
                minHeight: minHeight,
                maxHeight: maxHeight,
                isFocused: isFocused,
                disableAutoCaps: false,
                disableAutocorrection: false
            )
            .frame(height: activeH)
        }
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            if !isFocused.wrappedValue {
                isFocused.wrappedValue = true
            }
        }
    }
}

private final class AgyAutoGrowingUITextView: UITextView {
    var minPreferredHeight: CGFloat = 40
    var maxPreferredHeight: CGFloat = 132
    var pendingBecomeFirstResponder: Bool = false
    var onHeightChanged: ((CGFloat) -> Void)?
    private var lastReportedWidth: CGFloat = 0
    private var lastReportedHeight: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && pendingBecomeFirstResponder {
            pendingBecomeFirstResponder = false
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, !self.isFirstResponder else { return }
                self.becomeFirstResponder()
            }
        }
    }

    override var intrinsicContentSize: CGSize {
        let h = lastReportedHeight > 0 ? lastReportedHeight : minPreferredHeight
        return CGSize(width: UIView.noIntrinsicMetric, height: h)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width > 10 && abs(bounds.width - lastReportedWidth) > 0.5 {
            lastReportedWidth = bounds.width
            recalculateHeightIfNeeded()
        }
    }

    func recalculateHeightIfNeeded() {
        let targetW = bounds.width > 10 ? bounds.width : max(140, UIScreen.main.bounds.width - 160)
        let fitting = sizeThatFits(CGSize(width: targetW, height: .greatestFiniteMagnitude)).height
        let clamped = max(minPreferredHeight, min(maxPreferredHeight, ceil(fitting)))
        let shouldScroll = fitting > maxPreferredHeight + 1.5
        if isScrollEnabled != shouldScroll {
            isScrollEnabled = shouldScroll
        }
        if abs(clamped - lastReportedHeight) > 0.5 {
            lastReportedHeight = clamped
            invalidateIntrinsicContentSize()
            onHeightChanged?(clamped)
        }
    }
}

private struct AgyGrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var calculatedHeight: CGFloat
    let font: UIFont
    let tintColor: UIColor?
    let verticalInset: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    var isFocused: Binding<Bool>?
    let disableAutoCaps: Bool
    let disableAutocorrection: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> AgyAutoGrowingUITextView {
        let tv = AgyAutoGrowingUITextView()
        tv.delegate = context.coordinator
        tv.font = font
        tv.backgroundColor = .clear
        tv.textColor = AgyTheme.textPrimaryUI
        if let tintColor {
            tv.tintColor = tintColor
        }
        tv.textContainerInset = UIEdgeInsets(top: verticalInset, left: 1, bottom: verticalInset, right: 1)
        tv.textContainer.lineFragmentPadding = 0
        tv.isEditable = true
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.showsHorizontalScrollIndicator = false
        tv.alwaysBounceVertical = false
        tv.returnKeyType = .default
        tv.autocapitalizationType = disableAutoCaps ? .none : .sentences
        tv.autocorrectionType = disableAutocorrection ? .no : .default
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tv.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tv.minPreferredHeight = minHeight
        tv.maxPreferredHeight = maxHeight
        tv.text = text
        tv.onHeightChanged = { [weak coord = context.coordinator] newH in
            coord?.reportHeight(newH)
        }
        let wantInitialFocus = isFocused?.wrappedValue ?? false
        context.coordinator.lastExternalFocus = wantInitialFocus
        if wantInitialFocus {
            tv.pendingBecomeFirstResponder = true
        }
        DispatchQueue.main.async {
            tv.recalculateHeightIfNeeded()
        }
        return tv
    }

    func updateUIView(_ uiView: AgyAutoGrowingUITextView, context: Context) {
        let coord = context.coordinator
        coord.parent = self

        if text.isEmpty && !uiView.text.isEmpty {
            uiView.text = ""
        } else if uiView.markedTextRange == nil && uiView.text != text {
            uiView.text = text
        }
        if uiView.font != font {
            uiView.font = font
        }
        if let tintColor, uiView.tintColor != tintColor {
            uiView.tintColor = tintColor
        }
        let targetInset = UIEdgeInsets(top: verticalInset, left: 1, bottom: verticalInset, right: 1)
        if uiView.textContainerInset != targetInset {
            uiView.textContainerInset = targetInset
        }
        uiView.minPreferredHeight = minHeight
        uiView.maxPreferredHeight = maxHeight

        // 仅响应外部焦点状态的真实变化，绝不抢杀用户手指点触触发的 isFirstResponder
        if let isFocused {
            let desired = isFocused.wrappedValue
            if coord.lastExternalFocus != desired {
                coord.lastExternalFocus = desired
                if desired && !uiView.isFirstResponder {
                    DispatchQueue.main.async {
                        if uiView.window != nil && !uiView.isFirstResponder {
                            uiView.becomeFirstResponder()
                        }
                    }
                } else if !desired && uiView.isFirstResponder {
                    DispatchQueue.main.async {
                        if uiView.isFirstResponder {
                            uiView.resignFirstResponder()
                        }
                    }
                }
            }
        }

        uiView.recalculateHeightIfNeeded()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: AgyGrowingTextView
        var lastExternalFocus: Bool?

        init(_ parent: AgyGrowingTextView) {
            self.parent = parent
        }

        func reportHeight(_ newH: CGFloat) {
            guard abs(parent.calculatedHeight - newH) > 0.5 else { return }
            DispatchQueue.main.async {
                if abs(self.parent.calculatedHeight - newH) > 0.5 {
                    self.parent.calculatedHeight = newH
                }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            if parent.text != textView.text {
                parent.text = textView.text
            }
            if let growing = textView as? AgyAutoGrowingUITextView {
                growing.recalculateHeightIfNeeded()
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            lastExternalFocus = true
            if let f = parent.isFocused, !f.wrappedValue {
                DispatchQueue.main.async {
                    f.wrappedValue = true
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            lastExternalFocus = false
            if let f = parent.isFocused, f.wrappedValue {
                DispatchQueue.main.async {
                    f.wrappedValue = false
                }
            }
        }
    }
}

/// 独立全文划选弹窗（按需挂载单个 UITextView，既保证聊天列表零 UITextView 满帧流畅，又保留精确划词复制能力）
struct AgyTextSelectionSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = AppearanceSettings.shared
    @State private var copied = false

    var body: some View {
        AgyNavStack {
            AgyReadOnlySelectableTextView(
                text: text,
                fontSize: appearance.bodySize,
                tintColor: appearance.accentUIColor
            )
            .padding(.horizontal, 14)
            .background(AgyTheme.canvas.ignoresSafeArea())
            .navigationTitle("自由选择文本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? "已复制" : "复制全文") {
                        UIPasteboard.general.string = text
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                    }
                }
            }
        }
        .agyPresentationDetents([.medium, .large])
        .agyDragIndicatorVisible()
    }
}

private struct AgyReadOnlySelectableTextView: UIViewRepresentable {
    let text: String
    let fontSize: CGFloat
    let tintColor: UIColor

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.backgroundColor = .clear
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.alwaysBounceVertical = true
        tv.dataDetectorTypes = [.link]
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 2, bottom: 24, right: 2)
        tv.textContainer.lineFragmentPadding = 0
        tv.font = .systemFont(ofSize: fontSize)
        tv.textColor = AgyTheme.textPrimaryUI
        tv.tintColor = tintColor
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text { uiView.text = text }
        uiView.font = .systemFont(ofSize: fontSize)
        uiView.tintColor = tintColor
    }
}

/// iOS 14+ 原生 PHPickerViewController 多选图片选择器（完全替代 iOS 16+ PhotosPicker）
struct AgyPhotoPickerPresenter: UIViewControllerRepresentable {
    var maxSelectionLimit: Int = 9
    var onPicked: ([Data]) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = maxSelectionLimit
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: AgyPhotoPickerPresenter

        init(_ parent: AgyPhotoPickerPresenter) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else {
                parent.onCancel()
                return
            }
            let group = DispatchGroup()
            var indexed: [(Int, Data)] = []
            let lock = NSLock()
            for (idx, res) in results.enumerated() {
                let provider = res.itemProvider
                if provider.canLoadObject(ofClass: UIImage.self) {
                    group.enter()
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                        if let data, !data.isEmpty {
                            lock.lock()
                            indexed.append((idx, data))
                            lock.unlock()
                        } else {
                            provider.loadObject(ofClass: UIImage.self) { obj, _ in
                                if let img = obj as? UIImage, let jpg = img.jpegData(compressionQuality: 0.88) {
                                    lock.lock()
                                    indexed.append((idx, jpg))
                                    lock.unlock()
                                }
                                group.leave()
                            }
                            return
                        }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) {
                let ordered = indexed.sorted(by: { $0.0 < $1.0 }).map(\.1)
                self.parent.onPicked(ordered)
            }
        }
    }
}

/// 兼容 iOS 15 的 SwiftUI 视图离屏高清渲染（iOS 16+ 用 ImageRenderer，iOS 15 用 UIHostingController）
enum AgyViewRenderer {
    @MainActor
    static func renderImage<V: View>(of view: V, scale: CGFloat = 2.0, width: CGFloat = 390) -> UIImage? {
        if #available(iOS 16.0, *) {
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            return renderer.uiImage
        }
        let host = UIHostingController(rootView: view)
        let targetSize = host.sizeThatFits(in: CGSize(width: width, height: 10000))
        let w = max(1, ceil(targetSize.width > 0 ? targetSize.width : width))
        let h = max(1, ceil(max(100, targetSize.height)))
        host.view.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        host.view.backgroundColor = .clear
        let window = UIWindow(frame: CGRect(x: -w - 200, y: 0, width: w, height: h))
        window.rootViewController = host
        window.isHidden = false
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            if !host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true) {
                host.view.layer.render(in: ctx.cgContext)
            }
        }
        window.isHidden = true
        return img
    }
}
