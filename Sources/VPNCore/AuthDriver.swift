import Foundation

public protocol Authenticating: AnyObject, Sendable {
    /// Runs one authentication attempt. `onChallenge` is called for every prompt the user
    /// has to answer; reply with `submit`. Throws `AuthError`.
    func run(username: String, password: String,
             onChallenge: @escaping @Sendable (Challenge) -> Void) async throws -> AuthResult
    func submit(_ answer: String)
    func cancel()
    /// Stderr of the attempt. Never contains stdout (which carries the cookie).
    var log: String { get }
}

/// Drives `openconnect --authenticate` as the current user over plain pipes.
/// (Verified against openconnect 9.21: no pty is needed; prompts go to stderr.)
public final class AuthDriver: Authenticating, @unchecked Sendable {
    public struct Timing: Sendable {
        /// Quiet time before an unterminated tail ending in ":" counts as a prompt.
        public var promptQuiet: TimeInterval = 0.25
        /// Quiet time before any other unterminated tail counts as a prompt.
        public var oddPromptQuiet: TimeInterval = 2
        /// Longest we wait for openconnect while it is not waiting for the user.
        public var serverTimeout: TimeInterval = 120
        /// Longest we wait for the user to answer a challenge.
        public var userTimeout: TimeInterval = 300
        public init() {}
    }

    private enum Event: Sendable {
        case stdout(Data)
        case stderr(Data)
        case stdoutClosed
        case stderrClosed
        case quiet(Int)
        case deadline(Int)
        case answer(String)
        case cancel
    }

    private let executable: String
    private let arguments: [String]
    private let timing: Timing
    private let lock = NSLock()
    private var continuation: AsyncStream<Event>.Continuation?
    private var cancelled = false
    private var logText = ""

    public init(executable: String, server: String, extraArguments: [String] = [], timing: Timing = Timing()) {
        self.executable = executable
        self.arguments = ["--protocol=anyconnect", "--authenticate"] + extraArguments + [server]
        self.timing = timing
    }

    public var log: String {
        lock.lock(); defer { lock.unlock() }
        return logText
    }

    public func submit(_ answer: String) { send(.answer(answer)) }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        send(.cancel)
    }

    private func send(_ event: Event) {
        lock.lock()
        let c = continuation
        lock.unlock()
        c?.yield(event)
    }

    public func run(username: String, password: String,
                    onChallenge: @escaping @Sendable (Challenge) -> Void) async throws -> AuthResult {
        let (stream, cont) = AsyncStream<Event>.makeStream()
        let alreadyCancelled = lock.withLock {
            continuation = cont
            return cancelled
        }
        if alreadyCancelled { throw AuthError.cancelled }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "LC_ALL": "C",
        ]
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let input = stdin.fileHandleForWriting
        // A child that died must give us EPIPE, not kill the app with SIGPIPE.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        _ = fcntl(input.fileDescriptor, F_SETFD, FD_CLOEXEC)

        // terminationHandler rather than waitUntilExit(): the latter can hang when called
        // from a thread other than the one that launched the process.
        let exit = ExitSignal()
        process.terminationHandler = { _ in exit.fire() }
        do {
            try process.run()
        } catch {
            throw AuthError.failed(error.localizedDescription)
        }
        Self.pump(stdout.fileHandleForReading, to: cont, data: { .stdout($0) }, closed: .stdoutClosed)
        Self.pump(stderr.fileHandleForReading, to: cont, data: { .stderr($0) }, closed: .stderrClosed)

        var machine = AuthStateMachine()
        var output = Data()
        var openStreams = 2
        var quietGeneration = 0
        var deadlineGeneration = 0
        var awaitingUser = false
        var verdict: AuthError?
        let secretsToRedact = [password, username].filter { !$0.isEmpty }
        var answers: [String] = []

        func after(_ seconds: TimeInterval, _ event: Event) {
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { cont.yield(event) }
        }
        func armDeadline(_ seconds: TimeInterval) {
            deadlineGeneration += 1
            after(seconds, .deadline(deadlineGeneration))
        }
        func write(_ line: String) {
            // Answers are single lines; a stray newline would answer the next prompt too.
            let clean = line.filter { !$0.isNewline }
            try? input.write(contentsOf: Data((clean + "\n").utf8))
        }
        func stopChild() {
            guard process.isRunning else { return }
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                // `process` is retained here, so this can only ever hit our own child.
                if process.isRunning { kill(pid, SIGKILL) }
            }
        }
        func abort(_ error: AuthError) {
            if verdict == nil { verdict = error }
            stopChild()
        }
        func publishLog() {
            let text = LogSanitizer.sanitize(machine.lines.joined(separator: "\n"),
                                             secrets: secretsToRedact + answers)
            lock.withLock { logText = text }
        }

        armDeadline(timing.serverTimeout)

        loop: for await event in stream {
            switch event {
            case .stdout(let data):
                output.append(data)
            case .stderr(let data):
                machine.receive(data)
                publishLog()
                quietGeneration += 1
                if machine.hasPartialLine, verdict == nil, !awaitingUser {
                    after(machine.tailLooksLikePrompt ? timing.promptQuiet : timing.oddPromptQuiet,
                          .quiet(quietGeneration))
                }
            case .quiet(let generation):
                guard generation == quietGeneration, verdict == nil, !awaitingUser,
                      let action = machine.takePrompt() else { continue }
                publishLog()
                switch action {
                case .sendUsername:
                    write(username)
                    armDeadline(timing.serverTimeout)
                case .sendPassword:
                    write(password)
                    armDeadline(timing.serverTimeout)
                case .ask(let challenge):
                    awaitingUser = true
                    armDeadline(timing.userTimeout)
                    onChallenge(challenge)
                case .fail(let error):
                    abort(error)
                }
            case .answer(let text):
                guard awaitingUser, verdict == nil else { continue }
                awaitingUser = false
                if text.count >= 4 { answers.append(text) }
                write(text)
                armDeadline(timing.serverTimeout)
            case .deadline(let generation):
                if generation == deadlineGeneration { abort(.timeout) }
            case .cancel:
                abort(.cancelled)
            case .stdoutClosed, .stderrClosed:
                openStreams -= 1
                if openStreams == 0 { break loop }
            }
        }

        if Task.isCancelled { abort(.cancelled) }
        try? input.close()
        // Both pipes are closed, so the child is exiting.
        await exit.wait()
        machine.finish()
        publishLog()
        let wasCancelled = lock.withLock {
            continuation = nil
            return cancelled
        }
        cont.finish()

        if wasCancelled || Task.isCancelled { throw AuthError.cancelled }
        if let verdict { throw verdict }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw machine.classifyFailure()
        }
        guard let result = AuthOutputParser.parse(String(decoding: output, as: UTF8.self)) else {
            throw AuthError.failed("unexpected output from openconnect --authenticate")
        }
        return result
    }

    private static func pump(_ handle: FileHandle, to cont: AsyncStream<Event>.Continuation,
                             data: @escaping @Sendable (Data) -> Event, closed: Event) {
        let fd = handle.fileDescriptor
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n > 0 {
                    cont.yield(data(Data(buffer[0..<n])))
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            try? handle.close()
            cont.yield(closed)
        }
    }
}

final class ExitSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            fired = true
            defer { waiter = nil }
            return waiter
        }
        w?.resume()
    }

    func wait() async {
        await withCheckedContinuation { c in
            let done = lock.withLock { () -> Bool in
                if fired { return true }
                waiter = c
                return false
            }
            if done { c.resume() }
        }
    }
}
