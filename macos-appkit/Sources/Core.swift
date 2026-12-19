import Foundation

struct CoreError: Error {
    let message: String
}

/// The Rust core (`native/`, C ABI in `anivox.h`). Its functions are thread-safe; blocking ones
/// (MPV, Discord, network) run on `work`, several at a time, never on the main thread.
final class Core {
    static let shared = Core()

    let handle: OpaquePointer?
    /// UI events of the core (`status`, `fullscreen`, `siteReady`) as JSON objects.
    @MainActor var onEvent: (([String: Any]) -> Void)?
    private let work = DispatchQueue(
        label: "com.yasin.anivox.core", qos: .userInitiated, attributes: .concurrent)

    /// The folders of the other builds on macOS (Tauri identifier `com.yasin.anivox`).
    static let dataDirectory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.yasin.anivox")
    static let cacheDirectory = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.yasin.anivox")

    private init() {
        handle = anivox_create(
            Self.dataDirectory.path, Self.cacheDirectory.path,
            { json, _ in
                guard let json else { return }
                let text = String(cString: json)
                Task { @MainActor in Core.shared.deliver(text) }
            }, nil)
        if handle == nil {
            NSLog("Anivox core was not created: site commands are unavailable")
        }
    }

    @MainActor private func deliver(_ text: String) {
        guard let event = Self.object(text) else { return }
        onEvent?(event)
    }

    /// Takes ownership of a string returned by the core.
    static func string(_ raw: UnsafeMutablePointer<CChar>?) -> String? {
        guard let raw else { return nil }
        defer { anivox_free(raw) }
        return String(cString: raw)
    }

    static func object(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func decode<T: Decodable>(_ type: T.Type, _ json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Calls a core function of the `int32_t f(..., char **out)` kind: JSON on success.
    func call(
        _ body: (OpaquePointer?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    ) -> Result<String, CoreError> {
        var out: UnsafeMutablePointer<CChar>?
        let code = withUnsafeMutablePointer(to: &out) { body(handle, $0) }
        let text = Self.string(out) ?? ""
        return code == 0 ? .success(text) : .failure(CoreError(message: text))
    }

    /// Runs a blocking call off the main thread.
    func background<T>(_ job: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            work.async { continuation.resume(returning: job()) }
        }
    }
}

/// `settings.json`, shared with the other builds. Only the native settings change it.
struct PlayerSettings: Codable {
    var mpvPath: String?
    var mirrorEmbedded: Bool
    var blockAds: Bool

    static func load() -> Result<PlayerSettings, CoreError> {
        Core.shared.call { anivox_settings_load($0, $1) }.flatMap { json in
            guard let settings = Core.decode(PlayerSettings.self, json) else {
                return .failure(CoreError(message: "Не удалось прочитать настройки"))
            }
            return .success(settings)
        }
    }

    func save() -> Result<Void, CoreError> {
        guard let data = try? JSONEncoder().encode(self), let json = String(data: data, encoding: .utf8)
        else { return .failure(CoreError(message: "Не удалось записать настройки")) }
        return Core.shared.call { anivox_settings_save($0, json, $1) }.map { _ in () }
    }
}
