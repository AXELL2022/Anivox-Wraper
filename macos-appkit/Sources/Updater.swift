import AppKit

/// In-app updates (logic in `anivox_core::updater`, port of GTK `updater.rs`).
///
/// The release notes are shown first. Right before downloading, the core checks `latest.json`
/// again and continues only with the reviewed release; the archive comes from this repository's
/// GitHub releases and is kept only when its minisign signature verifies against the release
/// key. The verified `Anivox.app` then replaces this one and the app restarts.
@MainActor
final class Updater: NSObject {
    private static weak var current: Updater?

    /// An update was found (the toolbar shows its button).
    var onAvailable: ((Bool) -> Void)?

    private weak var window: NSWindow?
    private var sheet: NSWindow?
    private let scroll = NSTextView.scrollableTextView()
    private var notes: NSTextView { scroll.documentView as! NSTextView }
    private let heading = NSTextField(labelWithString: "Обновление Anivox")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private var action: NSButton?
    private var cancel: NSButton?
    private var retry: NSButton?

    /// The `update` object the user reviewed, as JSON, and whether this build can install it.
    private var reviewed: String?
    private var installable = false
    private var releasePage = URL(string: "https://github.com/AXELL2022/Anivox-Wraper/releases/latest")!
    private var busy = false

    init(window: NSWindow) {
        self.window = window
        super.init()
        Self.current = self
    }

    /// Background check shortly after launch.
    func checkLater() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await self?.check(quiet: true)
        }
    }

    /// Menu item: check now and show the result.
    @objc func checkNow(_ sender: Any?) {
        present()
        Task { await check(quiet: false) }
    }

    @objc func present() {
        guard let window else { return }
        if sheet == nil { sheet = makeSheet() }
        guard let sheet, sheet.sheetParent == nil else { return }
        window.beginSheet(sheet)
    }

    private func check(quiet: Bool) async {
        guard !busy else { return }
        if !quiet { status.stringValue = "Проверка обновлений…" }
        let result = await Core.shared.background { Core.shared.call { anivox_update_check($0, $1) } }
        switch result {
        case .success(let json):
            guard let answer = Core.object(json) else { return }
            if let page = (answer["releasePage"] as? String).flatMap(URL.init(string:)) { releasePage = page }
            show(update: answer["update"] as? [String: Any], installable: answer["installable"] as? Bool ?? false)
            if !quiet {
                status.stringValue =
                    reviewed == nil ? "У вас последняя версия." : "Перед установкой ознакомьтесь с изменениями."
            }
        case .failure(let error):
            if quiet { NSLog("%@", error.message) } else { status.stringValue = error.message }
        }
    }

    private func show(update: [String: Any]?, installable: Bool) {
        if sheet == nil { sheet = makeSheet() }
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        guard let update, let data = try? JSONSerialization.data(withJSONObject: update) else {
            reviewed = nil
            heading.stringValue = "Обновление Anivox"
            notes.string = "Установлена версия v\(current). Новых версий нет."
            action?.isHidden = true
            onAvailable?(false)
            return
        }
        reviewed = String(data: data, encoding: .utf8)
        self.installable = installable
        let version = update["version"] as? String ?? ""
        heading.stringValue = "Доступна версия v\(version) (установлена v\(current))"
        notes.string = (update["notes"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Без описания."
        action?.isHidden = false
        action?.title = installable ? "Установить и перезапустить" : "Открыть страницу выпуска"
        onAvailable?(true)
    }

    private func act() {
        guard let reviewed else { return }
        guard installable else {
            NSWorkspace.shared.open(releasePage)
            return
        }
        busy = true
        setButtons(busy: true)
        progress.isHidden = false
        progress.doubleValue = 0
        status.stringValue = "Проверка выпуска и загрузка…"
        Task {
            let result = await Core.shared.background {
                Core.shared.call { handle, out in
                    anivox_update_download(
                        handle, reviewed,
                        { received, total, _ in
                            Task { @MainActor in Updater.current?.progressed(received, total) }
                        }, nil, out)
                }
            }
            await finishDownload(result)
        }
    }

    private func progressed(_ received: UInt64, _ total: UInt64) {
        let megabytes = String(format: "%.1f", Double(received) / 1_048_576)
        if total > 0 {
            progress.isIndeterminate = false
            progress.doubleValue = Double(received) / Double(total) * 100
            status.stringValue =
                "Загрузка: \(megabytes) из \(String(format: "%.1f", Double(total) / 1_048_576)) МБ"
        } else {
            status.stringValue = "Загрузка: \(megabytes) МБ"
        }
    }

    private func finishDownload(_ result: Result<String, CoreError>) async {
        switch result {
        case .failure(let error):
            done(error.message)
        case .success(let json):
            guard let answer = Core.object(json) else { return done("Неверный ответ ядра") }
            if let path = answer["path"] as? String {
                status.stringValue = "Подпись проверена. Установка…"
                progress.isIndeterminate = true
                progress.startAnimation(nil)
                switch await Self.install(archive: URL(fileURLWithPath: path)) {
                case .success(let bundle):
                    relaunch(bundle)
                case .failure(let error):
                    done(error.message + " Скачайте новую версию со страницы выпуска.")
                }
            } else {
                show(update: answer["changed"] as? [String: Any], installable: answer["installable"] as? Bool ?? false)
                done(
                    reviewed == nil
                        ? "Выпуск отозван: обновлений нет."
                        : "Выпуск изменился. Ознакомьтесь с новыми изменениями и повторите.")
            }
        }
    }

    private func done(_ text: String) {
        busy = false
        setButtons(busy: false)
        progress.stopAnimation(nil)
        progress.isHidden = true
        status.stringValue = text
    }

    private func setButtons(busy: Bool) {
        action?.isEnabled = !busy
        retry?.isEnabled = !busy
        cancel?.isHidden = !busy
        cancel?.isEnabled = busy
    }

    /// Extracts the verified archive next to this app, checks the bundle and swaps it in.
    nonisolated private static func install(archive: URL) async -> Result<URL, CoreError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result { try replaceBundle(with: archive) }.mapError {
                    CoreError(message: ($0 as? CoreError)?.message ?? $0.localizedDescription)
                })
            }
        }
    }

    nonisolated private static func replaceBundle(with archive: URL) throws -> URL {
        let files = FileManager.default
        let bundle = Bundle.main.bundleURL
        defer { try? files.removeItem(at: archive) }
        guard !bundle.path.contains("/AppTranslocation/"),
            files.isWritableFile(atPath: bundle.deletingLastPathComponent().path),
            files.isWritableFile(atPath: bundle.path)
        else {
            throw CoreError(message: "Нет прав на замену приложения: переместите Anivox в «Программы».")
        }
        let staging = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: bundle, create: true)
        defer { try? files.removeItem(at: staging) }
        try run("/usr/bin/tar", ["-xzf", archive.path, "-C", staging.path])
        let fresh = staging.appendingPathComponent("Anivox.app")
        guard let info = NSDictionary(contentsOf: fresh.appendingPathComponent("Contents/Info.plist")),
            info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier
        else { throw CoreError(message: "В архиве нет приложения Anivox.") }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", fresh.path])
        guard let installed = try files.replaceItemAt(bundle, withItemAt: fresh) else {
            throw CoreError(message: "Не удалось заменить приложение.")
        }
        return installed
    }

    nonisolated private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CoreError(message: "\(URL(fileURLWithPath: tool).lastPathComponent) завершился с ошибкой.")
        }
    }

    /// Starts the new bundle once this process has exited.
    private func relaunch(_ bundle: URL) {
        let script = "while kill -0 \"$0\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$1\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, String(ProcessInfo.processInfo.processIdentifier), bundle.path]
        do {
            try process.run()
        } catch {
            done("Обновление установлено. Перезапустите Anivox вручную.")
            return
        }
        NSApp.terminate(nil)
    }

    private func makeSheet() -> NSWindow {
        heading.font = .boldSystemFont(ofSize: 15)
        heading.lineBreakMode = .byTruncatingTail
        notes.isEditable = false
        notes.isRichText = false
        notes.font = .systemFont(ofSize: 12)
        notes.textContainerInset = NSSize(width: 6, height: 6)
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: 260).isActive = true
        progress.isHidden = true
        progress.minValue = 0
        progress.maxValue = 100
        progress.isIndeterminate = false

        let action = ClosureButton(title: "Установить и перезапустить") { [weak self] in self?.act() }
        action.keyEquivalent = "\r"
        action.isHidden = true
        let cancel = ClosureButton(title: "Отмена") { [weak self] in
            anivox_update_cancel(Core.shared.handle)
            self?.cancel?.isEnabled = false
            self?.status.stringValue = "Отмена…"
        }
        cancel.isHidden = true
        let retry = ClosureButton(title: "Проверить снова") { [weak self] in
            Task { await self?.check(quiet: false) }
        }
        let page = ClosureButton(title: "Страница выпуска") { [weak self] in
            if let page = self?.releasePage { NSWorkspace.shared.open(page) }
        }
        let later = ClosureButton(title: "Позже") { [weak self] in
            guard let self, !self.busy, let sheet = self.sheet else { return }
            sheet.sheetParent?.endSheet(sheet)
        }
        later.keyEquivalent = "\u{1b}"
        self.action = action
        self.cancel = cancel
        self.retry = retry
        let buttons = NSStackView(views: [action, cancel, retry, page, later])
        buttons.orientation = .horizontal

        let stack = NSStackView(views: [heading, scroll, status, progress, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        for view in [heading, scroll, status, progress] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36).isActive = true
        }
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled],
            backing: .buffered, defer: true)
        sheet.contentView = stack
        return sheet
    }
}
