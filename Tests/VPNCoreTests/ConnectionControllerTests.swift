import XCTest
@testable import VPNCore

private final class FakeStore: CredentialStore, @unchecked Sendable {
    var stored: Credential?
    var loadError: CredentialError?
    var loads = 0
    func savedUsername() -> String? { stored?.username }
    func load() async throws -> Credential {
        loads += 1
        if let loadError { throw loadError }
        guard let stored else { throw CredentialError.unavailable }
        return stored
    }
    func save(_ credential: Credential) throws { stored = credential }
    func delete() throws { stored = nil }
}

private final class FakeProcesses: ProcessLister, @unchecked Sendable {
    var running = false
    func isRunning(named name: String) -> Bool { running }
}

private final class FakeAuth: Authenticating, @unchecked Sendable {
    var outcome: Result<AuthResult, AuthError> = .success(
        AuthResult(cookie: "c", connectURL: "https://vpn.example.test/", fingerprint: "pin-sha256:x", resolve: ""))
    var challenge: Challenge?
    let answers = Box<[String]>([])
    let cancelled = Box(false)
    private(set) var runs = 0
    var log: String { "auth log" }

    func run(username: String, password: String,
             onChallenge: @escaping @Sendable (Challenge) -> Void) async throws -> AuthResult {
        runs += 1
        if let challenge {
            onChallenge(challenge)
            while answers.value.isEmpty {
                if cancelled.value || Task.isCancelled { throw AuthError.cancelled }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        return try outcome.get()
    }
    func submit(_ answer: String) { answers.mutate { $0.append(answer) } }
    func cancel() { cancelled.mutate { $0 = true } }
}

private final class FakeTunnel: TunnelHandle, @unchecked Sendable {
    let log = Box("")
    let stops = Box(0)
    let alive = Box(true)
    var exitsOnStop = true
    let started = Box(false)
    func start(_ auth: AuthResult) throws { started.mutate { $0 = true } }
    func stop() {
        stops.mutate { $0 += 1 }
        if exitsOnStop { log.mutate { if !$0.contains("__UOVPN_EXIT__") { $0 += "__UOVPN_EXIT__ 0\n" } } }
    }
    func readLog() -> String { log.value }
    func isProcessAlive(_ pid: Int32) -> Bool { alive.value }
    func say(_ line: String) { log.mutate { $0 += line + "\n" } }
}

private final class FakeLauncher: TunnelLaunching, @unchecked Sendable {
    let tunnel = FakeTunnel()
    var error: TunnelError?
    let launches = Box(0)
    func prepare(openconnect: String, prompt: String) async throws -> TunnelHandle {
        launches.mutate { $0 += 1 }
        if let error { throw error }
        tunnel.log.mutate { $0 = "" }  // like the real launcher, which starts a fresh log
        return tunnel
    }
}

@MainActor
private final class FakeNotifier: Notifying {
    var scheduled: [Date] = []
    var drops = 0
    func scheduleExpiryWarning(at date: Date) { scheduled.append(date) }
    func cancelExpiryWarning() {}
    func notifyUnexpectedDrop() { drops += 1 }
}

@MainActor
final class ConnectionControllerTests: XCTestCase {
    private var store: FakeStore!
    private var processes: FakeProcesses!
    private var auth: FakeAuth!
    private var launcher: FakeLauncher!
    private var notifier: FakeNotifier!
    private var installed = true

    private func make(connectTimeout: TimeInterval = 60,
                      publicIP: @escaping @Sendable () async -> String? = { nil }) -> ConnectionController {
        var deps = ConnectionController.Dependencies(
            locateOpenConnect: { [unowned self] in self.installed ? "/fake/openconnect" : nil },
            processes: processes, credentials: store,
            makeAuthenticator: { [unowned self] _, _ in self.auth },
            launcher: launcher, notifier: notifier,
            adminPrompt: { "prompt" })
        deps.pollInterval = 0.02
        deps.lookUpPublicIP = publicIP
        deps.connectTimeout = connectTimeout
        deps.disconnectTimeout = 0.5
        return ConnectionController(dependencies: deps)
    }

    override func setUp() async throws {
        store = FakeStore()
        processes = FakeProcesses()
        auth = FakeAuth()
        launcher = FakeLauncher()
        notifier = FakeNotifier()
        installed = true
    }

    private func wait(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline { XCTFail("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func connect(_ c: ConnectionController, remember: Bool = false) {
        c.connect(server: .students, username: "placeholder-user", password: "placeholder-pass", remember: remember)
    }

    private func bringUp(_ c: ConnectionController) async throws {
        connect(c)
        try await wait("tunnel start") { c.state == .connecting(.startingTunnel) }
        launcher.tunnel.say("Configured as 192.0.2.10, with SSL connected and DTLS connected")
        try await wait("connected") { if case .connected = c.state { return true }; return false }
    }

    func testHappyPathThenDisconnect() async throws {
        let c = make()
        try await bringUp(c)
        guard case .connected(let info) = c.state else { return XCTFail() }
        XCTAssertEqual(info.address, "192.0.2.10")
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
        XCTAssertGreaterThan(launcher.tunnel.stops.value, 0)
        XCTAssertEqual(notifier.drops, 0)
    }

    func testPublicIPIsLookedUpOnceConnected() async throws {
        let lookups = Box(0)
        let c = make { lookups.mutate { $0 += 1 }; return "203.0.113.25" }
        try await bringUp(c)
        try await wait("public ip") {
            if case .connected(let i) = c.state { return i.publicIP == .known("203.0.113.25") }; return false
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(lookups.value, 1)
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
    }

    func testFailedPublicIPLookupLeavesTheTunnelUp() async throws {
        let c = make { nil }
        try await bringUp(c)
        try await wait("unavailable") {
            if case .connected(let i) = c.state { return i.publicIP == .unavailable }; return false
        }
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
    }

    func testPublicIPParsing() {
        XCTAssertEqual(PublicIP.parse("203.0.113.25\n"), "203.0.113.25")
        XCTAssertEqual(PublicIP.parse("2001:db8::1"), "2001:db8::1")
        XCTAssertNil(PublicIP.parse("<html>Sign in to the network</html>"))
        XCTAssertNil(PublicIP.parse(""))
    }

    func testExpiryIsShownAndScheduledOnce() async throws {
        let c = make()
        try await bringUp(c)
        launcher.tunnel.say("Session authentication will expire at Wed, 16 Dec 2026 15:40:11 UTC")
        try await wait("expiry") { if case .connected(let i) = c.state { return i.expiry != nil }; return false }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(notifier.scheduled, [TunnelLogParser.parseExpiry("Wed, 16 Dec 2026 15:40:11 UTC")!])
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
    }

    func testUnexpectedDropNotifies() async throws {
        let c = make()
        try await bringUp(c)
        launcher.tunnel.say("__UOVPN_EXIT__ 1")
        try await wait("dropped") { if case .failed(.dropped, _) = c.state { return true }; return false }
        XCTAssertEqual(notifier.drops, 1)
    }

    func testSupervisorVanishingCountsAsDrop() async throws {
        let c = make()
        connect(c)
        try await wait("tunnel start") { c.state == .connecting(.startingTunnel) }
        launcher.tunnel.say("__UOVPN_PID__ 424242")
        launcher.tunnel.say("Configured as 192.0.2.10, with SSL connected and DTLS connected")
        try await wait("connected") { if case .connected = c.state { return true }; return false }
        launcher.tunnel.alive.mutate { $0 = false }
        try await wait("dropped") { if case .failed(.dropped, _) = c.state { return true }; return false }
    }

    func testTunnelFailingBeforeItIsUp() async throws {
        let c = make()
        connect(c)
        try await wait("tunnel start") { c.state == .connecting(.startingTunnel) }
        launcher.tunnel.say("__UOVPN_ERROR__ invalid connect URL")
        launcher.tunnel.say("__UOVPN_EXIT__ 1")
        try await wait("failed") {
            if case .failed(.tunnelFailed("invalid connect URL"), _) = c.state { return true }; return false
        }
        XCTAssertEqual(notifier.drops, 0)
    }

    func testConnectTimeoutStopsTheTunnel() async throws {
        let c = make(connectTimeout: 0.2)
        connect(c)
        try await wait("timeout") { if case .failed(.connectTimeout, _) = c.state { return true }; return false }
        XCTAssertGreaterThan(launcher.tunnel.stops.value, 0)
    }

    func testDisconnectTimeout() async throws {
        let c = make()
        launcher.tunnel.exitsOnStop = false
        try await bringUp(c)
        c.disconnect()
        try await wait("timeout") { if case .failed(.disconnectTimeout, _) = c.state { return true }; return false }
    }

    func testNotInstalled() async throws {
        installed = false
        let c = make()
        XCTAssertFalse(c.openConnectInstalled)
        connect(c)
        try await wait("failed") { c.state == .failed(.notInstalled, log: "") }
        XCTAssertEqual(auth.runs, 0)
    }

    func testAlreadyRunningDoesNotEvenAuthenticate() async throws {
        processes.running = true
        let c = make()
        connect(c)
        try await wait("failed") { c.state == .failed(.alreadyRunning, log: "") }
        XCTAssertEqual(auth.runs, 0)
        XCTAssertEqual(launcher.launches.value, 0)
    }

    func testAlreadyRunningDoesNotAskForTouchID() async throws {
        processes.running = true
        store.stored = Credential(server: .students, username: "placeholder-user", password: "p")
        let c = make()
        c.connectWithSavedCredential()
        try await wait("failed") { c.state == .failed(.alreadyRunning, log: "") }
        XCTAssertEqual(store.loads, 0)
    }

    func testAlreadyRunningDetectedByRootHelper() async throws {
        launcher.error = .alreadyRunning
        let c = make()
        connect(c)
        try await wait("failed") { c.state == .failed(.alreadyRunning, log: "") }
    }

    func testAdminPromptCancelled() async throws {
        launcher.error = .authorizationCancelled
        store.stored = Credential(server: .students, username: "placeholder-user", password: "p")
        let c = make()
        c.connectWithSavedCredential()
        try await wait("failed") { c.state == .failed(.authorizationCancelled, log: "") }
        XCTAssertEqual(store.loads, 0, "the saved login is not read without approval")
        XCTAssertEqual(auth.runs, 0)
    }

    func testChallengeRoundTrip() async throws {
        auth.challenge = Challenge(message: "Enter Your Microsoft verification code", label: "Response:", isSecret: false)
        let c = make()
        connect(c)
        try await wait("challenge") { c.state == .challenge(self.auth.challenge!) }
        c.submitChallenge("135790")
        try await wait("tunnel start") { c.state == .connecting(.startingTunnel) }
        XCTAssertEqual(auth.answers.value, ["135790"])
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
    }

    func testCancelDuringChallenge() async throws {
        auth.challenge = Challenge(message: "m", label: "Response:", isSecret: false)
        let c = make()
        connect(c)
        try await wait("challenge") { c.state == .challenge(self.auth.challenge!) }
        XCTAssertEqual(launcher.launches.value, 1, "approval comes before the code is asked for")
        c.cancel()
        try await wait("disconnected") { c.state == .disconnected }
        XCTAssertFalse(launcher.tunnel.started.value)
        XCTAssertGreaterThan(launcher.tunnel.stops.value, 0)
    }

    func testSavesOnlyAfterSuccess() async throws {
        auth.outcome = .failure(.wrongCredentials)
        let c = make()
        connect(c, remember: true)
        try await wait("failed") { c.state == .failed(.auth(.wrongCredentials), log: "auth log") }
        XCTAssertNil(store.stored)

        auth.outcome = .success(AuthResult(cookie: "c", connectURL: "https://vpn.example.test/", fingerprint: "f", resolve: ""))
        connect(c, remember: true)
        try await wait("tunnel start") { c.state == .connecting(.startingTunnel) }
        XCTAssertEqual(store.stored?.username, "placeholder-user")
        XCTAssertEqual(c.savedUsername, "placeholder-user")
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
    }

    func testDoesNotSaveWithoutRemember() async throws {
        let c = make()
        try await bringUp(c)
        XCTAssertNil(store.stored)
        c.disconnect()
        try await wait("disconnected") { c.state == .disconnected }
    }

    func testTouchIDCancelledGoesBackQuietly() async throws {
        store.stored = Credential(server: .students, username: "placeholder-user", password: "p")
        store.loadError = .cancelled
        let c = make()
        c.connectWithSavedCredential()
        try await wait("loaded") { self.store.loads == 1 && c.state == .disconnected }
        XCTAssertEqual(auth.runs, 0)
    }

    func testForget() {
        store.stored = Credential(server: .students, username: "placeholder-user", password: "p")
        let c = make()
        XCTAssertEqual(c.savedUsername, "placeholder-user")
        c.forgetCredential()
        XCTAssertNil(store.stored)
        XCTAssertNil(c.savedUsername)
    }

    func testShutdownStopsALiveTunnel() async throws {
        let c = make()
        try await bringUp(c)
        c.shutdown()
        XCTAssertGreaterThan(launcher.tunnel.stops.value, 0)
    }

    func testDismissError() async throws {
        installed = false
        let c = make()
        connect(c)
        try await wait("failed") { c.state == .failed(.notInstalled, log: "") }
        try await Task.sleep(nanoseconds: 100_000_000)
        c.dismissError()
        XCTAssertEqual(c.state, .disconnected)
    }
}
