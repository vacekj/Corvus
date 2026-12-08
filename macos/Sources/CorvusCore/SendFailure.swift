import Foundation

/// Why a send failed, from the backend's error text: what the user is told, and whether Signal asks for a
/// captcha first (it answers sends with 428 "proof required" once it suspects spam, until one is solved).
public enum SendFailure {
    /// The challenge token of a "proof required" answer ("Proof of type [...] required using token T").
    public static func challengeToken(_ error: String) -> String? {
        guard let r = error.range(of: #"required using token ([A-Za-z0-9_\-:.=+/]+)"#, options: .regularExpression) else { return nil }
        let token = error[r].split(separator: " ").last.map(String.init) ?? ""
        return token.isEmpty ? nil : token
    }

    /// The error as the user reads it.
    public static func describe(_ error: String) -> String {
        let e = error.lowercased()
        if challengeToken(error) != nil || e.contains("proof required") {
            return "Signal wants you to solve a captcha before you can send again."
        }
        if e.contains("rate limit") {
            let wait = SignalRateLimit.retryAfter(error) ?? 3600
            let minutes = max(1, Int((wait / 60).rounded(.up)))
            return minutes >= 120
                ? "Signal is limiting messages from this account. Try again in \(minutes / 60) hours."
                : "Signal is limiting messages from this account. Try again in \(minutes) min."
        }
        if e.contains("untrusted identity") {
            return "Their safety number changed. Check it, then send again."
        }
        if e.contains("is not on signal") || e.contains("has no known account id") {
            return "Signal can't find an account for this number."
        }
        if e.contains("not found") || e.contains("unregistered") {
            return "This person is no longer on Signal."
        }
        if e.contains("websocket") || e.contains("timed out") || e.contains("reqwest") || e.contains("not connected")
            || e.contains("disconnected") || e.contains("i/o error") {
            return "No connection to Signal."
        }
        return error
    }
}
