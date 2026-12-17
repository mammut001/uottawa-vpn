import XCTest
@testable import VPNCore

/// Opt-in: `UOVPN_REAL_OPENCONNECT=1 swift test --filter RealOpenConnectTests`
///
/// Runs the installed openconnect, unprivileged, against a throwaway AnyConnect-ish server on
/// 127.0.0.1. The tunnel uses `--script-tun`, so there is no tun device and no route or DNS change.
final class RealOpenConnectTests: XCTestCase {
    private var dir = ""
    private var server: Process?
    private var port = ""
    private var pin = ""
    private var openconnect = ""

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UOVPN_REAL_OPENCONNECT"] == "1",
                          "set UOVPN_REAL_OPENCONNECT=1 to run against the real openconnect")
        openconnect = try XCTUnwrap(ProcessInfo.processInfo.environment["UOVPN_OPENCONNECT_PATH"]
            ?? OpenConnect.locate())
        dir = try makeTempDir(self)
        func sh(_ command: String) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", command, "sh", dir]
            let out = Pipe()
            p.standardOutput = out
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try sh(#"openssl req -x509 -newkey rsa:2048 -nodes -keyout "$1/key.pem" -out "$1/cert.pem" -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null"#)
        pin = "pin-sha256:" + (try sh(#"openssl x509 -in "$1/cert.pem" -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64"#))
        let source = dir + "/server.py"
        try Self.serverSource.write(toFile: source, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", source, dir + "/cert.pem", dir + "/key.pem"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        server = p
        var line = Data()
        while !line.contains(0x0A) {
            let chunk = out.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw XCTSkip("fake server did not start") }
            line.append(chunk)
        }
        port = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func tearDown() {
        server?.terminate()
    }

    private func driver(pinned: Bool = true) -> AuthDriver {
        AuthDriver(executable: openconnect, server: "https://localhost:\(port)/students",
                   extraArguments: pinned ? ["--servercert", pin] : [])
    }

    func testWrongPassword() async {
        do {
            _ = try await driver().run(username: "placeholder-user", password: "wrong") { _ in }
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AuthError, .wrongCredentials)
        }
    }

    func testWrongCode() async {
        let d = driver()
        do {
            _ = try await d.run(username: "placeholder-user", password: "right-pass") { _ in d.submit("000000") }
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AuthError, .challengeRejected)
        }
    }

    func testCancel() async {
        let d = driver()
        do {
            _ = try await d.run(username: "placeholder-user", password: "right-pass") { _ in d.cancel() }
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AuthError, .cancelled)
        }
    }

    func testUntrustedCertificate() async {
        do {
            _ = try await driver(pinned: false).run(username: "placeholder-user", password: "right-pass") { _ in
                XCTFail("must not get as far as a challenge")
            }
            XCTFail()
        } catch {
            XCTAssertEqual(error as? AuthError, .certificateUntrusted)
        }
    }

    func testAuthenticateThenTunnelThenDisconnect() async throws {
        let d = driver()
        let challenges = Box<[Challenge]>([])
        let auth = try await d.run(username: "placeholder-user", password: "right-pass") { challenge in
            challenges.mutate { $0.append(challenge) }
            d.submit("123456")
        }
        XCTAssertEqual(challenges.value, [Challenge(message: "Enter Your Microsoft verification code",
                                                    label: "Response:", isSecret: false)])
        XCTAssertTrue(auth.cookie.contains("webvpn=FAKE@COOKIE@123"))

        let script = RootScript(
            runDirectory: dir + "/run", allowedExecutables: [openconnect],
            runningCheck: ["/usr/bin/false"], allowedDomain: "localhost",
            extraArguments: ["--no-dtls", "--script-tun", "--script", "exec /bin/sleep 5"],
            openTimeout: 10, killAfter: 10)
        let handle = try await TunnelLauncher(script: script, privileged: false)
            .prepare(openconnect: openconnect, prompt: "unused")
        defer { handle.stop() }
        try handle.start(auth)

        var status: TunnelLogStatus { TunnelLogParser.parse(handle.readLog()) }
        try await waitUntil("configured + expiry") { status.isConfigured && status.expiry != nil }
        XCTAssertEqual(status.address, "192.0.2.10")
        XCTAssertEqual(try XCTUnwrap(status.expiry).timeIntervalSinceNow, 36000, accuracy: 120)

        handle.stop()
        try await waitUntil("exit marker") { status.exitStatus != nil }
        XCTAssertEqual(status.exitStatus, "0")
        XCTAssertTrue(handle.readLog().contains("User cancelled (SIGINT/SIGTERM)"))
        XCTAssertFalse(handle.readLog().contains("FAKE@COOKIE"))
    }

    static let serverSource = #"""
    import http.server, ssl, sys
    MAIN = '''<?xml version="1.0" encoding="UTF-8"?>
    <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
    <auth id="main">{err}<message>Please enter your username and password.</message>
    <form method="post" action="/students">
    <input type="text" name="username" label="Username:" />
    <input type="password" name="password" label="Password:" />
    </form></auth></config-auth>'''
    MFA = '''<?xml version="1.0" encoding="UTF-8"?>
    <config-auth client="vpn" type="auth-request" aggregate-auth-version="2">
    <auth id="challenge"><message>Enter Your Microsoft verification code</message>
    <form method="post" action="/students">
    <input type="password" name="answer" label="Response:" />
    </form></auth></config-auth>'''
    OK = '''<?xml version="1.0" encoding="UTF-8"?>
    <config-auth client="vpn" type="complete" aggregate-auth-version="2">
    <session-token>FAKE@COOKIE@123</session-token>
    <auth id="success"><message>ok</message></auth></config-auth>'''
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *a): pass
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get('content-length') or 0)).decode()
            if '<password>right-pass</password>' in body: out = MFA
            elif '<password>123456</password>' in body: out = OK
            elif '<password>' in body: out = MAIN.format(err='<error id="13">Login failed.</error>')
            else: out = MAIN.format(err='')
            b = out.encode()
            self.send_response(200)
            self.send_header('Content-Type', 'text/xml; charset=utf-8')
            self.send_header('Content-Length', str(len(b)))
            self.end_headers(); self.wfile.write(b)
        def do_CONNECT(self):
            if 'FAKE@COOKIE@123' not in (self.headers.get('cookie') or ''):
                self.wfile.write(b'HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n'); return
            self.wfile.write(b'HTTP/1.1 200 OK\r\nX-CSTP-Version: 1\r\nX-CSTP-Address: 192.0.2.10\r\nX-CSTP-Netmask: 255.255.255.0\r\nX-CSTP-MTU: 1400\r\nX-CSTP-Session-Timeout: 36000\r\nX-CSTP-DPD: 30\r\nX-CSTP-Keepalive: 30\r\n\r\n')
            self.wfile.flush()
            try:
                while self.connection.recv(4096): pass
            except Exception: pass
            self.close_connection = True
    s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[1], sys.argv[2])
    s.socket = c.wrap_socket(s.socket, server_side=True)
    print(s.server_port, flush=True)
    s.serve_forever()
    """#
}
