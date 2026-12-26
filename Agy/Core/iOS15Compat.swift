import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - iOS 15.0+ 轻量兼容垫片（支持 iOS 15.1.1 TrollStore 巨魔机，同时在 iOS 16+ 自动启用原生 API）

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

extension View {
    @ViewBuilder
    func agyPresentationDetents(_ detents: Set<AgyDetent>) -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDetents(Set(detents.map(\.native)))
        } else {
            self
        }
    }

    @ViewBuilder
    func agyDragIndicatorVisible() -> some View {
        if #available(iOS 16.0, *) {
            self.presentationDragIndicator(.visible)
        } else {
            self
        }
    }

    @ViewBuilder
    func agyScrollContentBackgroundHidden() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    @ViewBuilder
    func agyScrollDismissesKeyboardInteractively() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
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

/// 兼容 iOS 15 的多行自适应输入框（iOS 16+ 用原生 TextField(axis: .vertical)，iOS 15 用 UITextView）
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

    var body: some View {
        if #available(iOS 16.0, *) {
            TextField(placeholder, text: $text, axis: .vertical)
                .font(font)
                .lineLimit(minLines...maxLines)
        } else {
            AgyGrowingTextView(
                placeholder: placeholder,
                text: $text,
                font: uiFont,
                minLines: minLines,
                maxLines: maxLines,
                isFocused: isFocused,
                disableAutoCaps: disableAutoCaps,
                disableAutocorrection: disableAutocorrection
            )
        }
    }
}

private struct AgyGrowingTextView: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let font: UIFont
    let minLines: Int
    let maxLines: Int
    var isFocused: Binding<Bool>?
    let disableAutoCaps: Bool
    let disableAutocorrection: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = font
        tv.backgroundColor = .clear
        tv.textColor = .label
        tv.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.isScrollEnabled = false
        tv.autocapitalizationType = disableAutoCaps ? .none : .sentences
        tv.autocorrectionType = disableAutocorrection ? .no : .default
        tv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let label = UILabel()
        label.text = placeholder
        label.font = font
        label.textColor = .placeholderText
        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        tv.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: tv.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: tv.trailingAnchor),
            label.topAnchor.constraint(equalTo: tv.topAnchor, constant: 6)
        ])
        label.isHidden = !text.isEmpty
        context.coordinator.placeholderLabel = label
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        uiView.font = font
        context.coordinator.placeholderLabel?.font = font
        context.coordinator.placeholderLabel?.text = placeholder
        context.coordinator.placeholderLabel?.isHidden = !text.isEmpty

        if let isFocused {
            DispatchQueue.main.async {
                if isFocused.wrappedValue && !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                } else if !isFocused.wrappedValue && uiView.isFirstResponder {
                    uiView.resignFirstResponder()
                }
            }
        }
        updateScrollability(uiView)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        nil
    }

    private func updateScrollability(_ uiView: UITextView) {
        let lineH = font.lineHeight
        let maxH = ceil(lineH * CGFloat(max(1, maxLines)) + 12)
        let targetW = uiView.bounds.width > 0 ? uiView.bounds.width : UIScreen.main.bounds.width - 140
        let fitH = uiView.sizeThatFits(CGSize(width: targetW, height: .greatestFiniteMagnitude)).height
        let shouldScroll = fitH > maxH + 1
        if uiView.isScrollEnabled != shouldScroll {
            uiView.isScrollEnabled = shouldScroll
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: AgyGrowingTextView
        weak var placeholderLabel: UILabel?

        init(_ parent: AgyGrowingTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            placeholderLabel?.isHidden = !textView.text.isEmpty
            parent.updateScrollability(textView)
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if let f = parent.isFocused, !f.wrappedValue {
                DispatchQueue.main.async { f.wrappedValue = true }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if let f = parent.isFocused, f.wrappedValue {
                DispatchQueue.main.async { f.wrappedValue = false }
            }
        }
    }
}

/// iOS 15 安全的 UITextView 高度约束辅助：供 ChatView 输入框使用
struct AgyComposerInputView: View {
    @Binding var text: String
    let fontSize: CGFloat
    let isFocused: Binding<Bool>

    var body: some View {
        let lineH = UIFont.systemFont(ofSize: fontSize).lineHeight
        let minH = ceil(lineH + 12)
        let maxH = ceil(lineH * 5 + 12)
        AgyGrowingTextView(
            placeholder: "询问 Antigravity",
            text: $text,
            font: .systemFont(ofSize: fontSize),
            minLines: 1,
            maxLines: 5,
            isFocused: isFocused,
            disableAutoCaps: false,
            disableAutocorrection: false
        )
        .frame(minHeight: minH, maxHeight: maxH)
        .fixedSize(horizontal: false, vertical: true)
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
