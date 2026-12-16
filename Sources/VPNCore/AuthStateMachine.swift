import Foundation

public struct Challenge: Equatable, Sendable {
    /// Text the server printed before the prompt, e.g. "Enter Your Microsoft verification code".
    public var message: String
    /// The prompt itself, e.g. "Response:".
    public var label: String
    public var isSecret: Bool

    public init(message: String, label: String, isSecret: Bool) {
        self.message = message
        self.label = label
        self.isSecret = isSecret
    }
}

public enum AuthError: Error, Equatable, Sendable {
    case wrongCredentials
    case challengeRejected
    case certificateUntrusted
    case network
    case timeout
    case cancelled
    case failed(String)
}

/// Decides what to do with each prompt of `openconnect --authenticate`.
///
/// openconnect writes form messages, progress and prompts to stderr. Messages and
/// progress end in a newline; a prompt does not, and then openconnect blocks on stdin.
/// The caller feeds bytes in with `receive` and calls `takePrompt` once the unterminated
/// tail has been quiet for a moment. No I/O happens in here.
public struct AuthStateMachine: Sendable {
    public enum Action: Equatable, Sendable {
        case sendUsername
        case sendPassword
        case ask(Challenge)
        case fail(AuthError)
    }

    private enum Phase: Equatable {
        case start
        case usernameSent
        case passwordSent
        case challenged
    }

    private var phase: Phase = .start
    private var tail = Data()
    private var messages: [String] = []
    public private(set) var lines: [String] = []
    public private(set) var sawLoginFailure = false

    public init() {}

    public var hasPartialLine: Bool { !tail.isEmpty }

    /// True when the unterminated tail looks like a finished prompt, so a short wait suffices.
    public var tailLooksLikePrompt: Bool {
        String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespaces).hasSuffix(":")
    }

    public mutating func receive(_ data: Data) {
        tail.append(data)
        while let nl = tail.firstIndex(of: 0x0A) {
            let line = String(decoding: tail[tail.startIndex..<nl], as: UTF8.self)
            tail = Data(tail[tail.index(after: nl)...])
            appendLine(line)
        }
    }

    /// Flushes an unterminated last line into the log (process has exited).
    public mutating func finish() {
        guard !tail.isEmpty else { return }
        appendLine(String(decoding: tail, as: UTF8.self))
        tail = Data()
    }

    private mutating func appendLine(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        lines.append(line)
        if lines.count > 400 { lines.removeFirst(lines.count - 400) }
        if line.localizedCaseInsensitiveContains("login failed") { sawLoginFailure = true }
        if !Self.isNoise(line) {
            messages.append(line)
            if messages.count > 12 { messages.removeFirst() }
        }
    }

    static func isNoise(_ line: String) -> Bool {
        let prefixes = [
            "POST ", "GET ", "Connected to ", "Attempting to connect", "SSL negotiation",
            "Server certificate verify failed", "Failed to connect to ", "Got ", "XML POST",
            "fgets ", "Using ", "Refreshing ",
        ]
        return prefixes.contains { line.hasPrefix($0) }
    }

    /// Consumes the pending prompt and returns what to do about it.
    public mutating func takePrompt() -> Action? {
        let label = String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return nil }
        tail = Data()
        lines.append(label)
        let message = messages.joined(separator: "\n")
        messages = []

        let key = label.lowercased()
        // Never accept an unverifiable certificate on the user's behalf.
        if key.contains("'yes' to accept") || message.lowercased().contains("failed verification") {
            return .fail(.certificateUntrusted)
        }

        let name = key.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
        switch (name, phase) {
        case ("username", .start):
            phase = .usernameSent
            return .sendUsername
        case ("username", .usernameSent), ("username", .passwordSent):
            return .fail(.wrongCredentials)
        case ("username", .challenged):
            // Back at the login form after a challenge was answered.
            return .fail(.challengeRejected)
        case ("password", .start), ("password", .usernameSent):
            phase = .passwordSent
            return .sendPassword
        default:
            // Everything else, including a later field that happens to be called
            // "Password:", goes to the user. The stored password is sent once at most.
            phase = .challenged
            return .ask(Challenge(message: message, label: label,
                                  isSecret: key.contains("password")))
        }
    }

    /// Classifies a non-zero exit that happened without any prompt-level verdict.
    public func classifyFailure() -> AuthError {
        if sawLoginFailure {
            return phase == .challenged ? .challengeRejected : .wrongCredentials
        }
        let network = [
            "getaddrinfo failed", "Failed to open HTTPS connection", "Failed to connect to host",
            "Network is unreachable", "No route to host",
        ]
        if lines.contains(where: { line in network.contains { line.contains($0) } }) {
            if lines.contains(where: { $0.contains("Error in the certificate") }) { return .certificateUntrusted }
            return .network
        }
        let last = lines.last { !Self.isNoise($0) } ?? lines.last
        return .failed(last ?? "")
    }
}
