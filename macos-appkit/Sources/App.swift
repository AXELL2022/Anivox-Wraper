import AppKit
import WebKit

@main
enum Main {
    // NSApplication keeps its delegate weakly.
    @MainActor private static let delegate = AppDelegate()

    @MainActor static func main() {
        // The core first: it extends PATH for mpv before other threads start.
        _ = Core.shared
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var browser: BrowserWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let browser = BrowserWindow()
        self.browser = browser
        NSApp.mainMenu = makeMenu(browser)
        browser.show()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    private func makeMenu(_ browser: BrowserWindow) -> NSMenu {
        let hideOthers = item("Скрыть остальные", #selector(NSApplication.hideOtherApplications(_:)), "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        let fullScreen = item("Полный экран", #selector(NSWindow.toggleFullScreen(_:)), "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        let window = submenu("Окно", [
            item("Свернуть", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Изменить масштаб", #selector(NSWindow.performZoom(_:))),
            fullScreen,
            .separator(),
            item("Закрыть", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.windowsMenu = window.submenu

        let menu = NSMenu()
        menu.items = [
            submenu("Anivox", [
                item("Об Anivox", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
                item("Проверить обновления…", #selector(Updater.checkNow(_:)), target: browser.updater),
                .separator(),
                item("Настройки…", #selector(BrowserWindow.showSettings(_:)), ",", target: browser),
                .separator(),
                item("Скрыть Anivox", #selector(NSApplication.hide(_:)), "h"),
                hideOthers,
                item("Показать все", #selector(NSApplication.unhideAllApplications(_:))),
                .separator(),
                item("Завершить Anivox", #selector(NSApplication.terminate(_:)), "q"),
            ]),
            submenu("Правка", [
                item("Отменить", Selector(("undo:")), "z"),
                item("Повторить", Selector(("redo:")), "Z"),
                .separator(),
                item("Вырезать", #selector(NSText.cut(_:)), "x"),
                item("Скопировать", #selector(NSText.copy(_:)), "c"),
                item("Вставить", #selector(NSText.paste(_:)), "v"),
                item("Выбрать все", #selector(NSText.selectAll(_:)), "a"),
            ]),
            // WKWebView implements these actions and enables or disables the items itself.
            submenu("Навигация", [
                item("Назад", #selector(WKWebView.goBack(_:)), "[", target: browser.webView),
                item("Вперёд", #selector(WKWebView.goForward(_:)), "]", target: browser.webView),
                item("Обновить", #selector(WKWebView.reload(_:)), "r", target: browser.webView),
                item("Домой", #selector(BrowserWindow.goHome(_:)), "H", target: browser),
                .separator(),
                item("Открыть в MPV", #selector(BrowserWindow.launchMpv(_:)), "M", target: browser),
                item("Shikimori", #selector(BrowserWindow.toggleShikimori(_:)), "K", target: browser),
            ]),
            window,
        ]
        return menu
    }

    private func item(
        _ title: String, _ action: Selector, _ key: String = "", target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = target
        return item
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        menu.items = items
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}
