import UIKit
import UniformTypeIdentifiers

/// 纯 UIKit 原生文件选择器：
/// 1. 绕开 SwiftUI `.fileImporter` 在 iOS 18 中与 Menu / 多 sheet 冲突导致的「选择确认卡死」；
/// 2. 使用 `asCopy: true` 由系统直接拷贝至 App 私有 tmp/Inbox，避免安全作用域与 NSFileCoordinator 阻塞；
/// 3. 默认单选点击即返回（无需二次点击「打开」确认），支持 `[.data, .content]` 覆盖全部文件并排除文件夹误选。
@MainActor
final class NativeDocumentPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    static let shared = NativeDocumentPicker()

    private var onPick: (([URL]) -> Void)?
    private var onCancel: (() -> Void)?
    private var isPresenting = false

    private override init() { super.init() }

    func present(
        allowsMultipleSelection: Bool = false,
        onPick: @escaping ([URL]) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        if isPresenting {
            // 防止前一次未正常回调时永久锁死
            cleanup()
        }
        guard let presenter = Self.topViewController() else {
            onCancel?()
            return
        }

        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.data, .content],
            asCopy: true
        )
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        picker.modalPresentationStyle = .formSheet
        picker.presentationController?.delegate = self

        if let pop = picker.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.maxY - 60,
                width: 1,
                height: 1
            )
            pop.permittedArrowDirections = []
        }

        self.onPick = onPick
        self.onCancel = onCancel
        self.isPresenting = true

        presenter.present(picker, animated: true) { [weak self] in
            if picker.presentingViewController == nil {
                self?.finishCancelled()
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let cb = onPick
        cleanup()
        cb?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishCancelled()
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishCancelled()
    }

    private func finishCancelled() {
        let cb = onCancel
        cleanup()
        cb?()
    }

    private func cleanup() {
        onPick = nil
        onCancel = nil
        isPresenting = false
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        let keyWindow = scenes
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? scenes.first?.windows.first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
