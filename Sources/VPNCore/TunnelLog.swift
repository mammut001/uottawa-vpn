import Foundation

/// Facts extracted from the root supervisor's log (openconnect output + `__UOVPN_*__` markers).
public struct TunnelLogStatus: Equatable, Sendable {
    public var pid: Int32?
    public var address: String?
    public var expiry: Date?
    /// Set once the supervisor has seen openconnect exit. Not necessarily numeric.
    public var exitStatus: String?
    public var error: String?

    public var isConfigured: Bool { address != nil }
}

public enum TunnelLogParser {
    public static func parse(_ text: String) -> TunnelLogStatus {
        var status = TunnelLogStatus()
        // Only complete lines: the file is read while it is being written.
        guard let lastNewline = text.lastIndex(of: "\n") else { return status }
        for line in text[..<lastNewline].split(separator: "\n") {
            if let rest = value(of: line, after: "__UOVPN_PID__ ") {
                status.pid = Int32(rest)
            } else if let rest = value(of: line, after: "__UOVPN_EXIT__ ") {
                status.exitStatus = String(rest)
            } else if let rest = value(of: line, after: "__UOVPN_ERROR__ ") {
                status.error = String(rest)
            } else if let rest = value(of: line, after: "Configured as ") ?? value(of: line, after: "Connected as ") {
                let address = rest.prefix { $0.isHexDigit || $0 == "." || $0 == ":" }
                if !address.isEmpty { status.address = String(address) }
            } else if let rest = value(of: line, after: "Session authentication will expire at ") {
                status.expiry = parseExpiry(String(rest)) ?? status.expiry
            }
        }
        return status
    }

    private static func value(of line: Substring, after prefix: String) -> Substring? {
        line.hasPrefix(prefix) ? line.dropFirst(prefix.count) : nil
    }

    /// Parses openconnect's `Wed, 16 Dec 2026 10:40:11 EST`.
    ///
    /// The supervisor runs openconnect with `TZ=UTC`, so the zone is normally UTC. Other
    /// North American abbreviations are mapped explicitly; an unknown one falls back to `fallback`.
    public static func parseExpiry(_ text: String, fallback: TimeZone = .current) -> Date? {
        var parts = text.split(separator: " ").map(String.init)
        guard parts.count == 5 || parts.count == 6 else { return nil }
        var zone = fallback
        if parts.count == 6 {
            let abbreviation = parts.removeLast()
            let offsets = [
                "UTC": 0, "GMT": 0, "EST": -5, "EDT": -4, "CST": -6, "CDT": -5,
                "MST": -7, "MDT": -6, "PST": -8, "PDT": -7, "AST": -4, "ADT": -3,
            ]
            if let hours = offsets[abbreviation], let tz = TimeZone(secondsFromGMT: hours * 3600) {
                zone = tz
            }
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss"
        return formatter.date(from: parts.joined(separator: " "))
    }
}
