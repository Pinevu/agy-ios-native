import SwiftUI
import UIKit

/// 系统分享面板（用于导出会话 Markdown / JSON 文件；兼容 iPad popover 锚点防崩溃）
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let keyWin = scenes.flatMap(\.windows).first(where: { $0.isKeyWindow })
                ?? scenes.first?.windows.first
            if let sourceView = keyWin?.rootViewController?.view ?? keyWin {
                pop.sourceView = sourceView
                pop.sourceRect = CGRect(
                    x: sourceView.bounds.midX,
                    y: sourceView.bounds.midY,
                    width: 1,
                    height: 1
                )
                pop.permittedArrowDirections = []
            }
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
