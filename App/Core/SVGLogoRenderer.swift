import DesignSystem
import UIKit
import WebKit

/// Draws SVG logos to PNG, as iOS has no other SVG decoder.
///
/// The SVG comes from an email, so it is only ever loaded through an `<img>`, which can't run scripts
/// or fetch anything, in a web view with JavaScript off and a policy that blocks the network.
@MainActor
final class SVGLogoRenderer: NSObject, WKNavigationDelegate {
    nonisolated static let pixelSize: CGFloat = 144
    private static let timeout: Duration = .seconds(5)

    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var previous: Task<Data?, Never>?

    /// Returns nil if the logo couldn't be drawn. Logos are drawn one at a time.
    func render(svg: Data) async -> Data? {
        let last = previous
        let task = Task { () -> Data? in
            _ = await last?.value
            return await draw(svg)
        }
        previous = task
        return await task.value
    }

    private func draw(_ svg: Data) async -> Data? {
        let webView = self.webView ?? makeWebView()
        self.webView = webView
        let html = """
        <!DOCTYPE html><html><head>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>html,body{margin:0;height:100%}img{display:block;width:100%;height:100%;object-fit:contain}</style>
        </head><body><img src="data:image/svg+xml;base64,\(svg.base64EncodedString())"></body></html>
        """
        let timeout = Task {
            try await Task.sleep(for: Self.timeout)
            finishLoad(false)
        }
        defer { timeout.cancel() }
        let loaded = await withCheckedContinuation { continuation in
            loadContinuation = continuation
            webView.loadHTMLString(html, baseURL: nil)
        }
        guard loaded else {
            // Start afresh next time rather than reuse a web view that may still be loading.
            webView.navigationDelegate = nil
            webView.stopLoading()
            self.webView = nil
            return nil
        }
        // A broken picture would otherwise be drawn as a blank square.
        let js = "document.images[0].complete && document.images[0].naturalWidth > 0"
        guard (try? await webView.evaluateJavaScript(js, in: nil, contentWorld: .defaultClient)) as? Bool == true else { return nil }
        guard let image = try? await webView.takeSnapshot(configuration: nil), let png = image.pngData() else { return nil }
        return AvatarStore.normalize(png, background: ThemePalette.UIKit.senderPictureBackground)
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let side = Self.pixelSize / 2
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: side, height: side), configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = ThemePalette.UIKit.senderPictureBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        return webView
    }

    private func finishLoad(_ succeeded: Bool) {
        loadContinuation?.resume(returning: succeeded)
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoad(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finishLoad(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finishLoad(false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoad(false)
    }
}
