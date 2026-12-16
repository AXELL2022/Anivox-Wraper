import AppKit
import Combine
import WebKit

/// The only application window: a native toolbar over the site in a WKWebView.
@MainActor
final class BrowserWindow: NSObject {
    private static let home = URL(string: "https://anivox.fun/")!

    let webView: WKWebView
    private let startup: URL
    private let window: NSWindow
    /// Open popups with their title observers; both go away with the window.
    private var popups: [NSWindow: AnyCancellable] = [:]
    private var observers: Set<AnyCancellable> = []

    override init() {
        let startup = LastPage.url ?? Self.home
        self.startup = startup

        let configuration = WKWebViewConfiguration()
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let content = configuration.userContentController
        let bridge = SiteBridge()
        content.addScriptMessageHandler(bridge, contentWorld: .page, name: "anivox")
        for script in SiteBridge.userScripts(startup: startup) { content.addUserScript(script) }

        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.underPageBackgroundColor = .black

        bridge.webView = webView
        self.webView = webView

        window = NSWindow(
            contentRect: webView.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init()

        webView.navigationDelegate = self
        webView.uiDelegate = self

        window.title = "Anivox"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 640, height: 480)
        window.contentView = webView
        window.delegate = self
        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact

        webView.publisher(for: \.title)
            .sink { [weak self] title in
                self?.window.title = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Anivox"
            }
            .store(in: &observers)
        webView.publisher(for: \.url)
            .compactMap { $0 }
            .sink { LastPage.remember($0) }
            .store(in: &observers)
        // Single-page navigation sends no window events that would refresh the buttons.
        webView.publisher(for: \.canGoBack)
            .merge(with: webView.publisher(for: \.canGoForward))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.window.toolbar?.validateVisibleItems() }
            .store(in: &observers)
    }

    func show() {
        if !window.setFrameUsingName("main") { window.center() }
        window.setFrameAutosaveName("main")
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(webView)
        webView.load(URLRequest(url: startup))
    }

    @objc func goHome(_ sender: Any?) {
        webView.load(URLRequest(url: Self.home))
    }

    private func isWeb(_ url: URL) -> Bool {
        url.scheme == "https" || url.scheme == "http"
    }
}

// MARK: - Toolbar

extension BrowserWindow: NSToolbarDelegate {
    private static let buttons: [(id: String, title: String, symbol: String, action: Selector)] = [
        ("back", "Назад", "chevron.left", #selector(WKWebView.goBack(_:))),
        ("forward", "Вперёд", "chevron.right", #selector(WKWebView.goForward(_:))),
        ("reload", "Обновить", "arrow.clockwise", #selector(WKWebView.reload(_:))),
        ("home", "Домой", "house", #selector(BrowserWindow.goHome(_:))),
    ]

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.buttons.map { NSToolbarItem.Identifier($0.id) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let button = Self.buttons.first(where: { $0.id == identifier.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = button.title
        item.toolTip = button.title
        item.image = NSImage(systemSymbolName: button.symbol, accessibilityDescription: button.title)
        item.isBordered = true
        item.isNavigational = true
        item.action = button.action
        // WKWebView validates its own back/forward/reload actions.
        item.target = button.id == "home" ? self : webView
        return item
    }
}

// MARK: - Windows

extension BrowserWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow else { return }
        if closed === window {
            NSApp.terminate(nil)
        } else {
            popups[closed] = nil
        }
    }
}

// MARK: - Navigation

extension BrowserWindow: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        // window.open() without an address has no scheme yet.
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            return .allow
        }
        if ["https", "http", "about", "blob", "data"].contains(scheme) { return .allow }
        // mailto:, tg:, discord: and the like open in their own application, only on a click.
        if navigationAction.navigationType == .linkActivated, scheme != "file" {
            NSWorkspace.shared.open(url)
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        let error = error as NSError
        // Only network errors; a navigation replaced by another one is not a failure.
        guard webView === self.webView, error.domain == NSURLErrorDomain,
            error.code != NSURLErrorCancelled
        else { return }
        let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? Self.home
        let alert = NSAlert()
        alert.messageText = "Не удалось открыть сайт"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "Повторить")
        alert.addButton(withTitle: "Закрыть")
        Task {
            if await alert.beginSheetModal(for: window) == .alertFirstButtonReturn {
                webView.load(URLRequest(url: failed))
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }
}

// MARK: - Popups, dialogs, uploads

extension BrowserWindow: WKUIDelegate {
    /// Same rules as the WinUI shell: site links stay in this window, other links go to the
    /// default browser, popups opened by scripts or with a size (social sign-in) get a window.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if isSiteURL(url) {
                self.webView.load(navigationAction.request)
                return nil
            }
            if navigationAction.navigationType == .linkActivated, windowFeatures.width == nil,
                isWeb(url)
            {
                NSWorkspace.shared.open(url)
                return nil
            }
        }

        // No site scripts and no native bridge in popups.
        configuration.userContentController = WKUserContentController()
        let size = NSSize(
            width: max(windowFeatures.width?.doubleValue ?? 600, 400),
            height: max(windowFeatures.height?.doubleValue ?? 700, 400))
        let popup = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        let popupWindow = NSWindow(
            contentRect: popup.frame, styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        popupWindow.isReleasedWhenClosed = false
        popupWindow.contentView = popup
        popupWindow.delegate = self
        // The host in the title shows whose sign-in page this is.
        popups[popupWindow] = popup.publisher(for: \.url)
            .sink { [weak popupWindow] url in popupWindow?.title = url?.host ?? "Anivox" }
        popupWindow.center()
        popupWindow.makeKeyAndOrderFront(nil)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView !== self.webView { webView.window?.close() }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        _ = await ask(message, frame, webView, buttons: ["OK"])
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await ask(message, frame, webView, buttons: ["OK", "Отмена"]) == .alertFirstButtonReturn
    }

    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return await panel.beginSheetModal(for: webView.window ?? window) == .OK ? panel.urls : nil
    }

    private func ask(
        _ message: String, _ frame: WKFrameInfo, _ webView: WKWebView, buttons: [String]
    ) async -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        return await alert.beginSheetModal(for: webView.window ?? window)
    }
}
