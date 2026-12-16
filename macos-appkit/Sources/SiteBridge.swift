import Foundation
import WebKit

/// True for an https origin of the site itself (list in `anivox_core::site_hosts`).
func isSiteURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    return anivox_is_site_url(url.absoluteString)
}

/// The page open at the last exit. The core decides which pages may be remembered.
enum LastPage {
    private static let key = "lastPage"

    static var url: URL? {
        guard let saved = UserDefaults.standard.string(forKey: key), anivox_is_restorable_page(saved)
        else { return nil }
        return URL(string: saved)
    }

    /// An address that may not be remembered leaves the previous page in place.
    static func remember(_ url: URL) {
        guard anivox_is_restorable_page(url.absoluteString) else { return }
        UserDefaults.standard.set(url.absoluteString, forKey: key)
    }
}

/// Native side of `scripts/ipc-shim.js`: answers the top document of the site, nobody else.
@MainActor
final class SiteBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var webView: WKWebView?
    /// Commands block (Discord socket, Shikimori request), so they run one by one off the main thread.
    private let queue = DispatchQueue(label: "com.yasin.anivox.core", qos: .utility)

    override init() {
        super.init()
        // The folder the other builds use on macOS (Tauri identifier).
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if !anivox_init(support.appendingPathComponent("com.yasin.anivox").path) {
            NSLog("Anivox core was not created; Discord status is unavailable")
        }
    }

    /// Site scripts in injection order: the shim, the playback guard of a restored page, the site UI.
    static func userScripts(startup: URL) -> [WKUserScript] {
        var sources = [bundled("ipc-shim")]
        if let guardScript = anivox_restore_guard(startup.absoluteString) {
            sources.append(String(cString: guardScript))
            anivox_free(guardScript)
        }
        sources.append(bundled("inject-macos"))
        return sources.map {
            WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        }
    }

    private static func bundled(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
            let source = try? String(contentsOf: url, encoding: .utf8)
        else { fatalError("\(name).js is missing from the app bundle") }
        return source
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard let webView, message.webView === webView, message.frameInfo.isMainFrame,
            isTrusted(message.frameInfo.securityOrigin)
        else { return (nil, "Команда доступна только сайту Anivox") }
        guard let body = message.body as? [String: Any], let command = body["cmd"] as? String,
            let args = body["args"] as? String
        else { return (nil, "Неверный запрос") }

        let error: String? = await withCheckedContinuation { continuation in
            queue.async {
                guard let text = anivox_invoke(command, args) else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { anivox_free(text) }
                continuation.resume(returning: String(cString: text))
            }
        }
        return (nil, error)
    }

    private func isTrusted(_ origin: WKSecurityOrigin) -> Bool {
        // WebKit reports port 0 for the scheme's default port.
        let port = origin.port == 0 ? "" : ":\(origin.port)"
        return anivox_is_site_url("\(origin.`protocol`)://\(origin.host)\(port)")
    }
}
