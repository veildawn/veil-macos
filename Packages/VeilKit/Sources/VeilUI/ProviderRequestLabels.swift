import Foundation

extension VeilLabels {
    static func retryDetail(_ raw: String) -> String {
        let detail = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return requestFailureLabel(detail, retrying: true) ?? detail
    }

    /// Agents send the same failures as retry details, messages or stop reasons.
    /// Match known request formats only, leaving unrelated diagnostics intact.
    static func requestFailureLabel(_ raw: String, retrying: Bool = false) -> String? {
        guard !raw.isEmpty else { return nil }
        let text = raw.lowercased()
            .replacing(/^(?:internal error — |the turn failed\.? — )/, with: "")
            .replacing(/^(?:api error|error|typeerror|apiconnectionerror|apitimeouterror): */, with: "")
            .replacing(/\.$/, with: "")

        func connection() -> String {
            retrying ? string("retry.connection_failed") : string("error.provider.turn_failed.connection_failed")
        }
        func timeout() -> String {
            retrying ? string("retry.timeout") : string("error.provider.turn_failed.timeout")
        }

        // Rust clients may wrap the cause with the full request URL.
        let cause = text.replacing(
            /^(?:request error: |stream disconnected before completion: )?error sending request for url \(https?:\/\/\S+\)(?:: (?:client error \(connect\): )?)?/,
            with: ""
        )
        if cause.isEmpty, !text.isEmpty { return connection() }

        // Keep socket and HTTP codes useful for troubleshooting.
        let socketError = cause.replacing(/^(?:cannot connect to api: |unable to connect to api: |connect |read |write |getaddrinfo )/, with: "")
        if let match = socketError.wholeMatch(of: /(\w+)(?:: the socket connection was closed unexpectedly| [\w.:\[\]-]+)?/) {
            let label: String?
            switch match.1 {
            case "etimedout": label = timeout()
            case "enotfound", "eai_again": label = string("error.provider.turn_failed.dns_failed")
            case "econnreset", "epipe": label = string("error.provider.turn_failed.disconnected")
            case "econnrefused", "enetunreach", "ehostunreach": label = connection()
            default: label = nil
            }
            if let label { return "\(label) (\(match.1.uppercased()))" }
        }

        let status = cause.wholeMatch(of: /(?:http )?(\d{3})(?: (?:unauthorized|forbidden|request timeout|too many requests|internal server error|bad gateway|service unavailable|gateway timeout|overloaded))?/)
            ?? cause.wholeMatch(of: /(?:the model provider failed the request|internal server error|bad gateway|service unavailable|gateway timeout) \((?:http )?(\d{3})\)/)
        if let status {
            let label: String
            switch status.1 {
            case "401": label = string("error.provider.turn_failed.authentication")
            case "403": label = string("error.provider.turn_failed.forbidden")
            case "408", "504": label = timeout()
            case "429": label = string("error.provider.turn_failed.throttled")
            case "500", "502", "503", "529": label = string("error.provider.turn_failed.unavailable")
            default: return nil
            }
            return "\(label) (HTTP \(status.1))"
        }

        switch cause {
        case "workspace routing discovery failed", "httpconnectionfailed", "connection error", "connection failed",
             "network error", "network_error", "network is unreachable", "network request failed", "network unreachable",
             "failed to fetch", "fetch failed", "cannot connect to api", "unable to connect to api", "connection refused",
             "all connection attempts failed", "api_connection_error", "apiconnectionerror", "responsestreamconnectionfailed",
             "unable to connect. is the computer able to access the url?":
            return connection()
        case "timeout", "timed out", "request timed out", "request timeout", "request_timeout", "connection timed out",
             "connection timeout", "connect timeout", "operation timed out", "apitimeouterror", "api_timeout_error":
            return timeout()
        case "broken pipe", "broken pipe (os error 32)", "connection reset by peer", "socket hang up",
             "the socket connection was closed unexpectedly", "stream disconnected before completion",
             "responsestreamdisconnected", "streamdisconnected":
            return string("error.provider.turn_failed.disconnected")
        case "dns lookup failed", "dns error", "name or service not known", "temporary failure in name resolution":
            return string("error.provider.turn_failed.dns_failed")
        case "tls handshake failed", "ssl handshake failed", "certificate verify failed", "self-signed certificate":
            return string("error.provider.turn_failed.tls_failed")
        case "overloaded", "overloaded_error", "the model is overloaded", "service unavailable",
             "internal server error", "bad gateway", "server_error", "internalservererror":
            return string("error.provider.turn_failed.unavailable")
        case "too many requests", "rate limit exceeded", "rate_limit_error", "rate_limit", "ratelimitexceeded":
            return string("error.provider.turn_failed.throttled")
        case "unauthorized", "authentication failed", "authentication_error", "invalid api key", "invalid_api_key":
            return string("error.provider.turn_failed.authentication")
        case "forbidden":
            return string("error.provider.turn_failed.forbidden")
        default:
            return nil
        }
    }
}
