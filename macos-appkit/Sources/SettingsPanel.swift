import AppKit

/// Settings popover (port of GTK `settings.rs`): ad blocking, the MPV path, playback on the
/// site while MPV plays, saved positions. Only this native panel changes them, never the site.
@MainActor
final class SettingsPanel: NSObject, NSPopoverDelegate {
    /// Ad blocking was switched; applies to new page loads.
    var onBlockAds: ((Bool) -> Void)?

    private let popover = NSPopover()
    private let blockAds = NSButton(checkboxWithTitle: "Блокировать рекламу", target: nil, action: nil)
    private let path = NSTextField()
    private let mirror = NSButton(
        checkboxWithTitle: "Продолжать воспроизведение на сайте при просмотре в MPV", target: nil,
        action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private var settings = PlayerSettings(mpvPath: nil, mirrorEmbedded: false, blockAds: true)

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
        status.stringValue = ""
        switch PlayerSettings.load() {
        case .success(let loaded):
            settings = loaded
            blockAds.state = loaded.blockAds ? .on : .off
            mirror.state = loaded.mirrorEmbedded ? .on : .off
            path.stringValue = loaded.mpvPath ?? ""
        case .failure(let error):
            status.stringValue = error.message
        }
    }

    private func makeContent() -> NSView {
        let title = NSTextField(labelWithString: "Настройки Anivox")
        title.font = .boldSystemFont(ofSize: 15)
        blockAds.target = self
        blockAds.action = #selector(toggleAds)
        let adsHint = Self.hint("Новые настройки рекламы действуют после обновления страницы (⌘R).")

        let pathTitle = NSTextField(labelWithString: "Путь к исполняемому файлу MPV")
        path.placeholderString = "mpv из Homebrew или PATH"
        path.lineBreakMode = .byTruncatingHead
        let browse = ClosureButton(title: "Обзор…") { [weak self] in self?.browse() }
        let pathRow = NSStackView(views: [path, browse])
        pathRow.orientation = .horizontal
        let pathHint = Self.hint(
            "Пусто — mpv из /opt/homebrew/bin, /usr/local/bin или mpv.app в «Программах».")

        let save = ClosureButton(title: "Сохранить") { [weak self] in self?.save() }
        save.keyEquivalent = "\r"
        let reset = ClosureButton(title: "Сбросить путь") { [weak self] in
            self?.path.stringValue = ""
            self?.status.stringValue = "Нажмите «Сохранить», чтобы искать mpv автоматически."
        }
        let buttons = NSStackView(views: [save, reset])
        buttons.orientation = .horizontal

        let clear = ClosureButton(title: "Очистить сохранённые позиции") { [weak self] in
            self?.clearHistory()
        }
        let logs = ClosureButton(title: "Открыть папку журналов MPV") {
            let folder = Core.dataDirectory.appendingPathComponent("logs")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }

        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)
        let stack = NSStackView(views: [
            title, blockAds, adsHint, Self.separator(), pathTitle, pathRow, pathHint, mirror, buttons,
            Self.separator(), clear, logs, status,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 420),
            pathRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28),
        ])
        return container
    }

    @objc private func toggleAds() {
        let enabled = blockAds.state == .on
        var updated = settings
        updated.blockAds = enabled
        switch updated.save() {
        case .success:
            settings = updated
            onBlockAds?(enabled)
            status.stringValue =
                enabled
                ? "Блокировка рекламы включена. Обновите страницу, чтобы применить."
                : "Блокировка рекламы выключена. Обновите страницу, чтобы применить."
        case .failure(let error):
            blockAds.state = settings.blockAds ? .on : .off
            status.stringValue = error.message
        }
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.message = "Выберите исполняемый файл mpv (в mpv.app: Contents/MacOS/mpv)"
        // The popover closes when the panel takes the focus: the chosen path is saved at once.
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.path.stringValue = url.path
            self.save()
        }
    }

    private func save() {
        var updated = settings
        let value = path.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.mpvPath = value.isEmpty ? nil : value
        updated.mirrorEmbedded = mirror.state == .on
        switch updated.save() {
        case .success:
            settings = updated
            status.stringValue = "Настройки сохранены."
        case .failure(let error):
            status.stringValue = error.message
        }
    }

    private func clearHistory() {
        status.stringValue = "Очистка…"
        Task { [weak self] in
            let result = await Core.shared.background {
                Core.shared.call { anivox_clear_history($0, $1) }
            }
            switch result {
            case .success: self?.status.stringValue = "Сохранённые позиции удалены."
            case .failure(let error): self?.status.stringValue = error.message
            }
        }
    }

    private static func hint(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 11)
        label.preferredMaxLayoutWidth = 392
        return label
    }

    private static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }
}
