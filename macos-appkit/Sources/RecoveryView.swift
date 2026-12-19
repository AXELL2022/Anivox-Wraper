import AppKit

/// Loading watchdog and the recovery screen over the site (port of GTK `site_recovery.rs`).
///
/// A navigation starts a new attempt (generation). `site-lifecycle.js` reports when the site's
/// app has really mounted; after 25 s without that the screen offers to retry, open the mirror
/// or the home page, or keep waiting. A timeout is not proof of a network failure, so a slow
/// page may still finish later.
@MainActor
final class RecoveryView: NSView {
    static let mirror = URL(string: "https://anivox.me/")!
    private static let watchdog: UInt64 = 25_000_000_000

    var onRetry: (() -> Void)?
    var onMirror: (() -> Void)?
    var onHome: (() -> Void)?

    private let spinner = NSProgressIndicator()
    private let title = RecoveryView.label("", size: 24, weight: .semibold)
    private let message = RecoveryView.label("", size: 14, color: NSColor(white: 0.72, alpha: 1))
    private let detail = RecoveryView.label("", size: 12, color: NSColor(white: 0.8, alpha: 1))
    private let actions = NSStackView()
    private let wait = NSButton(title: "Продолжить ожидание", target: nil, action: nil)
    private var dismissed: UInt64?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 0.063, green: 0.063, blue: 0.094, alpha: 1).cgColor
        appearance = NSAppearance(named: .darkAqua)

        spinner.style = .spinning
        spinner.controlSize = .regular
        detail.isSelectable = true
        detail.drawsBackground = true
        detail.backgroundColor = NSColor(white: 0.05, alpha: 0.6)
        message.preferredMaxLayoutWidth = 420
        detail.preferredMaxLayoutWidth = 420

        let retry = button("Повторить загрузку") { [weak self] in self?.onRetry?() }
        retry.keyEquivalent = "\r"
        actions.orientation = .horizontal
        actions.spacing = 8
        actions.setViews(
            [
                retry, button("На зеркало") { [weak self] in self?.onMirror?() },
                button("На главную") { [weak self] in self?.onHome?() },
            ], in: .center)
        wait.bezelStyle = .inline
        wait.isBordered = false
        wait.target = self
        wait.action = #selector(keepWaiting)

        let brand = Self.label("ANIVOX", size: 13, weight: .bold, color: NSColor(white: 0.83, alpha: 1))
        let footnote = Self.label(
            "Anivox Desktop · Немного терпения — и можно смотреть", size: 11,
            color: NSColor(white: 0.5, alpha: 1))
        let column = NSStackView(views: [brand, spinner, title, message, detail, actions, wait, footnote])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 14
        column.setCustomSpacing(28, after: brand)
        column.setCustomSpacing(22, after: detail)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: centerXAnchor),
            column.centerYAnchor.constraint(equalTo: centerYAnchor),
            column.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A new navigation of the site view: show the loading screen and arm the watchdog.
    func begin() {
        let generation = anivox_load_begin(Core.shared.handle)
        render()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.watchdog)
            if anivox_load_timeout(Core.shared.handle, generation) { self?.render() }
        }
    }

    /// The site app mounted for `generation` (`siteReady` from the core).
    func finish(_ generation: UInt64) {
        if anivox_load_finish(Core.shared.handle, generation) { render() }
    }

    /// A foreign document (a sign-in page) finished loading.
    func finishExternal(_ url: URL?) {
        guard let url else { return }
        if anivox_load_finish_external(Core.shared.handle, url.absoluteString) { render() }
    }

    func fail(_ text: String) {
        anivox_load_fail(Core.shared.handle, text)
        render()
    }

    private struct State: Decodable {
        let phase: String
        let detail: String?
        let generation: UInt64
    }

    private func render() {
        guard case .success(let json) = Core.shared.call({ anivox_load_state($0, $1) }),
            let state = Core.decode(State.self, json)
        else {
            isHidden = true
            return
        }
        isHidden = state.phase == "ready" || dismissed == state.generation
        let loading = state.phase == "loading"
        spinner.isHidden = !loading
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        actions.isHidden = loading
        wait.isHidden = loading
        switch state.phase {
        case "timeout":
            title.stringValue = "Сайт не ответил вовремя"
            message.stringValue =
                "Сайт или сеть могут работать медленно. Можно повторить загрузку, открыть "
                + "зеркало или главную, либо продолжить ожидание."
        case "error":
            title.stringValue = "Не удалось загрузить Anivox"
            message.stringValue =
                "При загрузке страницы произошла ошибка. Попробуйте ещё раз, откройте зеркало "
                + "или перейдите на главную."
        default:
            title.stringValue = "Загрузка Anivox…"
            message.stringValue = "Подключаемся к сайту. Это может занять немного времени."
        }
        detail.stringValue = state.detail ?? ""
        detail.isHidden = (state.detail ?? "").isEmpty
    }

    @objc private func keepWaiting() {
        guard case .success(let json) = Core.shared.call({ anivox_load_state($0, $1) }),
            let state = Core.decode(State.self, json)
        else { return }
        dismissed = state.generation
        render()
    }

    private static func label(
        _ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
        color: NSColor = NSColor(white: 0.95, alpha: 1)
    ) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.alignment = .center
        return label
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> NSButton {
        ClosureButton(title: title, action: action)
    }
}

/// An NSButton that runs a closure.
final class ClosureButton: NSButton {
    private var handler: (() -> Void)?

    convenience init(title: String, action: @escaping () -> Void) {
        self.init(title: title, target: nil, action: nil)
        handler = action
        target = self
        self.action = #selector(run)
        bezelStyle = .rounded
    }

    convenience init(symbol: String, tip: String, action: @escaping () -> Void) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage()
        self.init(image: image, target: nil, action: nil)
        handler = action
        target = self
        self.action = #selector(run)
        toolTip = tip
        bezelStyle = .texturedRounded
    }

    func setAction(_ action: @escaping () -> Void) {
        handler = action
    }

    @objc private func run() { handler?() }
}
