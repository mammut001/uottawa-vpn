import Foundation

public enum LogSanitizer {
    public static func sanitize(_ text: String, secrets: [String] = []) -> String {
        var out = text
        for secret in secrets.sorted(by: { $0.count > $1.count }) where secret.count >= 3 {
            out = out.replacingOccurrences(of: secret, with: "<redacted>")
        }
        let patterns = [
            #"(?m)^COOKIE=.*$"#,
            #"(?i)(webvpn[a-z_]*|openconnect_strapkey|session-token|set-cookie)\s*[=:>]\s*[^;\s<]+"#,
        ]
        for pattern in patterns {
            out = out.replacingOccurrences(of: pattern, with: "<redacted>", options: .regularExpression)
        }
        return out
    }
}
