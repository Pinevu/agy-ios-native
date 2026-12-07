import SwiftUI
import WebKit
import UIKit

/// 对标 OpenMinis WebPreviewSheet：原生 WKWebView 实时渲染 HTML / SVG / 网页产物
enum WebPreviewContent: Identifiable {
    case html(code: String, title: String)
    case svg(code: String, title: String)
    case url(URL, title: String)

    var id: String {
        switch self {
        case .html(let c, let t): return "html|\(t)|\(c.hashValue)"
        case .svg(let c, let t):  return "svg|\(t)|\(c.hashValue)"
        case .url(let u, let t):  return "url|\(t)|\(u.absoluteString)"
        }
    }

    var title: String {
        switch self {
        case .html(_, let t), .svg(_, let t), .url(_, let t): return t
        }
    }

    var shareText: String? {
        switch self {
        case .html(let c, _), .svg(let c, _): return c
        case .url(let u, _): return u.absoluteString
        }
    }
}

struct WebPreviewSheet: View {
    let content: WebPreviewContent
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var appearance = AppearanceSettings.shared

    @State private var isLoading = true
    @State private var progress: Double = 0.0
    @State private var pageTitle: String = ""
    @State private var reloadToken = UUID()
    @State private var shareFileURL: URL?
    @State private var alertMessage: String?

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                PreviewWebView(
                    content: content,
                    reloadToken: reloadToken,
                    isLoading: $isLoading,
                    progress: $progress,
                    pageTitle: $pageTitle,
                    jsAlertMessage: $alertMessage
                )
                .ignoresSafeArea(edges: .bottom)

                if isLoading || (progress > 0 && progress < 1.0) {
                    ProgressView(value: max(0.05, min(1.0, progress)))
                        .progressViewStyle(.linear)
                        .tint(appearance.accent)
                }
            }
            .navigationTitle(pageTitle.isEmpty ? content.title : pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        reloadToken = UUID()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }

                    if case .url(let u, _) = content {
                        Button {
                            UIApplication.shared.open(u)
                        } label: {
                            Image(systemName: "safari")
                        }
                    } else if let text = content.shareText {
                        Button {
                            let ext: String = {
                                if case .svg = content { return "svg" }
                                return "html"
                            }()
                            let dst = FileManager.default.temporaryDirectory
                                .appendingPathComponent("preview_\(Int(Date().timeIntervalSince1970)).\(ext)")
                            do {
                                try text.write(to: dst, atomically: true, encoding: .utf8)
                                shareFileURL = dst
                            } catch {
                                alertMessage = "导出预览文件失败：\(error.localizedDescription)"
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
            .sheet(isPresented: Binding(
                get: { shareFileURL != nil },
                set: { if !$0 { shareFileURL = nil } }
            )) {
                if let url = shareFileURL {
                    ActivityShareSheet(items: [url])
                }
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("确定", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }
}

private struct PreviewWebView: UIViewRepresentable {
    let content: WebPreviewContent
    let reloadToken: UUID
    @Binding var isLoading: Bool
    @Binding var progress: Double
    @Binding var pageTitle: String
    @Binding var jsAlertMessage: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.allowsInlineMediaPlayback = true
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        wv.isOpaque = false
        wv.backgroundColor = .systemBackground
        wv.scrollView.backgroundColor = .systemBackground
        context.coordinator.observeProgress(of: wv)
        context.coordinator.lastReloadToken = reloadToken
        load(in: wv)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            load(in: uiView)
        }
    }

    private func load(in wv: WKWebView) {
        switch content {
        case .html(let code, _):
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            let wrapped: String
            if trimmed.lowercased().contains("<html") || trimmed.lowercased().contains("<!doctype") {
                wrapped = code
            } else {
                wrapped = """
                <!DOCTYPE html>
                <html><head>
                <meta charset="utf-8">
                <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=4">
                <style>
                :root { color-scheme: light dark; }
                body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 16px; line-height: 1.55; }
                img, svg, canvas, video { max-width: 100%; height: auto; }
                </style>
                </head><body>\(code)</body></html>
                """
            }
            wv.loadHTMLString(wrapped, baseURL: nil)

        case .svg(let code, _):
            let wrapped = """
            <!DOCTYPE html>
            <html><head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=5">
            <style>
            :root { color-scheme: light dark; }
            html, body { margin: 0; padding: 16px; min-height: 100vh; display: flex; align-items: center; justify-content: center; background: transparent; }
            svg { max-width: 100%; height: auto; }
            </style>
            </head><body>\(code)</body></html>
            """
            wv.loadHTMLString(wrapped, baseURL: nil)

        case .url(let u, _):
            wv.load(URLRequest(url: u))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let parent: PreviewWebView
        var lastReloadToken = UUID()
        private var progressObs: NSKeyValueObservation?

        init(_ parent: PreviewWebView) { self.parent = parent }

        deinit {
            progressObs?.invalidate()
        }

        func observeProgress(of webView: WKWebView) {
            progressObs?.invalidate()
            progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                let val = wv.estimatedProgress
                DispatchQueue.main.async {
                    self?.parent.progress = val
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.isLoading = true
                self.parent.progress = max(0.08, webView.estimatedProgress)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.parent.isLoading = false
                self.parent.progress = 1.0
                if let t = webView.title, !t.isEmpty {
                    self.parent.pageTitle = t
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.parent.isLoading = false
                self.parent.progress = 1.0
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.parent.isLoading = false
                self.parent.progress = 1.0
            }
        }

        // 处理 target="_blank" 外链在当前预览页内打开
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping () -> Void
        ) {
            DispatchQueue.main.async {
                self.parent.jsAlertMessage = message
            }
            completionHandler()
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (Bool) -> Void
        ) {
            DispatchQueue.main.async {
                self.parent.jsAlertMessage = message
            }
            completionHandler(false)
        }
    }
}
