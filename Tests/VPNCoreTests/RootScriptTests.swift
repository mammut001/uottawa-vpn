import CryptoKit
import XCTest
@testable import VPNCore

/// Runs the real launcher and supervisor scripts, unprivileged, against a fake openconnect.
/// Most tests go through `TunnelLauncher(privileged: false)`, i.e. the real osascript
/// invocation minus `with administrator privileges`, so no prompt ever appears.
final class RootScriptTests: XCTestCase {
    private var dir = ""
    private var fake = ""
    private var script: RootScript!
    private var handles: [TunnelHandle] = []

    private let auth = AuthResult(
        cookie: "openconnect_strapkey=AAAA+b/c==; webvpn=FAKE@COOKIE@123",
        connectURL: "https://vpn.example.test/",
        fingerprint: "pin-sha256:AAAA+b/c=",
        resolve: "vpn.example.test:192.0.2.1")

    override func setUpWithError() throws {
        let base = try makeTempDir(self)
        // Spaces and a quote in the path, to exercise the quoting.
        dir = base + "/it's a dir"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        fake = dir + "/fake-openconnect"
        try writeExecutable(#"""
        #!/bin/bash
        d=$(dirname "$0")
        printf '%s\n' "$@" > "$d/argv"
        env > "$d/env"
        IFS= read -r cookie
        printf '%s' "$cookie" > "$d/cookie"
        mode=$(cat "$d/mode" 2>/dev/null)
        if [ "$mode" = stubborn ]; then
          trap '' TERM
        else
          trap 'echo yes > "$d/disconnected"; echo "User cancelled (SIGINT/SIGTERM); exiting."; exit 0' TERM
        fi
        echo $$ > "$d/pid"
        echo "Configured as 192.0.2.10, with SSL connected and DTLS connected"
        echo "Session authentication will expire at Wed, 16 Dec 2026 15:40:11 UTC"
        [ "$mode" = exit7 ] && exit 7
        n=0
        while [ $n -lt 300 ]; do sleep 0.2; n=$((n + 1)); done
        """#, to: fake)
        script = RootScript(runDirectory: dir + "/run", allowedExecutables: [fake],
                            runningCheck: ["/usr/bin/false"], allowedDomain: "example.test",
                            openTimeout: 3, killAfter: 2)
        let pidFile = dir + "/pid"
        addTeardownBlock {
            // Safety net for failed tests. Only ever targets the fake started by this test.
            guard let pid = Int32(readFile(pidFile).trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "command=", "-p", String(pid)]
            let out = Pipe()
            ps.standardOutput = out
            try? ps.run()
            let command = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            if command.contains("it's a dir/fake-openconnect") { kill(pid, SIGKILL) }
        }
    }

    override func tearDown() {
        handles.forEach { $0.stop() }
        handles = []
    }

    private var log: String { readFile(script.logPath) }
    private var status: TunnelLogStatus { TunnelLogParser.parse(log) }

    private func launch(_ auth: AuthResult? = nil) async throws -> TunnelHandle {
        let handle = try await TunnelLauncher(script: script, privileged: false)
            .prepare(openconnect: fake, prompt: "unused")
        handles.append(handle)
        try handle.start(auth ?? self.auth)
        return handle
    }

    func testScriptsAreValidBash32() throws {
        for text in [RootScript.production.launcher, RootScript.production.supervisor, script.launcher, script.supervisor] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n", "-c", text]
            try p.run()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, text)
        }
    }

    func testProductionConstants() {
        let p = RootScript.production
        XCTAssertEqual(p.allowedExecutables, ["/opt/homebrew/bin/openconnect", "/usr/local/bin/openconnect"])
        XCTAssertTrue(p.runDirectory.hasPrefix("/var/run/"))
        XCTAssertTrue(p.extraArguments.isEmpty)
        XCTAssertTrue(p.launcher.contains("'/usr/bin/pgrep' '-x' 'openconnect'"))
    }

    func testShellQuote() throws {
        for value in ["plain", "it's", "$(touch nope)", "a b;c", "`x`", "\\", "\"", "new\nline"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", "printf %s " + RootScript.shellQuote(value)]
            let out = Pipe()
            p.standardOutput = out
            try p.run()
            XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), value)
        }
    }

    func testOnlyThePrivilegedInvocationAsksForAdmin() {
        let on = TunnelLauncher.osascriptArguments(script: script, privileged: true, fifo: "f", openconnect: "o", prompt: "p")
        let off = TunnelLauncher.osascriptArguments(script: script, privileged: false, fifo: "f", openconnect: "o", prompt: "p")
        XCTAssertTrue(on[3].hasSuffix("with prompt (item 5 of argv) with administrator privileges"))
        XCTAssertFalse(off[3].contains("administrator"))
    }

    func testPrivilegedAppleScriptCompiles() throws {
        // osacompile only compiles; nothing is executed.
        let args = TunnelLauncher.osascriptArguments(script: script, privileged: true, fifo: "f", openconnect: "o", prompt: "p")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        p.arguments = ["-o", dir + "/check.scpt"] + Array(args[0..<6])
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
    }

    func testConnectThenDisconnect() async throws {
        let handle = try await launch()
        try await waitUntil("tunnel up") { self.status.expiry != nil }
        XCTAssertEqual(status.address, "192.0.2.10")
        XCTAssertNil(status.exitStatus)
        // The logged pid is openconnect's own, so SIGTERM reaches the right process.
        XCTAssertEqual(status.pid.map(String.init), readFile(dir + "/pid").trimmingCharacters(in: .whitespacesAndNewlines))

        handle.stop()
        try await waitUntil("exit marker") { self.status.exitStatus != nil }
        XCTAssertEqual(status.exitStatus, "0")
        XCTAssertEqual(readFile(dir + "/disconnected"), "yes\n")
        XCTAssertFalse(handle.isProcessAlive(status.pid!))
    }

    func testCookieTravelsOnStdinOnly() async throws {
        _ = try await launch()
        try await waitUntil("tunnel up") { self.status.isConfigured }
        XCTAssertEqual(readFile(dir + "/cookie"), auth.cookie)
        XCTAssertFalse(readFile(dir + "/argv").contains("COOKIE@123"))
        XCTAssertFalse(readFile(dir + "/env").contains("COOKIE@123"))
        XCTAssertFalse(log.contains("COOKIE@123"))
        XCTAssertEqual(readFile(dir + "/argv"), """
        --protocol=anyconnect
        --cookie-on-stdin
        --non-inter
        --servercert
        pin-sha256:AAAA+b/c=
        --resolve
        vpn.example.test:192.0.2.1
        https://vpn.example.test/

        """)
        XCTAssertTrue(readFile(dir + "/env").contains("TZ=UTC"))
        XCTAssertTrue(readFile(dir + "/env").contains("LC_ALL=C"))
    }

    func testEmptyResolveIsOmitted() async throws {
        var a = auth
        a.resolve = ""
        _ = try await launch(a)
        try await waitUntil("tunnel up") { self.status.isConfigured }
        XCTAssertFalse(readFile(dir + "/argv").contains("--resolve"))
    }

    func testControlPipeIsRemovedFromDisk() async throws {
        _ = try await launch()
        let left = try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory())
            .filter { $0.hasPrefix("uottawa-vpn.") }
        for name in left {
            XCTAssertFalse(FileManager.default.fileExists(atPath: NSTemporaryDirectory() + name + "/control"))
        }
    }

    func testOpenconnectExitingByItselfIsReported() async throws {
        try "exit7".write(toFile: dir + "/mode", atomically: true, encoding: .utf8)
        _ = try await launch()
        try await waitUntil("exit marker") { self.status.exitStatus != nil }
        XCTAssertEqual(status.exitStatus, "7")
    }

    func testStubbornOpenconnectIsKilledAfterGracePeriod() async throws {
        try "stubborn".write(toFile: dir + "/mode", atomically: true, encoding: .utf8)
        let handle = try await launch()
        try await waitUntil("tunnel up") { self.status.isConfigured }
        handle.stop()
        try await waitUntil("exit marker") { self.status.exitStatus != nil }
        XCTAssertEqual(status.exitStatus, "137")
        XCTAssertNotNil(status.error)
    }

    func testAlreadyRunning() async throws {
        script.runningCheck = ["/usr/bin/true"]
        do {
            _ = try await launch()
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TunnelError, .alreadyRunning)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/argv"))
    }

    func testUnexpectedExecutableIsRefused() async throws {
        script.allowedExecutables = ["/opt/somewhere-else/openconnect"]
        do {
            _ = try await launch()
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TunnelError, .launchFailed("unexpected openconnect path"))
        }
    }

    func testSymlinkedRunDirectoryIsRefused() async throws {
        try FileManager.default.createDirectory(atPath: dir + "/elsewhere", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: script.runDirectory, withDestinationPath: dir + "/elsewhere")
        do {
            _ = try await launch()
            XCTFail()
        } catch {
            XCTAssertEqual(error as? TunnelError, .launchFailed("run directory is a symlink"))
        }
    }

    private func assertRejected(_ message: String, _ mutate: (inout AuthResult) -> Void,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        var a = auth
        mutate(&a)
        try? FileManager.default.removeItem(atPath: script.logPath)
        _ = try await launch(a)
        try await waitUntil("rejection", file: file, line: line) { self.status.exitStatus != nil }
        XCTAssertEqual(status.error, message, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/argv"), "openconnect was started", file: file, line: line)
    }

    func testRejectsForeignHost() async throws {
        let message = "connect URL is outside the allowed domain"
        try await assertRejected(message) { $0.connectURL = "https://evil.invalid/" }
        try await assertRejected(message) { $0.connectURL = "https://example.test.evil.invalid/" }
        try await assertRejected(message) { $0.connectURL = "https://evilexample.test/" }
        try await assertRejected(message) { $0.connectURL = "https://evil.invalid?x.example.test" }
    }

    func testRejectsBadURL() async throws {
        let message = "invalid connect URL"
        try await assertRejected(message) { $0.connectURL = "http://vpn.example.test/" }
        try await assertRejected(message) { $0.connectURL = "--script=/bin/sh" }
        try await assertRejected(message) { $0.connectURL = "https://user@vpn.example.test/" }
        try await assertRejected(message) { $0.connectURL = "https://vpn.example.test/$(touch x)" }
        try await assertRejected(message) { $0.connectURL = "https://vpn.example.test/ --script=x" }
    }

    func testRejectsBadFingerprint() async throws {
        let message = "invalid server fingerprint"
        try await assertRejected(message) { $0.fingerprint = "--script=/bin/sh" }
        try await assertRejected(message) { $0.fingerprint = "pin-sha256:'; touch x; '" }
        try await assertRejected(message) { $0.fingerprint = "pin-sha256:" }
    }

    func testRejectsBadResolve() async throws {
        let message = "invalid resolve entry"
        try await assertRejected(message) { $0.resolve = "--script=x:y" }
        try await assertRejected(message) { $0.resolve = "a b:c" }
        try await assertRejected(message) { $0.resolve = "nocolon" }
    }

    func testRejectsEmptyCookie() async throws {
        try await assertRejected("empty cookie") { $0.cookie = "" }
    }

    // MARK: without osascript, to control who holds the FIFO

    private func startLauncherDirectly(fifo: String, ignoringSIGTERM: Bool = false) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        let launch = ["-p", "-c", script.launcher, "test-launch", fifo, fake, script.supervisor]
        p.arguments = ignoringSIGTERM
            ? ["-c", #"trap '' TERM; exec /bin/bash "$@""#, "ignore-term"] + launch
            : launch
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let reply = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(reply, "OK\n")
    }

    func testSIGKILLOfTheAppStopsTheTunnel() async throws {
        let fifo = dir + "/control"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        try startLauncherDirectly(fifo: fifo)

        // Stand-in for the app: holds the only write end until it is killed.
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/bash")
        app.arguments = ["-c", #"exec 9>"$1"; printf '%s\n' 'c=1' 'pin-sha256:AAAA=' '' 'https://vpn.example.test/' >&9; exec /bin/sleep 120"#, "fake-app", fifo]
        try app.run()
        defer { if app.isRunning { kill(app.processIdentifier, SIGKILL) } }

        try await waitUntil("tunnel up") { self.status.isConfigured }
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertNil(status.exitStatus, "tunnel must stay up while the app is alive")

        kill(app.processIdentifier, SIGKILL)
        try await waitUntil("exit marker") { self.status.exitStatus != nil }
        XCTAssertEqual(status.exitStatus, "0")
        XCTAssertEqual(readFile(dir + "/disconnected"), "yes\n")
    }

    /// Regression: the administrator context of `do shell script` ignores SIGTERM. Without a
    /// reset the watchdog could not be cancelled and killed the supervisor before it connected.
    func testConnectsAndDisconnectsWhenStartedWithSIGTERMIgnored() async throws {
        let fifo = dir + "/control"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        try startLauncherDirectly(fifo: fifo, ignoringSIGTERM: true)

        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/bash")
        app.arguments = ["-c", #"exec 9>"$1"; printf '%s\n' 'c=1' 'pin-sha256:AAAA=' '' 'https://vpn.example.test/' >&9; exec /bin/sleep 120"#, "fake-app", fifo]
        try app.run()
        defer { if app.isRunning { kill(app.processIdentifier, SIGKILL) } }

        try await waitUntil("tunnel up") { self.status.isConfigured || self.status.exitStatus != nil }
        XCTAssertNil(status.error)
        XCTAssertNil(status.exitStatus)

        kill(app.processIdentifier, SIGKILL)
        try await waitUntil("exit marker") { self.status.exitStatus != nil }
        XCTAssertEqual(status.exitStatus, "0")
        XCTAssertEqual(readFile(dir + "/disconnected"), "yes\n")
    }

    /// Regression: launchd idle-exits the authorization service about two minutes after the
    /// admin prompt and takes what is left of its process group with it. The tunnel must not
    /// belong to whatever started the launcher.
    func testTunnelRunsInItsOwnSession() async throws {
        _ = try await launch()
        try await waitUntil("tunnel up") { self.status.isConfigured }
        let pid = try XCTUnwrap(status.pid)
        XCTAssertNotEqual(getsid(pid), getsid(0))
        XCTAssertNotEqual(getpgid(pid), getpgrp())
    }

    private func launchThroughFakeSudo(_ body: String, touchID: Bool) async throws {
        let sudo = dir + "/fake-sudo"
        try writeExecutable("#!/bin/bash\nprintf '%s\\n' \"$1\" >> \"$(dirname \"$0\")/sudo-called\"\n" + body, to: sudo)
        let handle = try await TunnelLauncher(script: script, privileged: false, sudoPath: sudo,
                                              touchIDEnabled: { touchID })
            .prepare(openconnect: fake, prompt: "unused")
        handles.append(handle)
        try handle.start(auth)
        try await waitUntil("tunnel up") { self.status.isConfigured }
    }

    func testApprovalThroughSudoNeverUsesACachedTimestamp() async throws {
        try await launchThroughFakeSudo(#"shift; exec "$@""#, touchID: true)
        XCTAssertEqual(readFile(dir + "/sudo-called"), "-k\n")
    }

    func testFallsBackToThePasswordPromptWhenTouchIDFails() async throws {
        // privileged: false, so the fallback is the same AppleScript without the admin clause.
        try await launchThroughFakeSudo("exit 1", touchID: true)
        XCTAssertEqual(readFile(dir + "/sudo-called"), "-k\n")
    }

    func testSudoIsNotUsedUnlessTouchIDIsEnabledForIt() async throws {
        try await launchThroughFakeSudo("exit 1", touchID: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/sudo-called"))
    }

    func testDetectsTouchIDForSudo() throws {
        let path = dir + "/sudo_local"
        XCTAssertFalse(TunnelLauncher.isTouchIDEnabledForSudo(config: path))
        for (text, expected) in [("auth       sufficient     pam_tid.so\n", true),
                                 ("# comment\nauth sufficient pam_tid.so", true),
                                 ("#auth       sufficient     pam_tid.so\n", false),
                                 ("", false)] {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
            XCTAssertEqual(TunnelLauncher.isTouchIDEnabledForSudo(config: path), expected, text)
        }
    }

    func testNothingConnectsUntilTheSessionIsHandedOver() async throws {
        let handle = try await TunnelLauncher(script: script, privileged: false)
            .prepare(openconnect: fake, prompt: "unused")
        handles.append(handle)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertNil(status.pid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/argv"))
        try handle.start(auth)
        try await waitUntil("tunnel up") { self.status.isConfigured }
    }

    func testStoppingBeforeSignInFinishedEndsTheSupervisor() async throws {
        let handle = try await TunnelLauncher(script: script, privileged: false)
            .prepare(openconnect: fake, prompt: "unused")
        handle.stop()
        try await waitUntil("exit marker") { self.status.exitStatus != nil }
        XCTAssertEqual(status.error, "cancelled before connecting")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/argv"))
    }

    // MARK: openconnect shipped inside the app

    /// A fake app bundle whose helper is an ad-hoc signed stand-in for openconnect.
    private func makeBundle() throws -> String {
        let contents = dir + "/Some App.app/Contents"
        try FileManager.default.createDirectory(atPath: contents + "/Helpers", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: contents + "/Resources", withIntermediateDirectories: true)
        let helper = contents + "/Helpers/openconnect"
        try writeExecutable("""
        #!/bin/bash
        out=\(RootScript.shellQuote(dir))
        printf '%s\\n' "$0" > "$out/ran"
        printf '%s\\n' "$@" > "$out/argv"
        IFS= read -r cookie
        trap 'exit 0' TERM
        echo "Configured as 192.0.2.10, with SSL connected and DTLS connected"
        n=0
        while [ $n -lt 300 ]; do sleep 0.2; n=$((n + 1)); done
        """, to: helper)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["--force", "--sign", "-", "--identifier", "test.helper", helper]
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        try "#!/bin/sh\nexit 0\n".write(toFile: contents + "/Resources/vpnc-script", atomically: true, encoding: .utf8)
        script.allowedExecutables = []
        script.helperRequirement = #"identifier "test.helper""#
        script.vpncScriptSHA256 = sha256(of: contents + "/Resources/vpnc-script")
        return helper
    }

    private func sha256(of path: String) -> String {
        SHA256.hash(data: FileManager.default.contents(atPath: path)!)
            .map { String(format: "%02x", $0) }.joined()
    }

    private func assertHelperRefused(_ helper: String, _ message: String,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let handle = try await TunnelLauncher(script: script, privileged: false)
                .prepare(openconnect: helper, prompt: "unused")
            handles.append(handle)
            XCTFail("was not refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? TunnelError, .launchFailed(message), file: file, line: line)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/ran"), file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.runDirectory + "/bin"), file: file, line: line)
    }

    func testBundledHelperRunsFromTheRootOwnedCopy() async throws {
        let helper = try makeBundle()
        let handle = try await TunnelLauncher(script: script, privileged: false)
            .prepare(openconnect: helper, prompt: "unused")
        handles.append(handle)
        try handle.start(auth)
        try await waitUntil("tunnel up") { self.status.isConfigured }
        XCTAssertEqual(readFile(dir + "/ran"), script.runDirectory + "/bin/openconnect\n")
        XCTAssertTrue(readFile(dir + "/argv").contains("--script\n\(script.runDirectory)/bin/vpnc-script\n"))
    }

    func testReplacedHelperIsNotRun() async throws {
        let helper = try makeBundle()
        try FileManager.default.removeItem(atPath: helper)
        try writeExecutable("#!/bin/bash\ntouch \(RootScript.shellQuote(dir + "/ran"))\n", to: helper)
        await assertHelperRefused(helper, "bundled openconnect failed its signature check")
    }

    func testHelperSignedBySomeoneElseIsNotRun() async throws {
        let helper = try makeBundle()
        script.helperRequirement = RootScript.releaseHelperRequirement
        await assertHelperRefused(helper, "bundled openconnect failed its signature check")
    }

    func testModifiedVpncScriptIsRefused() async throws {
        let helper = try makeBundle()
        try "#!/bin/sh\necho gotcha\n".write(toFile: dir + "/Some App.app/Contents/Resources/vpnc-script",
                                             atomically: true, encoding: .utf8)
        await assertHelperRefused(helper, "bundled vpnc-script has been modified")
    }

    func testSymlinkedHelperFilesAreRefused() async throws {
        let helper = try makeBundle()
        let vpnc = dir + "/Some App.app/Contents/Resources/vpnc-script"
        try FileManager.default.moveItem(atPath: vpnc, toPath: dir + "/elsewhere-script")
        try FileManager.default.createSymbolicLink(atPath: vpnc, withDestinationPath: dir + "/elsewhere-script")
        await assertHelperRefused(helper, "bundled vpnc-script is not a regular file")
    }

    func testPinnedHashMatchesTheShippedVpncScript() {
        let shipped = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/vpnc-script").path
        XCTAssertEqual(sha256(of: shipped), RootScript.bundledVpncScriptSHA256)
    }

    func testBundledOpenconnectIsPreferred() {
        XCTAssertEqual(OpenConnect.locate(bundled: "/x/Contents/Helpers/openconnect", in: ["/usr/bin/true"]),
                       "/x/Contents/Helpers/openconnect")
        XCTAssertEqual(OpenConnect.locate(bundled: nil, in: ["/usr/bin/true"]), "/usr/bin/true")
        XCTAssertNil(OpenConnect.bundledPath(in: URL(fileURLWithPath: dir)))
    }

    func testSupervisorGivesUpIfTheAppNeverShowsUp() async throws {
        let fifo = dir + "/control"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        try startLauncherDirectly(fifo: fifo)
        try await waitUntil("watchdog") { self.status.exitStatus != nil }
        XCTAssertEqual(status.error, "app never opened the control pipe")
    }
}
