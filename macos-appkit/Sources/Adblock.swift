import Foundation
import WebKit

/// Ad blocking in the site view through a WebKit content rule list.
///
/// The core loads the RU AdList + EasyList cache and refreshes it once a day; every list version
/// is converted into content blocker rules and compiled by WebKit once (the store keeps compiled
/// lists between launches). The converter excepts the site origins. Popups and the Shikimori
/// overlay have their own content controllers, so they are not filtered.
@MainActor
final class Adblock {
    private static let prefix = "anivox-adblock-"
    private static weak var current: Adblock?

    private let content: WKUserContentController
    private var enabled = false
    private var started = false
    /// Newest list version announced by the core; older compilations are dropped.
    private var latest: String?
    private var list: WKContentRuleList?
    private var installed: WKContentRuleList?

    init(content: WKUserContentController, enabled: Bool) {
        self.content = content
        Self.current = self
        setEnabled(enabled)
    }

    /// Applies to new page loads; reload the page to apply it fully.
    func setEnabled(_ on: Bool) {
        enabled = on
        apply()
        guard on, !started else { return }
        started = true
        anivox_adblock_start(
            Core.shared.handle,
            { key, _ in
                guard let key else { return }
                let text = String(cString: key)
                Task { @MainActor in await Adblock.current?.load(text) }
            }, nil)
    }

    private func apply() {
        let wanted = enabled ? list : nil
        if installed === wanted { return }
        if let installed { content.remove(installed) }
        if let wanted { content.add(wanted) }
        installed = wanted
    }

    private func load(_ key: String) async {
        latest = key
        let defaultStore: WKContentRuleListStore? = WKContentRuleListStore.default()
        guard let store = defaultStore else { return }
        var compiled: WKContentRuleList? = await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: key) { list, _ in
                continuation.resume(returning: list)
            }
        }
        if compiled == nil {
            compiled = await compile(key, store)
        }
        guard let compiled, latest == key else { return }
        list = compiled
        apply()
        removeStale(keeping: key, store)
    }

    private func compile(_ key: String, _ store: WKContentRuleListStore) async -> WKContentRuleList? {
        let rules = await Core.shared.background {
            Core.shared.call { anivox_adblock_rules($0, key, $1) }
        }
        let json: String
        switch rules {
        case .success(let value):
            guard let data = value.data(using: .utf8),
                let text = (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed))
                    as? String
            else { return nil }
            json = text
        case .failure(let error):
            NSLog("Ad filters: %@", error.message)
            return nil
        }
        return await withCheckedContinuation { continuation in
            store.compileContentRuleList(forIdentifier: key, encodedContentRuleList: json) {
                list, error in
                if let error { NSLog("Ad filters were not compiled: %@", error.localizedDescription) }
                continuation.resume(returning: list)
            }
        }
    }

    /// Compiled lists of older versions.
    private func removeStale(keeping key: String, _ store: WKContentRuleListStore) {
        let prefix = Self.prefix
        store.getAvailableContentRuleListIdentifiers { identifiers in
            for identifier in identifiers ?? [] where identifier.hasPrefix(prefix) && identifier != key {
                store.removeContentRuleList(forIdentifier: identifier) { _ in }
            }
        }
    }
}
