import Foundation
import WebKit

/// True for an https origin of the site itself (list in `anivox_core::site_hosts`).
func isSiteURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    return anivox_is_site_url(url.absoluteString)
}

/// The origin WebKit reports for a frame, as a URL string (port 0 is the scheme's default).
func originString(_ origin: WKSecurityOrigin) -> String {
    let port = origin.port == 0 ? "" : ":\(origin.port)"
    return "\(origin.`protocol`)://\(origin.host)\(port)"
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
/// Settings, history and the MPV path are not reachable from here.
@MainActor
final class SiteBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var webView: WKWebView?

    /// The shim, the playback guard of a restored page and the shared site scripts, assembled by
    /// the core; every part runs only in the top document of a site origin.
    static func userScript(startup: URL) -> WKUserScript {
        guard let source = Core.string(anivox_content_script(startup.absoluteString)) else {
            fatalError("The core returned no site script")
        }
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard let webView, message.webView === webView, message.frameInfo.isMainFrame,
            anivox_is_site_url(originString(message.frameInfo.securityOrigin)),
            let page = webView.url, isSiteURL(page)
        else { return (nil, "Команда доступна только сайту Anivox") }
        guard let body = message.body as? [String: Any], let command = body["cmd"] as? String,
            let args = body["args"] as? String
        else { return (nil, "Неверный запрос") }

        anivox_set_page(Core.shared.handle, page.absoluteString)
        let result = await Core.shared.background {
            Core.shared.call { anivox_invoke($0, command, args, $1) }
        }
        switch result {
        case .success(let json): return (json, nil)
        case .failure(let error): return (nil, error.message)
        }
    }
}
