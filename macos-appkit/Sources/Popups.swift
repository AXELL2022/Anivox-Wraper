import AppKit
import Combine
import WebKit

/// Windows for pages opened by scripts (social sign-in for the site and for Shikimori). They get
/// no site scripts and no native bridge, only https pages, and close with their page.
@MainActor
final class Popups: NSObject {
    private var windows: [NSWindow: AnyCancellable] = [:]

    /// The popup's web view; WebKit requires the configuration it passed in.
    func open(configuration: WKWebViewConfiguration, features: WKWindowFeatures) -> WKWebView {
        configuration.userContentController = WKUserContentController()
        let size = NSSize(
            width: max(features.width?.doubleValue ?? 600, 400),
            height: max(features.height?.doubleValue ?? 700, 400))
        let view = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        let window = NSWindow(
            contentRect: view.frame, styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.delegate = self
        // The host in the title shows whose sign-in page this is.
        windows[window] = view.publisher(for: \.url)
            .sink { [weak window] url in window?.title = url?.host ?? "Anivox" }
        window.center()
        window.makeKeyAndOrderFront(nil)
        return view
    }

    private func ask(_ message: String, _ webView: WKWebView, buttons: [String]) async
        -> NSApplication.ModalResponse
    {
        let alert = NSAlert()
        alert.messageText = webView.url?.host ?? "Anivox"
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        guard let window = webView.window else { return alert.runModal() }
        return await alert.beginSheetModal(for: window)
    }
}

extension Popups: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        windows[window] = nil
    }
}

extension Popups: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let scheme = navigationAction.request.url?.scheme?.lowercased() else { return .allow }
        return ["https", "about", "blob", "data"].contains(scheme) ? .allow : .cancel
    }
}

extension Popups: WKUIDelegate {
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        open(configuration: configuration, features: windowFeatures)
    }

    func webViewDidClose(_ webView: WKWebView) {
        webView.window?.close()
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        _ = await ask(message, webView, buttons: ["OK"])
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await ask(message, webView, buttons: ["OK", "Отмена"]) == .alertFirstButtonReturn
    }
}
