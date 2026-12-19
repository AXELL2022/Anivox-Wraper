import AppKit
import Combine
import WebKit

/// The only application window: a native toolbar over the site in a WKWebView, with the
/// recovery screen and the Shikimori overlay above it.
@MainActor
final class BrowserWindow: NSObject {
    private static let home = URL(string: "https://anivox.fun/")!

    let webView: WKWebView
    let settings = SettingsPanel()
    let connection = ConnectionPanel()
    private(set) var updater: Updater!
    private let startup: URL
    private let window: NSWindow
    private let content: NSView
    private let recovery: RecoveryView
    private let adblock: Adblock
    private let popups = Popups()
    private var player: PlayerButton!
    private var shikimori: ShikimoriOverlay!
    private var shikimoriButton: NSButton?
    private var settingsButton: NSButton?
    private var observers: Set<AnyCancellable> = []

    override init() {
        let startup = LastPage.url ?? Self.home
        self.startup = startup

        let configuration = WKWebViewConfiguration()
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let userContent = configuration.userContentController
        let bridge = SiteBridge()
        userContent.addScriptMessageHandler(bridge, contentWorld: .page, name: "anivox")
        userContent.addUserScript(SiteBridge.userScript(startup: startup))
        let blockAds = (try? PlayerSettings.load().get())?.blockAds ?? true
        adblock = Adblock(content: userContent, enabled: blockAds)

        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.underPageBackgroundColor = .black
        webView.autoresizingMask = [.width, .height]
        bridge.webView = webView
        self.webView = webView

        content = NSView(frame: webView.frame)
        content.addSubview(webView)
        recovery = RecoveryView(frame: webView.frame)
        recovery.autoresizingMask = [.width, .height]
        content.addSubview(recovery)

        window = NSWindow(
            contentRect: webView.frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        super.init()

        player = PlayerButton(site: webView)
        shikimori = ShikimoriOverlay(host: content, site: webView, popups: popups)
        shikimori.onChange = { [weak self] open in self?.shikimoriButton?.state = open ? .on : .off }
        updater = Updater(window: window)
        updater.onAvailable = { [weak self] available in self?.showUpdateButton(available) }
        settings.onBlockAds = { [weak self] enabled in self?.adblock.setEnabled(enabled) }
        recovery.onRetry = { [weak self] in self?.retry() }
        recovery.onMirror = { [weak self] in self?.webView.load(URLRequest(url: RecoveryView.mirror)) }
        recovery.onHome = { [weak self] in self?.goHome(nil) }
        Core.shared.onEvent = { [weak self] event in self?.handle(event) }

        webView.navigationDelegate = self
        webView.uiDelegate = self

        window.title = "Anivox"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 800, height: 520)
        window.contentView = content
        window.delegate = self
        let toolbar = NSToolbar(identifier: "main")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact

        webView.publisher(for: \.title)
            .sink { [weak self] title in
                self?.window.title = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Anivox"
            }
            .store(in: &observers)
        webView.publisher(for: \.url)
            .compactMap { $0 }
            .sink { url in
                LastPage.remember(url)
                if isSiteURL(url) { anivox_set_page(Core.shared.handle, url.absoluteString) }
            }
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
        updater.checkLater()
    }

    @objc func goHome(_ sender: Any?) {
        webView.load(URLRequest(url: Self.home))
    }

    @objc func launchMpv(_ sender: Any?) {
        player.launch()
    }

    @objc func toggleShikimori(_ sender: Any?) {
        shikimori.toggle()
    }

    @objc func showSettings(_ sender: Any?) {
        if let settingsButton { settings.show(relativeTo: settingsButton) }
    }

    private func retry() {
        if let url = webView.url, isWeb(url) {
            webView.load(URLRequest(url: url))
        } else {
            goHome(nil)
        }
    }

    /// Events of the core. Element fullscreen is WebKit's own window on macOS, so the
    /// `fullscreen` event needs nothing from the shell.
    private func handle(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "status":
            player.show(status: event)
        case "siteReady":
            if let generation = (event["generation"] as? NSNumber)?.uint64Value {
                recovery.finish(generation)
            }
        default:
            break
        }
    }

    private func isWeb(_ url: URL) -> Bool {
        url.scheme == "https" || url.scheme == "http"
    }
}

// MARK: - Toolbar

extension BrowserWindow: NSToolbarDelegate {
    private static let navigation: [(id: String, title: String, symbol: String, action: Selector)] = [
        ("back", "Назад", "chevron.left", #selector(WKWebView.goBack(_:))),
        ("forward", "Вперёд", "chevron.right", #selector(WKWebView.goForward(_:))),
        ("reload", "Обновить", "arrow.clockwise", #selector(WKWebView.reload(_:))),
        ("home", "Домой", "house", #selector(BrowserWindow.goHome(_:))),
    ]
    private static let update = NSToolbarItem.Identifier("update")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.navigation.map { NSToolbarItem.Identifier($0.id) }
            + [
                NSToolbarItem.Identifier("mpv"), NSToolbarItem.Identifier("shikimori"), .flexibleSpace,
                NSToolbarItem.Identifier("connection"), NSToolbarItem.Identifier("settings"),
            ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [Self.update]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        if let button = Self.navigation.first(where: { $0.id == identifier.rawValue }) {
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
        switch identifier.rawValue {
        case "mpv":
            item.label = "MPV"
            item.view = player.view
        case "shikimori":
            let button = ClosureButton(title: "Shikimori") { [weak self] in self?.shikimori.toggle() }
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .texturedRounded
            button.toolTip = "Открыть Shikimori поверх сайта"
            shikimoriButton = button
            item.label = "Shikimori"
            item.view = button
        case "update":
            let button = ClosureButton(title: "Обновление") { [weak self] in self?.updater.present() }
            button.bezelStyle = .texturedRounded
            button.bezelColor = .controlAccentColor
            button.toolTip = "Доступна новая версия Anivox"
            item.label = "Обновление"
            item.view = button
        case "connection":
            let button = ClosureButton(symbol: "wifi", tip: "Проверить соединение: интернет или сайт") {}
            button.setAction { [weak self, weak button] in
                if let button { self?.connection.show(relativeTo: button) }
            }
            item.label = "Соединение"
            item.view = button
        case "settings":
            let button = ClosureButton(symbol: "gearshape", tip: "Настройки Anivox") {}
            button.setAction { [weak self, weak button] in
                if let button { self?.settings.show(relativeTo: button) }
            }
            settingsButton = button
            item.label = "Настройки"
            item.view = button
        default:
            return nil
        }
        return item
    }

    private func showUpdateButton(_ available: Bool) {
        guard let toolbar = window.toolbar else { return }
        let index = toolbar.items.firstIndex { $0.itemIdentifier == Self.update }
        if available, index == nil {
            let at = toolbar.items.firstIndex { $0.itemIdentifier.rawValue == "connection" } ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: Self.update, at: at)
        } else if !available, let index {
            toolbar.removeItem(at: index)
        }
    }
}

// MARK: - Windows

extension BrowserWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === window { NSApp.terminate(nil) }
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

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        recovery.begin()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        recovery.finishExternal(webView.url)
    }

    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    private func failed(_ error: Error) {
        let error = error as NSError
        // A newer navigation or a download cancels the old load: not a failure.
        let interrupted = error.domain == "WebKitErrorDomain" && error.code == 102
        guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled), !interrupted
        else { return }
        let failing = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? ""
        recovery.fail([failing, error.localizedDescription].filter { !$0.isEmpty }.joined(separator: "\n"))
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
        return popups.open(configuration: configuration, features: windowFeatures)
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        _ = await ask(message, frame, buttons: ["OK"])
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await ask(message, frame, buttons: ["OK", "Отмена"]) == .alertFirstButtonReturn
    }

    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    private func ask(_ message: String, _ frame: WKFrameInfo, buttons: [String]) async
        -> NSApplication.ModalResponse
    {
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        return await alert.beginSheetModal(for: window)
    }
}
