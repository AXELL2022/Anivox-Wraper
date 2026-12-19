import AppKit
import Combine
import WebKit

/// Shikimori over the site (port of GTK `shikimori.rs`; rules in `anivox_core::shikimori_overlay`).
///
/// A second web view with its own content controller: no Anivox scripts, no bridge, no ad filter.
/// Only `https://shikimori.io` itself may close the overlay (Esc on its page); social sign-in
/// opens in popups. Closing destroys the view; reopening starts at the title of the site page or
/// at the Shikimori home page. While it is open Discord shows only the kind of Shikimori page.
@MainActor
final class ShikimoriOverlay: NSObject {
    private static let closeHandler = "anivoxShikimoriClose"
    private static let escapeScript = """
        (() => {
            if (location.origin !== 'https://shikimori.io' || window !== window.top) return;
            const handler = window.webkit?.messageHandlers?.anivoxShikimoriClose;
            if (!handler) return;
            document.addEventListener('keydown', event => {
                if (event.key === 'Escape' && !event.defaultPrevented) {
                    event.preventDefault();
                    handler.postMessage('close');
                }
            });
        })();
        """

    /// Called after the overlay opened or closed (the toolbar button follows it).
    var onChange: ((Bool) -> Void)?

    private let host: NSView
    private let site: WKWebView
    private let popups: Popups
    private var root: NSView?
    private var view: WKWebView?
    private var observers: Set<AnyCancellable> = []
    private var activity: Task<Void, Never>?

    var isOpen: Bool { root != nil }

    init(host: NSView, site: WKWebView, popups: Popups) {
        self.host = host
        self.site = site
        self.popups = popups
    }

    func toggle() {
        if isOpen { close() } else { open() }
    }

    func open() {
        guard root == nil else { return }
        let content = WKUserContentController()
        content.addUserScript(
            WKUserScript(source: Self.escapeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        content.add(CloseMessages(overlay: self), name: Self.closeHandler)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = content
        configuration.preferences.isElementFullscreenEnabled = true
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true

        let root = NSView(frame: host.bounds)
        root.autoresizingMask = [.width, .height]
        let backdrop = Backdrop(frame: root.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.onClick = { [weak self] in self?.close() }
        root.addSubview(backdrop)

        let panel = Panel()
        panel.onCancel = { [weak self] in self?.close() }
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 12
        panel.layer?.masksToBounds = true
        panel.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        panel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(panel)

        let header = self.header(for: view)
        header.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(header)
        panel.addSubview(view)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            panel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            panel.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            panel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            header.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 6),
            header.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -6),
            header.topAnchor.constraint(equalTo: panel.topAnchor, constant: 4),
            header.heightAnchor.constraint(equalToConstant: 32),
            view.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            view.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            view.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        ])

        host.addSubview(root)
        self.root = root
        self.view = view
        let start = Core.string(anivox_shikimori_start_url(site.url?.absoluteString ?? ""))
            ?? "https://shikimori.io/"
        if let url = URL(string: start) { view.load(URLRequest(url: url)) }
        host.window?.makeFirstResponder(view)
        activity = Task { [weak self] in
            while !Task.isCancelled {
                guard let overlay = self else { return }
                overlay.report(overlay.view?.url?.absoluteString ?? "")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        onChange?(true)
    }

    func close() {
        guard let root, let view else { return }
        activity?.cancel()
        activity = nil
        observers.removeAll()
        view.configuration.userContentController.removeScriptMessageHandler(forName: Self.closeHandler)
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        root.removeFromSuperview()
        self.root = nil
        self.view = nil
        report(nil)
        host.window?.makeFirstResponder(site)
        onChange?(false)
    }

    /// The page from `shikimori.io` asked to close the overlay.
    fileprivate func closeRequested(_ message: WKScriptMessage) {
        guard let view, message.webView === view, message.frameInfo.isMainFrame,
            anivox_is_shikimori_url(originString(message.frameInfo.securityOrigin) + "/"),
            anivox_is_shikimori_url(view.url?.absoluteString ?? "")
        else { return }
        close()
    }

    /// Discord: the kind of Shikimori page, or (nil) the player's status again.
    private func report(_ page: String?) {
        Task {
            let result = await Core.shared.background {
                Core.shared.call { handle, out in
                    if let page { return anivox_shikimori_activity(handle, page, out) }
                    return anivox_shikimori_activity(handle, nil, out)
                }
            }
            if case .failure(let error) = result { NSLog("Discord: %@", error.message) }
        }
    }

    private func header(for view: WKWebView) -> NSStackView {
        let back = ClosureButton(symbol: "chevron.left", tip: "Назад") { [weak view] in view?.goBack() }
        let forward = ClosureButton(symbol: "chevron.right", tip: "Вперёд") { [weak view] in
            view?.goForward()
        }
        let reload = ClosureButton(symbol: "arrow.clockwise", tip: "Обновить") { [weak view] in
            view?.reload()
        }
        let close = ClosureButton(symbol: "xmark", tip: "Закрыть Shikimori (Esc)") { [weak self] in
            self?.close()
        }
        for button in [back, forward, reload, close] { button.isBordered = false }
        let title = NSTextField(labelWithString: "Shikimori")
        title.font = .boldSystemFont(ofSize: 13)
        title.alignment = .center
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [back, forward, reload, title, close])
        header.orientation = .horizontal
        header.spacing = 4
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)

        view.publisher(for: \.title)
            .sink { text in title.stringValue = text.flatMap { $0.isEmpty ? nil : $0 } ?? "Shikimori" }
            .store(in: &observers)
        view.publisher(for: \.canGoBack).sink { back.isEnabled = $0 }.store(in: &observers)
        view.publisher(for: \.canGoForward).sink { forward.isEnabled = $0 }.store(in: &observers)
        return header
    }
}

extension ShikimoriOverlay: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        return url.scheme == "https" || url.absoluteString == "about:blank" ? .allow : .cancel
    }
}

extension ShikimoriOverlay: WKUIDelegate {
    /// Engine-managed sign-in popups (VK, Google...) with no access to Anivox.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.request.url.map({ $0.scheme == "https" }) ?? true else { return nil }
        return popups.open(configuration: configuration, features: windowFeatures)
    }
}

/// The content controller keeps its handler alive; the overlay is held weakly.
@MainActor
private final class CloseMessages: NSObject, WKScriptMessageHandler {
    private weak var overlay: ShikimoriOverlay?

    init(overlay: ShikimoriOverlay) {
        self.overlay = overlay
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        overlay?.closeRequested(message)
    }
}

/// Dimmed site behind the panel; a click closes the overlay.
private final class Backdrop: NSView {
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func mouseUp(with event: NSEvent) { onClick?() }
}

/// Esc that the page did not handle reaches the responder chain as `cancelOperation`.
private final class Panel: NSView {
    var onCancel: (() -> Void)?

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}
