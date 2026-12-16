import Foundation
import Observation

public struct Credential: Equatable, Sendable {
    public var server: VPNServer
    public var username: String
    public var password: String

    public init(server: VPNServer, username: String, password: String) {
        self.server = server
        self.username = username
        self.password = password
    }
}

extension Credential: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "Credential(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CredentialError: Error, Equatable {
    case cancelled
    case unavailable
}

public protocol CredentialStore: Sendable {
    /// Username of the saved credential, without reading the password.
    func savedUsername() -> String?
    /// Reads the credential. Only called after the user approved the connection with
    /// Touch ID or their password. Throws `CredentialError`.
    func load() async throws -> Credential
    func save(_ credential: Credential) throws
    func delete() throws
}

@MainActor
public protocol Notifying {
    func scheduleExpiryWarning(at date: Date)
    func cancelExpiryWarning()
    func notifyUnexpectedDrop()
}

public struct ConnectedInfo: Equatable, Sendable {
    public var since: Date
    public var address: String
    public var expiry: Date?
    public var publicIP: PublicIPStatus

    public init(since: Date, address: String, expiry: Date?, publicIP: PublicIPStatus = .checking) {
        self.since = since
        self.address = address
        self.expiry = expiry
        self.publicIP = publicIP
    }
}

public enum PublicIPStatus: Equatable, Sendable {
    case checking
    case known(String)
    case unavailable
}

public enum Failure: Equatable, Sendable {
    case notInstalled
    case alreadyRunning
    case auth(AuthError)
    case authorizationCancelled
    case keychain
    case launch(String)
    case tunnelFailed(String)
    case connectTimeout
    case dropped
    case disconnectTimeout
}

public enum ConnectingStep: Equatable, Sendable {
    case unlocking
    case authenticating
    case authorizing
    case startingTunnel
}

public enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connecting(ConnectingStep)
    case challenge(Challenge)
    case connected(ConnectedInfo)
    case disconnecting
    case failed(Failure, log: String)
}

@MainActor
@Observable
public final class ConnectionController {
    public struct Dependencies {
        public var locateOpenConnect: () -> String?
        public var processes: ProcessLister
        public var credentials: CredentialStore
        public var makeAuthenticator: (_ openconnect: String, _ server: VPNServer) -> Authenticating
        public var launcher: TunnelLaunching
        public var notifier: Notifying
        public var adminPrompt: () -> String
        public var lookUpPublicIP: @Sendable () async -> String? = { nil }
        public var pollInterval: TimeInterval = 0.5
        public var connectTimeout: TimeInterval = 60
        public var disconnectTimeout: TimeInterval = 45

        public init(locateOpenConnect: @escaping () -> String?, processes: ProcessLister,
                    credentials: CredentialStore,
                    makeAuthenticator: @escaping (String, VPNServer) -> Authenticating,
                    launcher: TunnelLaunching, notifier: Notifying,
                    adminPrompt: @escaping () -> String) {
            self.locateOpenConnect = locateOpenConnect
            self.processes = processes
            self.credentials = credentials
            self.makeAuthenticator = makeAuthenticator
            self.launcher = launcher
            self.notifier = notifier
            self.adminPrompt = adminPrompt
        }
    }

    public private(set) var state: ConnectionState = .disconnected
    public private(set) var savedUsername: String?
    public private(set) var openConnectInstalled = true

    @ObservationIgnored private let deps: Dependencies
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var authenticator: Authenticating?
    @ObservationIgnored private var tunnel: TunnelHandle?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var stopRequestedAt: Date?

    public init(dependencies: Dependencies) {
        deps = dependencies
        refresh()
    }

    public func refresh() {
        savedUsername = deps.credentials.savedUsername()
        openConnectInstalled = deps.locateOpenConnect() != nil
    }

    private var canStart: Bool {
        switch state {
        case .disconnected, .failed: return task == nil && tunnel == nil
        default: return false
        }
    }

    public func connect(server: VPNServer, username: String, password: String, remember: Bool) {
        guard canStart else { return }
        let credential = Credential(server: server, username: username, password: password)
        begin { [weak self] in
            await self?.run(remember: remember) { credential }
        }
    }

    public func connectWithSavedCredential() {
        guard canStart else { return }
        let store = deps.credentials
        begin { [weak self] in
            await self?.run(remember: false) { [weak self] in
                self?.state = .connecting(.unlocking)
                return try await store.load()
            }
        }
    }

    private func begin(_ body: @escaping @MainActor () async -> Void) {
        stopRequested = false
        stopRequestedAt = nil
        state = .connecting(.authorizing)
        task = Task { @MainActor [weak self] in
            await body()
            self?.task = nil
        }
    }

    public func submitChallenge(_ answer: String) {
        guard case .challenge = state, let authenticator else { return }
        state = .connecting(.authenticating)
        authenticator.submit(answer)
    }

    /// Cancels an attempt that has not produced a tunnel yet; disconnects one that has.
    public func cancel() {
        if tunnel != nil {
            disconnect()
        } else {
            authenticator?.cancel()
            task?.cancel()
        }
    }

    public func disconnect() {
        guard let tunnel, !stopRequested else { return }
        stopRequested = true
        stopRequestedAt = Date()
        state = .disconnecting
        deps.notifier.cancelExpiryWarning()
        tunnel.stop()
    }

    public func forgetCredential() {
        do {
            try deps.credentials.delete()
        } catch {
            state = .failed(.keychain, log: "")
        }
        refresh()
    }

    public func dismissError() {
        guard case .failed = state, task == nil else { return }
        state = .disconnected
        refresh()
    }

    private func run(remember: Bool, credential: @MainActor () async throws -> Credential) async {
        guard let openconnect = deps.locateOpenConnect() else {
            state = .failed(.notInstalled, log: "")
            return
        }
        guard !deps.processes.isRunning(named: "openconnect") else {
            state = .failed(.alreadyRunning, log: "")
            return
        }

        // Approval first: it is the one Touch ID of the whole flow, and afterwards nothing
        // but a possible verification code stands between the user and the connection.
        state = .connecting(.authorizing)
        let handle: TunnelHandle
        do {
            handle = try await deps.launcher.prepare(openconnect: openconnect, prompt: deps.adminPrompt())
        } catch TunnelError.authorizationCancelled {
            state = .failed(.authorizationCancelled, log: "")
            return
        } catch TunnelError.alreadyRunning {
            state = .failed(.alreadyRunning, log: "")
            return
        } catch is CancellationError {
            state = .disconnected
            return
        } catch TunnelError.launchFailed(let detail) {
            state = .failed(.launch(detail), log: LogSanitizer.sanitize(detail))
            return
        } catch {
            state = .failed(.launch(error.localizedDescription), log: "")
            return
        }
        // Every early return below leaves a root supervisor waiting; this sends it away.
        var handedOver = false
        defer { if !handedOver { handle.stop() } }

        let cred: Credential
        do {
            cred = try await credential()
            try Task.checkCancellation()
        } catch CredentialError.cancelled {
            state = .disconnected
            return
        } catch is CancellationError {
            state = .disconnected
            return
        } catch {
            state = .failed(.keychain, log: "")
            return
        }

        state = .connecting(.authenticating)
        let auth = deps.makeAuthenticator(openconnect, cred.server)
        authenticator = auth
        defer { authenticator = nil }

        let result: AuthResult
        do {
            result = try await withTaskCancellationHandler {
                try await auth.run(username: cred.username, password: cred.password) { [weak self] challenge in
                    Task { @MainActor [weak self] in
                        guard let self, self.authenticator === auth,
                              case .connecting(.authenticating) = self.state else { return }
                        self.state = .challenge(challenge)
                    }
                }
            } onCancel: {
                auth.cancel()
            }
            try Task.checkCancellation()
        } catch AuthError.cancelled {
            state = .disconnected
            return
        } catch is CancellationError {
            state = .disconnected
            return
        } catch let error as AuthError {
            state = .failed(.auth(error), log: auth.log)
            return
        } catch {
            state = .failed(.auth(.failed(error.localizedDescription)), log: auth.log)
            return
        }
        authenticator = nil

        if remember {
            // Only now that the server accepted it. Failing to save must not fail the connection.
            try? deps.credentials.save(cred)
            savedUsername = deps.credentials.savedUsername()
        }

        guard !deps.processes.isRunning(named: "openconnect") else {
            state = .failed(.alreadyRunning, log: "")
            return
        }

        do {
            try handle.start(result)
        } catch {
            state = .failed(.launch("could not hand the session to the root helper"), log: "")
            return
        }
        handedOver = true
        tunnel = handle
        state = .connecting(.startingTunnel)
        if Task.isCancelled { disconnect() }
        await monitor(handle, secrets: [cred.username, cred.password])
        tunnel = nil
    }

    private func monitor(_ handle: TunnelHandle, secrets: [String]) async {
        let started = Date()
        var connectedSince: Date?
        var scheduledExpiry: Date?
        var missingProcessPolls = 0
        var timedOut = false
        let publicIP = PublicIPBox()
        var lookup: Task<Void, Never>?
        defer { lookup?.cancel() }

        while true {
            let text = handle.readLog()
            let status = TunnelLogParser.parse(text)
            let log = LogSanitizer.sanitize(Self.displayLog(text), secrets: secrets)

            var ended = status.exitStatus != nil
            if !ended, let pid = status.pid, !handle.isProcessAlive(pid) {
                // Normally the exit marker follows within milliseconds. If the supervisor
                // itself was killed it never will.
                missingProcessPolls += 1
                ended = missingProcessPolls >= 6
            }

            if ended {
                handle.stop()
                deps.notifier.cancelExpiryWarning()
                if timedOut {
                    state = .failed(.connectTimeout, log: log)
                } else if stopRequested {
                    state = .disconnected
                    refresh()
                } else if connectedSince != nil {
                    deps.notifier.notifyUnexpectedDrop()
                    state = .failed(.dropped, log: log)
                } else {
                    state = .failed(.tunnelFailed(status.error ?? ""), log: log)
                }
                return
            }

            if stopRequested {
                if let at = stopRequestedAt, Date().timeIntervalSince(at) > deps.disconnectTimeout {
                    state = .failed(.disconnectTimeout, log: log)
                    return
                }
            } else if let address = status.address {
                let since = connectedSince ?? Date()
                connectedSince = since
                if lookup == nil {
                    let look = deps.lookUpPublicIP
                    lookup = Task { @MainActor in
                        let found = await look()
                        publicIP.status = found.map(PublicIPStatus.known) ?? .unavailable
                    }
                }
                let info = ConnectedInfo(since: since, address: address, expiry: status.expiry,
                                         publicIP: publicIP.status)
                if state != .connected(info) { state = .connected(info) }
                if let expiry = status.expiry, expiry != scheduledExpiry {
                    scheduledExpiry = expiry
                    deps.notifier.scheduleExpiryWarning(at: expiry)
                }
            } else if Date().timeIntervalSince(started) > deps.connectTimeout {
                timedOut = true
                stopRequested = true
                stopRequestedAt = Date()
                handle.stop()
            }

            let nanos = UInt64(deps.pollInterval * 1_000_000_000)
            // Deliberately not cancellable: once a tunnel exists we watch it to the end.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(nanos))) { c.resume() }
            }
        }
    }

    @MainActor private final class PublicIPBox {
        var status = PublicIPStatus.checking
    }

    static func displayLog(_ text: String) -> String {
        text.split(separator: "\n")
            .filter { !$0.hasPrefix("__UOVPN_PID__") }
            .suffix(200)
            .joined(separator: "\n")
    }

    /// Called when the app is quitting. Does not wait: closing the FIFO is enough, the root
    /// supervisor takes the tunnel down on its own (also when the app never gets to run this).
    public func shutdown() {
        authenticator?.cancel()
        task?.cancel()
        tunnel?.stop()
    }
}
