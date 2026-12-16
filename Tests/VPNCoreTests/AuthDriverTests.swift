import XCTest
@testable import VPNCore

/// End to end: the real driver, real pipes and a real child process. The child is a shell
/// script that reproduces what openconnect 9.21 prints (prompts on stderr, no newline).
final class AuthDriverTests: XCTestCase {
    private var dir = ""
    private var exe = ""

    private let user = "placeholder-user"
    private let password = "placeholder pass'word $HOME"
    private let code = "135790"
    private let cookie = "openconnect_strapkey=AAAA==; webvpn=FAKE@COOKIE@123"

    override func setUpWithError() throws {
        dir = try makeTempDir(self)
        exe = dir + "/fake-openconnect"
        try writeExecutable(#"""
        #!/bin/bash
        d=$(dirname "$0")
        echo $$ > "$d/pid"
        printf '%s\n' "$@" > "$d/argv"
        env > "$d/env"
        mode=${@: -1}
        e() { printf "$@" >&2; }
        ask() { IFS= read -r reply || { e 'fgets (stdin): Resource temporarily unavailable\n'; exit 1; }; }
        e 'POST https://vpn.example.test/students\n'
        e 'Connected to 192.0.2.1:443\n'
        e 'SSL negotiation with vpn.example.test\n'
        case "$mode" in
          cert)
            e '\nCertificate from VPN server "vpn.example.test" failed verification.\nReason: signer not found\n'
            e "Enter 'yes' to accept, 'no' to abort; anything else to view: "
            ask; echo "$reply" > "$d/cert-answer"; exit 1 ;;
          offline)
            e "getaddrinfo failed for host 'vpn.example.test'\nFailed to open HTTPS connection to vpn.example.test\n"
            exit 1 ;;
          hang)
            exec sleep 30 ;;
          garbage)
            echo 'nonsense'; exit 0 ;;
        esac
        e 'XML POST enabled\nPlease enter your username and password.\n'
        e 'Username:'; ask; printf '%s' "$reply" > "$d/username"
        e 'Password:'; ask; printf '%s' "$reply" > "$d/password"
        e '\nPOST https://vpn.example.test/students\n'
        if [ "$reply" != "placeholder pass'word \$HOME" ]; then
          e 'Login failed.\nPlease enter your username and password.\nUsername:'
          ask; exit 1
        fi
        e 'Enter Your Microsoft verification code\n'
        e 'Resp'; sleep 0.1; e 'onse:'
        ask; printf '%s' "$reply" > "$d/code"
        e '\nPOST https://vpn.example.test/students\n'
        if [ "$reply" != 135790 ]; then
          e 'Login failed.\nPlease enter your username and password.\nUsername:'
          ask; exit 1
        fi
        printf '%s\n' "COOKIE='openconnect_strapkey=AAAA==; webvpn=FAKE@COOKIE@123'"
        printf '%s\n' "HOST='192.0.2.1'"
        printf '%s\n' "CONNECT_URL='https://vpn.example.test/'"
        printf '%s\n' "FINGERPRINT='pin-sha256:AAAA='"
        printf '%s\n' "RESOLVE='vpn.example.test:192.0.2.1'"
        """#, to: exe)
    }

    private func driver(_ mode: String, _ configure: (inout AuthDriver.Timing) -> Void = { _ in }) -> AuthDriver {
        var timing = AuthDriver.Timing()
        timing.promptQuiet = 0.4
        configure(&timing)
        return AuthDriver(executable: exe, server: mode, timing: timing)
    }

    private func childIsGone() -> Bool {
        guard let pid = Int32(readFile(dir + "/pid").trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    private func expectFailure(_ expected: AuthError, from d: AuthDriver, password: String? = nil,
                               onChallenge: @escaping @Sendable (Challenge) -> Void = { _ in },
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await d.run(username: user, password: password ?? self.password, onChallenge: onChallenge)
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? AuthError, expected, file: file, line: line)
        }
    }

    func testSuccessfulLoginWithMFA() async throws {
        let d = driver("ok")
        let seen = Box<[Challenge]>([])
        let code = self.code
        let result = try await d.run(username: user, password: password) { challenge in
            seen.mutate { $0.append(challenge) }
            d.submit(code)
        }
        XCTAssertEqual(result, AuthResult(cookie: cookie, connectURL: "https://vpn.example.test/",
                                          fingerprint: "pin-sha256:AAAA=", resolve: "vpn.example.test:192.0.2.1"))
        XCTAssertEqual(seen.value, [Challenge(message: "Enter Your Microsoft verification code",
                                              label: "Response:", isSecret: false)])
        XCTAssertEqual(readFile(dir + "/username"), user)
        XCTAssertEqual(readFile(dir + "/password"), password)
        XCTAssertEqual(readFile(dir + "/code"), code)
    }

    func testSecretsStayOutOfArgvEnvironmentAndLog() async throws {
        let d = driver("ok")
        let code = self.code
        _ = try await d.run(username: user, password: password) { _ in d.submit(code) }
        for text in [readFile(dir + "/argv"), readFile(dir + "/env"), d.log] {
            XCTAssertFalse(text.contains(password))
            XCTAssertFalse(text.contains(code))
            XCTAssertFalse(text.contains("FAKE@COOKIE"))
        }
        XCTAssertEqual(readFile(dir + "/argv"), "--protocol=anyconnect\n--authenticate\nok\n")
        XCTAssertTrue(d.log.contains("Enter Your Microsoft verification code"))
    }

    func testWrongPassword() async throws {
        let asked = Box(0)
        await expectFailure(.wrongCredentials, from: driver("ok"), password: "not it") { _ in
            asked.mutate { $0 += 1 }
        }
        XCTAssertEqual(asked.value, 0)
        XCTAssertTrue(childIsGone())
    }

    func testWrongCode() async throws {
        let d = driver("ok")
        await expectFailure(.challengeRejected, from: d) { _ in d.submit("000000") }
        XCTAssertTrue(childIsGone())
    }

    func testCancelAtMFA() async throws {
        let d = driver("ok")
        await expectFailure(.cancelled, from: d) { _ in d.cancel() }
        XCTAssertTrue(childIsGone())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/code"))
    }

    func testTaskCancellation() async throws {
        let d = driver("hang")
        let user = self.user
        let task = Task {
            try await withTaskCancellationHandler {
                try await d.run(username: user, password: "x") { _ in }
            } onCancel: { d.cancel() }
        }
        try await waitUntil("child to start") { FileManager.default.fileExists(atPath: self.dir + "/env") }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertEqual(error as? AuthError, .cancelled)
        }
    }

    func testCancelBeforeRun() async {
        let d = driver("ok")
        d.cancel()
        await expectFailure(.cancelled, from: d)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/pid"))
    }

    func testUntrustedCertificateIsNotAccepted() async throws {
        await expectFailure(.certificateUntrusted, from: driver("cert"))
        XCTAssertNotEqual(readFile(dir + "/cert-answer"), "yes\n")
        XCTAssertTrue(childIsGone())
    }

    func testNetworkFailure() async {
        await expectFailure(.network, from: driver("offline"))
    }

    func testServerTimeout() async {
        await expectFailure(.timeout, from: driver("hang") { $0.serverTimeout = 1 })
        XCTAssertTrue(childIsGone())
    }

    func testUserTimeout() async {
        await expectFailure(.timeout, from: driver("ok") { $0.userTimeout = 1 })
        XCTAssertTrue(childIsGone())
    }

    func testUnparseableSuccessOutput() async {
        await expectFailure(.failed("unexpected output from openconnect --authenticate"), from: driver("garbage"))
    }

    func testMissingExecutable() async {
        let d = AuthDriver(executable: dir + "/nope", server: "ok")
        do {
            _ = try await d.run(username: user, password: password) { _ in }
            XCTFail()
        } catch {
            guard case .failed? = error as? AuthError else { return XCTFail("\(error)") }
        }
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.withLock { stored } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&stored) } }
}
