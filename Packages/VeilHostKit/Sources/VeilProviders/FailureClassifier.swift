import Foundation
import VeilEngine
import VeilProtocol

extension ProviderFailure {
    /// Match a refusal for this exact native session. A generic "busy", a
    /// database lock or a failed transport says nothing about writer ownership.
    package func isWriterConflict(for id: String) -> Bool {
        guard !id.isEmpty, error.code == VPErrorCode.providerProtocolError || error.code == VPErrorCode.providerTurnFailed else {
            return false
        }
        return [error.args["message"], error.args["detail"]].compactMap { $0 }.contains { text in
            ["thread", "session", "conversation"].contains { kind in
                text.localizedCaseInsensitiveContains("\(kind) \(id) already has an active writer")
            }
        }
    }
}

/// One vocabulary for provider failures that arrive as free text. Adapters with
/// a structured signal (an HTTP status, a typed error name) use that first and
/// fall back to this for the message.
enum ProviderFailureKind: Sendable, Equatable {
    /// A resume named a native session the agent no longer has.
    case sessionNotFound
    case contextOverflow
    case rateLimited
    case authentication
    case modelUnavailable
    case unknown
}

enum ProviderFailureClassifier {
    /// Order matters. A missing session is reported with words that also occur
    /// in authentication errors ("invalid session"), and quota errors often
    /// mention credentials ("check your plan and API key"), so each earlier
    /// kind wins over the later ones.
    static func classify(_ text: String, attemptedResume: Bool = false) -> ProviderFailureKind {
        let lower = text.lowercased()
        if attemptedResume, matches(lower, sessionNotFound) { return .sessionNotFound }
        if matches(lower, modelUnavailable) { return .modelUnavailable }
        if matches(lower, contextOverflow) { return .contextOverflow }
        if isRateLimit(lower) { return .rateLimited }
        if isAuthentication(lower) { return .authentication }
        return .unknown
    }

    /// A JSON-RPC error: the kind the agent declares in `error.data` wins over
    /// the wording of its message.
    static func classify(message: String, data: JSONValue?, attemptedResume: Bool = false) -> ProviderFailureKind {
        if let declared = declaredKind(data) { return declared }
        return classify(text(message: message, data: data), attemptedResume: attemptedResume)
    }

    /// Read from the binaries: kimi 2.9.1 answers a failed prompt with
    /// `data.code` ("provider.rate_limit", "provider.overloaded",
    /// "context.overflow"); devin 3000.17 with `data["cognition.ai/errorKind"]`
    /// ("resource_exhausted", "unauthenticated").
    static func declaredKind(_ data: JSONValue?) -> ProviderFailureKind? {
        guard let data, !data.isNull else { return nil }
        let declared = [data["code"]?.string, data["cognition.ai/errorKind"]?.string, data["kind"]?.string, data["errorKind"]?.string]
            .compactMap { $0?.lowercased() }
        for value in declared {
            switch value {
            case "provider.rate_limit", "provider.overloaded", "rate_limit", "rate_limited", "overloaded", "resource_exhausted", "quota_exhausted":
                return .rateLimited
            case "context.overflow", "context_overflow", "context_window_exceeded":
                return .contextOverflow
            case "provider.auth_error", "auth", "unauthenticated":
                return .authentication
            case "session_not_found":
                return .sessionNotFound
            default:
                continue
            }
        }
        return nil
    }

    // A generic 429, overload or short request throttle is not a depleted allowance.
    static func limitOutcome(_ message: String?, resetAt: Date?, confirmed: Bool = false) -> TurnOutcome {
        let lower = message?.lowercased() ?? ""
        if confirmed || (matches(lower, quota) && !matches(lower, throttle)) {
            return .quotaExhausted(resetAt: resetAt)
        }
        return .limited(resetAt: resetAt)
    }

    private static let throttle = regex([
        #"per[ _-](?:second|minute)"#, #"\b(?:rpm|tpm|qps)\b"#, #"每(?:秒|分钟|分鐘)"#,
    ])

    private static let quota = regex([
        #"(?:额度|額度|配额|配額)(?:已|已经|已經)?(?:耗尽|耗盡|用尽|用盡|用完|不足)"#,
        #"余额不足|餘額不足|insufficient balance"#,
        #"quota[ _-](?:exceeded|exhausted|reached)"#, #"(?:exceeded|exhausted|out of|insufficient|reached)[^\n]{0,30}\bquota\b"#,
        #"insufficient_quota"#, #"credit balance is too low"#, #"(?:out of|insufficient|no remaining) credits?\b"#,
        #"(?:usage|daily|weekly|monthly|plan|subscription|spend(?:ing)?|billing) limit (?:reached|exceeded|exhausted)"#,
        #"(?:hit|reached|exceeded) (?:your |the )?(?:usage|weekly|monthly|plan|subscription|session|5.hour) limit"#,
    ])

    static func isRateLimit(_ lower: String) -> Bool {
        matches(lower, rateLimit) || matches(lower, quota)
    }

    static func isAuthentication(_ lower: String) -> Bool {
        if authPhrases.contains(where: { lower.contains($0) }) { return true }
        return lower.range(of: #"\bauth\b"#, options: .regularExpression) != nil
    }

    /// The agent's own message plus the cause some agents put in `error.data`
    /// (a string, or an object with `details` / `message` / `error`).
    static func text(message: String, data: JSONValue?) -> String {
        guard let detail = detail(data), !message.contains(detail) else { return message }
        return message.isEmpty ? detail : message + " — " + detail
    }

    static func detail(_ data: JSONValue?) -> String? {
        guard let data, !data.isNull else { return nil }
        let candidates: [String?] = [
            data.string, data["details"]?.string, data["detail"]?.string, data["message"]?.string,
            data["error"]?.string, data["error"]?["message"]?.string,
        ]
        let found = candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return found.map { String($0.prefix(600)) }
    }

    private static func matches(_ lower: String, _ pattern: NSRegularExpression?) -> Bool {
        guard let pattern else { return false }
        return pattern.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil
    }

    private static func regex(_ parts: [String]) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: parts.joined(separator: "|"))
    }

    private static let sessionNotFound = regex([
        #"\bno (?:such )?(?:\w+ )?(?:conversation|session|thread|rollout)s?\b"#,
        #"\b(?:conversation|session|thread|rollout)s?(?: id)?\b[^\n]{0,40}?\b(?:not found|no longer exists?|do(?:es)? not exist|doesn't exist|has expired|is expired|is invalid|is unknown)\b"#,
        #"\b(?:invalid|unknown|expired|stale|malformed) (?:\w+ )?(?:conversation|session|thread)s?\b"#,
    ])

    private static let modelUnavailable = regex([
        #"\bthe model '[^'\n]{1,128}' is not available\b"#,
        #"invalidmodelerror"#, #"model[ _]not[ _]found"#, #"\bunknown model\b"#, #"\bmodel unavailable\b"#,
    ])

    private static let contextOverflow = regex([
        #"context window"#, #"context length"#, #"context_length_exceeded"#, #"maximum context"#,
        #"prompt is too long"#, #"input is too long"#, #"too many tokens"#,
    ])

    /// "quota" alone is too loose: executable paths and tool output contain it.
    /// So is "limit reached": step, output-token and recursion limits say that
    /// too, and none of them is the account's allowance.
    private static let rateLimit = regex([
        #"rate[ _-]?limit"#, #"\busage limit"#, #"too many requests"#, #"\b429\b"#,
        #"quota limit"#, #"resource_exhausted"#, #"\boverloaded\b"#, #"over capacity"#,
        #"\b(?:request|daily|weekly|monthly|hourly|plan|subscription|spend(?:ing)?|billing) limit\b"#,
    ])

    private static let authPhrases = [
        "not authenticated", "unauthenticated", "authentication required",
        "authentication failed", "unauthorized", "login required",
        "sign in", "please log in", "invalid api key", "api key",
        "expired token", "credentials",
    ]
}
