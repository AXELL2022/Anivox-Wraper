import AppKit
import WebKit

/// "MPV" toolbar button (port of GTK `player_button.rs`): hands the current episode to MPV and
/// shows the player status the site script reports (`report_player_status`). Longer
/// explanations go to a message next to it.
@MainActor
final class PlayerButton: NSObject {
    private static let label = "MPV"
    private static let fallback: UInt64 = 10_000_000_000
    private static let messageTime: UInt64 = 5_000_000_000

    let view: NSStackView
    private let button: NSButton
    private let message = NSTextField(labelWithString: "")
    private weak var site: WKWebView?
    private var buttonGeneration = 0
    private var messageGeneration = 0

    init(site: WKWebView) {
        self.site = site
        button = NSButton(title: PlayerButton.label, target: nil, action: nil)
        view = NSStackView()
        super.init()
        button.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "MPV")
        button.imagePosition = .imageLeading
        button.bezelStyle = .texturedRounded
        button.toolTip = "Открыть текущее видео в MPV (M / Ь)"
        button.target = self
        button.action = #selector(launch)
        message.textColor = .systemRed
        message.lineBreakMode = .byTruncatingTail
        message.isHidden = true
        message.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        view.setViews([button, message], in: .leading)
        view.orientation = .horizontal
        view.spacing = 8
    }

    @objc func launch() {
        button.isEnabled = false
        button.title = "MPV · …"
        let mine = bump()
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.fallback)
            guard let self, self.buttonGeneration == mine else { return }
            self.reset()
            self.show(message: "MPV: сначала загрузите сайт и включите серию.")
        }
        site?.evaluateJavaScript("window.__anivoxLaunchMpv?.()", completionHandler: nil)
    }

    /// A `status` event: `resetAfterMs == 0` keeps the button busy until the next status.
    func show(status event: [String: Any]) {
        let text = event["text"] as? String ?? Self.label
        let color = Self.color(event["color"] as? String ?? "")
        let resetAfter = (event["resetAfterMs"] as? NSNumber)?.uint64Value ?? 0
        if let detail = event["detail"] as? String, !detail.isEmpty { show(message: detail) }
        button.attributedTitle = NSAttributedString(
            string: Self.buttonText(text), attributes: [.foregroundColor: color])
        button.isEnabled = resetAfter > 0
        let mine = bump()
        let delay = resetAfter > 0 ? resetAfter * 1_000_000 : Self.fallback
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, self.buttonGeneration == mine else { return }
            self.reset()
        }
    }

    func show(message text: String) {
        message.stringValue = text
        message.toolTip = text
        message.isHidden = false
        messageGeneration += 1
        let mine = messageGeneration
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.messageTime)
            guard let self, self.messageGeneration == mine else { return }
            self.message.isHidden = true
        }
    }

    private func bump() -> Int {
        buttonGeneration += 1
        return buttonGeneration
    }

    private func reset() {
        button.title = Self.label
        button.isEnabled = true
    }

    /// Page-provided colors: only `#rgb`, `#rrggbb` and `#rrggbbaa`.
    static func color(_ value: String) -> NSColor {
        let hex = value.hasPrefix("#") ? String(value.dropFirst()) : ""
        guard [3, 6, 8].contains(hex.count), hex.allSatisfy(\.isHexDigit),
            var number = UInt64(hex, radix: 16)
        else { return .labelColor }
        var alpha: CGFloat = 1
        if hex.count == 8 {
            alpha = CGFloat(number & 0xff) / 255
            number >>= 8
        }
        let short = hex.count == 3
        let red = short ? (number >> 8 & 0xf) * 17 : number >> 16 & 0xff
        let green = short ? (number >> 4 & 0xf) * 17 : number >> 8 & 0xff
        let blue = short ? (number & 0xf) * 17 : number & 0xff
        return NSColor(
            srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255,
            alpha: alpha)
    }

    /// The button has its own icon: drop the status symbol the site puts first.
    static func buttonText(_ text: String) -> String {
        let trimmed = text.drop { "▶✔⚠✨".contains($0) }
        return trimmed.count == text.count ? text : trimmed.trimmingCharacters(in: .whitespaces)
    }
}
