import Foundation
import WebKit

/// True for an https origin of the site itself (list in `anivox_core::site_hosts`).
func isSiteURL(_ url: URL?) -> Bool {
    guard let url else { return false }
    return anivox_is_site_url(url.absoluteString)
}

/// Native side of `scripts/ipc-shim.js`: answers the top document of the site, nobody else.
@MainActor
final class SiteBridge: NSObject, WKScriptMessageHandlerWithReply {
    weak var webView: WKWebView?
    /// Discord IPC blocks on a local socket, so sends run one by one off the main thread.
    private let discordQueue = DispatchQueue(label: "com.yasin.anivox.discord", qos: .utility)

    /// Site scripts in injection order; the shim must come first.
    static func userScripts() -> [WKUserScript] {
        ["ipc-shim", "inject-macos"].map { name in
            guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
                let source = try? String(contentsOf: url, encoding: .utf8)
            else { fatalError("\(name).js is missing from the app bundle") }
            return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        }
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
        guard command == "set_discord_rpc" else { return (nil, "Неизвестная команда: \(command)") }

        let error: String? = await withCheckedContinuation { continuation in
            discordQueue.async {
                guard let text = anivox_set_discord_rpc(args) else {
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
