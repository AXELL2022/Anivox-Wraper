import AppKit

/// Connection check popover (port of GTK `connection.rs`): is it the user's internet or the
/// video server? `segment-monitor.js` passively reports how video segments download; the
/// popover compares that with a download from speed.cloudflare.com. The verdict comes from
/// `anivox_core::connection`; this panel only draws it.
@MainActor
final class ConnectionPanel: NSObject, NSPopoverDelegate {
    private struct Line: Decodable {
        let kind: String
        let text: String
    }

    private struct Verdict: Decodable {
        let kind: String
        let title: String
        let text: String
    }

    private struct View: Decodable {
        let internet: Line?
        let video: Line
        let detail: String?
        let verdict: Verdict
    }

    private let popover = NSPopover()
    private let internet = ConnectionPanel.value()
    private let video = ConnectionPanel.value()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let verdictTitle = NSTextField(wrappingLabelWithString: "")
    private let verdictText = NSTextField(wrappingLabelWithString: "")
    private var recheck: NSButton?
    /// Last internet measurement as the core's JSON (`{ok, mbps}`).
    private var net: String?
    private var measuring = false
    /// Bumped on every show and close, so a late measurement of a closed popover is dropped.
    private var epoch = 0
    private var refresh: Task<Void, Never>?

    override init() {
        super.init()
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSViewController()
        controller.view = makeContent()
        popover.contentViewController = controller
    }

    func show(relativeTo view: NSView) {
        if popover.isShown {
            popover.close()
        } else {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        }
    }

    func popoverWillShow(_ notification: Notification) {
        epoch += 1
        net = nil
        render()
        refresh?.cancel()
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.render()
            }
        }
        measure()
    }

    func popoverDidClose(_ notification: Notification) {
        epoch += 1
        refresh?.cancel()
        refresh = nil
    }

    private func measure() {
        guard !measuring else { return }
        measuring = true
        recheck?.isEnabled = false
        render()
        let started = epoch
        Task { [weak self] in
            let result = await Core.shared.background {
                Core.shared.call { anivox_measure_internet($0, $1) }
            }
            guard let self else { return }
            self.measuring = false
            self.recheck?.isEnabled = true
            if self.epoch == started {
                switch result {
                case .success(let json): self.net = json
                case .failure: self.net = #"{"ok":false,"mbps":0}"#
                }
            }
            self.render()
        }
    }

    private func render() {
        let measuring = measuring
        let result = Core.shared.call { handle, out in
            if let net = self.net { return anivox_connection_view(handle, net, measuring, out) }
            return anivox_connection_view(handle, nil, measuring, out)
        }
        guard case .success(let json) = result, let view = Core.decode(View.self, json) else { return }
        if let line = view.internet {
            internet.stringValue = line.text
            internet.textColor = Self.color(line.kind)
        }
        video.stringValue = view.video.text
        video.textColor = Self.color(view.video.kind)
        detail.stringValue = view.detail ?? ""
        detail.isHidden = view.detail == nil
        verdictTitle.stringValue = view.verdict.title
        verdictTitle.textColor = Self.color(view.verdict.kind)
        verdictText.stringValue = view.verdict.text
    }

    private func makeContent() -> NSView {
        let title = NSTextField(labelWithString: "Проверка соединения")
        title.font = .boldSystemFont(ofSize: 15)
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 11)
        verdictTitle.font = .boldSystemFont(ofSize: 13)
        let recheck = ClosureButton(title: "Проверить снова") { [weak self] in
            self?.net = nil
            self?.measure()
        }
        self.recheck = recheck
        let stack = NSStackView(views: [
            title, Self.row("Ваш интернет", internet), Self.row("Видео с сайта", video), detail,
            Self.separator(), verdictTitle, verdictText, recheck,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 380),
        ]
        for view in stack.arrangedSubviews where !(view is NSButton) {
            constraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28))
        }
        NSLayoutConstraint.activate(constraints)
        return container
    }

    private static func value() -> NSTextField {
        let label = NSTextField(labelWithString: "—")
        label.font = .boldSystemFont(ofSize: 13)
        label.alignment = .right
        return label
    }

    private static func row(_ title: String, _ value: NSTextField) -> NSStackView {
        let name = NSTextField(labelWithString: title)
        name.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [name, value])
        row.orientation = .horizontal
        row.distribution = .fill
        return row
    }

    private static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private static func color(_ kind: String) -> NSColor {
        switch kind {
        case "good": return .systemGreen
        case "bad": return .systemRed
        case "warn": return .systemOrange
        default: return .secondaryLabelColor
        }
    }
}
