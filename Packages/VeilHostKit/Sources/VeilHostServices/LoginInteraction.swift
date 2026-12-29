import Foundation
import VeilProtocol

/// Short-lived decoder for a single official login process. No PTY text, even
/// partial reads or terminal echo, belongs in setup output or the transcript.
struct LoginInteraction {
    private var buffer = Data()
    private(set) var challenge = VPLoginChallenge()
    private var submittedSecret = false
    private var methodMenu = SynchronizedLoginMenu()

    mutating func waitingForBrowser() {
        challenge = .with { $0.kind = .browser }
    }

    mutating func answered(_ data: Data) {
        buffer.removeAll()
        if data == Data("\u{1b}[A".utf8) || data == Data("\u{1b}[B".utf8) {
            methodMenu.moved()
            challenge.selection = ""
            return
        }
        methodMenu = SynchronizedLoginMenu()
        submittedSecret = data.count > 1 && challenge.kind != .confirm && challenge.selection != "domain"
        challenge = .with { $0.kind = .submitted }
    }

    mutating func feed(_ bytes: Data, driver: String, acceptsInput: Bool) {
        // The next chunk may contain both terminal echo and an application
        // redraw. Do not retain it or offer links from it after secret input.
        if submittedSecret { return }
        let interaction = LoginDestination.interaction(for: driver)
        let synchronizedMenu = interaction == .synchronizedMenu
        if synchronizedMenu, acceptsInput, methodMenu.feed(bytes, challenge: &challenge) {
            buffer.removeAll()
            return
        }
        buffer.append(bytes.suffix(16384))
        if buffer.count > 16384 { buffer.removeFirst(buffer.count - 16384) }
        let text = String(decoding: buffer, as: UTF8.self)
            .replacingOccurrences(of: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\|$)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\x1b\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let tail = lines.suffix(6).joined(separator: "\n").lowercased()
        let last = lines.last?.lowercased() ?? ""
        if let url = Self.authorizationURL(in: text, driver: driver) { challenge.authorizationURL = url }
        if let code = Self.deviceCode(in: text) { challenge.deviceCode = code }
        if acceptsInput {
            if interaction == .grokMenu, challenge.authorizationURL.isEmpty, challenge.deviceCode.isEmpty,
               let header = lines.lastIndex(where: { $0.hasSuffix("Choose a sign-in method") }) {
                challenge = Self.grokMenu(lines.suffix(from: header + 1))
                return
            }
            if synchronizedMenu, let field = SynchronizedLoginMenu.secretField(last) {
                challenge.kind = .secret
                challenge.selection = field
                return
            }
            if challenge.deviceCode.isEmpty, ["paste", "enter", "provide", "input"].contains(where: last.contains),
               ["code", "token", "callback", "redirect", "url", "key"].contains(where: last.contains),
               !last.contains("https://"), !last.contains("in your browser"), !last.contains("on the website"),
               !last.contains("device code"), !last.contains("enter the following") {
                challenge.kind = .secret
                return
            }
            if last.hasSuffix("[y/n]") || last.hasSuffix("(y/n)") {
                challenge.kind = .confirm
                return
            }
            let methodChoice = synchronizedMenu && SynchronizedLoginMenu.isMenu(tail)
            let menu = ["❯", "➜", "▶", "↑↓", "arrow keys", "select a", "choose a"].contains(where: tail.contains)
            if (methodChoice || menu) && challenge.authorizationURL.isEmpty && challenge.deviceCode.isEmpty {
                challenge.kind = .choice
                if interaction.requiresConfirmedChoice { challenge = .with { $0.kind = .choice }; return }
                let active = lines.last { line in ["❯", "➜", "▶", ">"].contains { line.hasPrefix($0) } }
                challenge.selection = Self.option(active?.lowercased() ?? "")
                return
            }
            if last.contains("press enter") || last.contains("press return") {
                challenge.kind = .enter
                return
            }
        }
        if !challenge.authorizationURL.isEmpty || !challenge.deviceCode.isEmpty ||
            last.contains("browser") || last.contains("waiting for authorization") {
            challenge.kind = .browser
            challenge.choices = []
            challenge.selection = ""
        }
    }

    // Grok repaints the whole menu. Status output can precede the header on
    // the same line or follow the footer. Only confirm two known rows and
    // one cursor, since the account names share a prefix.
    private static func grokMenu(_ rows: ArraySlice<String>) -> VPLoginChallenge {
        var result = VPLoginChallenge.with { $0.kind = .choice }
        let methods = LoginDestination.grokMethods
        let lines = rows.lazy.filter { !$0.isEmpty }.prefix(methods.count + 1).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        guard lines.count == methods.count + 1, lines.last == "Select ↑/↓ | Continue Enter | Cancel Esc" else { return result }
        var selected: String?
        for (row, method) in zip(lines.dropLast(), methods) {
            var label = row[...]
            if let marker = label.first, "▶❯➜".contains(marker), label.dropFirst().first == " " {
                guard selected == nil else { return result }
                selected = method
                label = label.dropFirst(2)
            }
            // The badge stays on the previously used account when the cursor moves.
            guard label == method || label == method + " last used" else { return result }
        }
        guard let selected else { return result }
        result.choices = methods
        result.selection = selected
        return result
    }

    // Fixed labels only. Never use a menu row as a channel for arbitrary output.
    private static func option(_ line: String) -> String {
        ["default browser", "browser", "api key", "device code", "aws builder id", "iam identity center",
         "google", "github", "cancel"].first(where: line.contains) ?? ""
    }

    private static func deviceCode(in text: String) -> String? {
        let pattern = #"(?i)(?:device code|user code|verification code|one.time code|enter (?:the )?(?:following )?code|^code|user_code=|userCode=)\s*[:：]?\s*([A-Z0-9]{4,6}-[A-Z0-9]{4,6}|[0-9]{6,10}|[A-Z0-9]{8})(?=\s|&|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let value = String(text[range])
        return value == value.uppercased() ? value : nil
    }

    private static func authorizationURL(in text: String, driver: String) -> String? {
        // A read may end mid-URL. Only publish a delimited HTTPS destination.
        let pattern = #"https://[^\s<>\x00-\x1f]+(?=\s)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let value = String(text[range])
            if LoginDestination.url(value, driver: driver) != nil { return value }
        }
        return nil
    }
}
