import Foundation

/// What `openconnect --authenticate` prints on stdout after a successful login.
public struct AuthResult: Equatable, Sendable {
    public var cookie: String
    public var connectURL: String
    public var fingerprint: String
    /// `host:address`, empty when openconnect printed `RESOLVE=`.
    public var resolve: String

    public init(cookie: String, connectURL: String, fingerprint: String, resolve: String) {
        self.cookie = cookie
        self.connectURL = connectURL
        self.fingerprint = fingerprint
        self.resolve = resolve
    }
}

extension AuthResult: CustomStringConvertible, CustomDebugStringConvertible {
    // Keep the cookie out of any accidental string interpolation.
    public var description: String { "AuthResult(<redacted>)" }
    public var debugDescription: String { description }
}

public enum AuthOutputParser {
    /// Parses the `KEY='value'` lines. Nothing is evaluated by a shell.
    ///
    /// openconnect 9.x prints values between single quotes without escaping them,
    /// so a value is everything between the first and the last quote of its line.
    /// The POSIX `'\''` form is decoded too, in case a later version starts escaping.
    public static func parse(_ text: String) -> AuthResult? {
        var values: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            guard let eq = rawLine.firstIndex(of: "=") else { continue }
            let key = String(rawLine[..<eq])
            var value = rawLine[rawLine.index(after: eq)...]
            if value.count >= 2, value.first == "'", value.last == "'" {
                value = value.dropFirst().dropLast()
            } else if value.contains("'") {
                return nil
            }
            guard values[key] == nil else { return nil }
            values[key] = String(value).replacingOccurrences(of: "'\\''", with: "'")
        }

        guard let cookie = values["COOKIE"], !cookie.isEmpty,
              let fingerprint = values["FINGERPRINT"], !fingerprint.isEmpty
        else { return nil }

        var url = values["CONNECT_URL"] ?? ""
        if url.isEmpty, let host = values["HOST"], !host.isEmpty {
            url = "https://\(host)/"
        }
        guard !url.isEmpty else { return nil }

        let result = AuthResult(cookie: cookie, connectURL: url, fingerprint: fingerprint,
                                resolve: values["RESOLVE"] ?? "")
        // These travel to the root helper as one line each.
        for field in [result.cookie, result.connectURL, result.fingerprint, result.resolve] {
            if field.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) { return nil }
        }
        return result
    }
}
