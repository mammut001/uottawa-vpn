import Foundation

public enum TunnelError: Error, Equatable, Sendable {
    case authorizationCancelled
    case alreadyRunning
    case launchFailed(String)
}

public protocol TunnelHandle: AnyObject, Sendable {
    /// Hands the authenticated session to the waiting root supervisor, which then connects.
    func start(_ auth: AuthResult) throws
    /// Asks the root supervisor to stop openconnect. Idempotent, needs no privileges.
    func stop()
    func readLog() -> String
    func isProcessAlive(_ pid: Int32) -> Bool
}

public protocol TunnelLaunching: Sendable {
    /// Gets administrator approval and starts the root supervisor. Nothing connects until
    /// `TunnelHandle.start`; `TunnelHandle.stop` before that makes the supervisor exit.
    func prepare(openconnect: String, prompt: String) async throws -> TunnelHandle
}

/// Starts the root supervisor through one administrator prompt and hands it the cookie
/// over a FIFO.
public struct TunnelLauncher: TunnelLaunching {
    private let script: RootScript
    private let privileged: Bool
    private let sudoPath: String?
    private let touchIDEnabled: @Sendable () -> Bool

    /// With a `sudoPath`, and Touch ID enabled for sudo, approval is a fingerprint; otherwise,
    /// or if that does not go through, it is the AppleScript password prompt.
    /// `privileged: false` runs the same AppleScript without the admin clause (tests).
    public init(script: RootScript = .production, privileged: Bool = true, sudoPath: String? = nil,
                touchIDEnabled: @escaping @Sendable () -> Bool = { TunnelLauncher.isTouchIDEnabledForSudo() }) {
        self.script = script
        self.privileged = privileged
        self.sudoPath = sudoPath
        self.touchIDEnabled = touchIDEnabled
    }

    public static func isTouchIDEnabledForSudo(config: String = "/etc/pam.d/sudo_local") -> Bool {
        guard let text = try? String(contentsOfFile: config, encoding: .utf8) else { return false }
        return text.split(whereSeparator: \.isNewline).contains { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.count >= 3 && fields[0] == "auth" && fields[1] == "sufficient"
                && fields[2].hasPrefix("pam_tid.so")
        }
    }

    private func approveAndRunLauncher(fifo: String, openconnect: String,
                                       prompt: String) async throws -> (Int32, String, String) {
        if let sudoPath, touchIDEnabled() {
            // -k: always ask, never ride on a cached sudo timestamp. The launcher itself exits 0
            // whatever happens, so a non-zero status means sudo did not let us in.
            let arguments = ["-k", "/bin/bash", "-p", "-c", script.launcher,
                             "uottawa-vpn-launch", fifo, openconnect, script.supervisor]
            let result = try await Self.run(sudoPath, arguments)
            try Task.checkCancellation()
            if result.0 == 0 { return result }
        }
        let arguments = Self.osascriptArguments(script: script, privileged: privileged,
                                                fifo: fifo, openconnect: openconnect, prompt: prompt)
        return try await Self.run("/usr/bin/osascript", arguments)
    }

    static func osascriptArguments(script: RootScript, privileged: Bool,
                                   fifo: String, openconnect: String, prompt: String) -> [String] {
        // Every variable part is an argv item and goes through `quoted form of`;
        // no AppleScript source is built from data.
        var command = #"do shell script "exec /bin/bash -p -c " & quoted form of (item 1 of argv) & " uottawa-vpn-launch " & quoted form of (item 2 of argv) & " " & quoted form of (item 3 of argv) & " " & quoted form of (item 4 of argv)"#
        if privileged {
            command += " with prompt (item 5 of argv) with administrator privileges"
        }
        return ["-e", "on run argv", "-e", command, "-e", "end run",
                script.launcher, fifo, openconnect, script.supervisor, prompt]
    }

    public func prepare(openconnect: String, prompt: String) async throws -> TunnelHandle {
        // Per-user temp dir, fresh random name, mode 0700. Holds only a FIFO, and only briefly.
        var template = Array((NSTemporaryDirectory() as NSString)
            .appendingPathComponent("uottawa-vpn.XXXXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else {
            throw TunnelError.launchFailed("cannot create temporary directory")
        }
        let directory = String(cString: made)
        let fifo = directory + "/control"
        defer {
            unlink(fifo)
            rmdir(directory)
        }
        guard mkfifo(fifo, 0o600) == 0 else {
            throw TunnelError.launchFailed("cannot create control pipe")
        }

        let (status, stdout, stderr) = try await approveAndRunLauncher(
            fifo: fifo, openconnect: openconnect, prompt: prompt)
        try Task.checkCancellation()
        guard status == 0 else {
            if stderr.contains("-128") { throw TunnelError.authorizationCancelled }
            throw TunnelError.launchFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let reply = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        switch reply {
        case "OK": break
        case "ALREADY_RUNNING": throw TunnelError.alreadyRunning
        default: throw TunnelError.launchFailed(reply.hasPrefix("ERROR ") ? String(reply.dropFirst(6)) : reply)
        }

        // O_NONBLOCK makes open() fail with ENXIO until the supervisor has the read end,
        // so we can time out. O_CLOEXEC keeps any later child of ours from holding the lifeline.
        var fd: Int32 = -1
        for _ in 0..<200 {
            fd = open(fifo, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 || errno != ENXIO { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard fd >= 0 else { throw TunnelError.launchFailed("the root helper did not start") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)

        return FIFOTunnelHandle(fd: fd, logPath: script.logPath)
    }

    private static func run(_ executable: String, _ arguments: [String]) async throws -> (Int32, String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: TunnelError.launchFailed(error.localizedDescription))
                        return
                    }
                    // Both outputs are a line or two, far below the pipe buffer size.
                    let o = out.fileHandleForReading.readDataToEndOfFile()
                    let e = err.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: (process.terminationStatus,
                                                    String(decoding: o, as: UTF8.self),
                                                    String(decoding: e, as: UTF8.self)))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

final class FIFOTunnelHandle: TunnelHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private let logPath: String

    init(fd: Int32, logPath: String) {
        self.fd = fd
        self.logPath = logPath
    }

    deinit { stop() }

    func start(_ auth: AuthResult) throws {
        let request = [auth.cookie, auth.fingerprint, auth.resolve, auth.connectURL]
            .map { $0 + "\n" }.joined()
        guard write(request) else {
            stop()
            throw TunnelError.launchFailed("could not hand the session to the root helper")
        }
    }

    func write(_ text: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return false }
        var bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeMutableBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }

    func stop() {
        _ = write("stop\n")
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    func readLog() -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: logPath)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    func isProcessAlive(_ pid: Int32) -> Bool {
        // Signal 0 delivers nothing; EPERM means "exists, owned by root".
        kill(pid, 0) == 0 || errno == EPERM
    }
}
