import XCTest
@testable import VPNCore

final class AuthOutputParserTests: XCTestCase {
    func testRealShape() {
        let out = """
        COOKIE='openconnect_strapkey=AAAA+b/c==; webvpn=FAKE@COOKIE@123'
        HOST='192.0.2.1'
        CONNECT_URL='https://vpn.example.test/'
        FINGERPRINT='pin-sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
        RESOLVE='vpn.example.test:192.0.2.1'

        """
        XCTAssertEqual(AuthOutputParser.parse(out), AuthResult(
            cookie: "openconnect_strapkey=AAAA+b/c==; webvpn=FAKE@COOKIE@123",
            connectURL: "https://vpn.example.test/",
            fingerprint: "pin-sha256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            resolve: "vpn.example.test:192.0.2.1"))
    }

    func testEmptyResolve() {
        let out = "COOKIE='c'\nHOST='192.0.2.1'\nCONNECT_URL='https://192.0.2.1/'\nFINGERPRINT='pin-sha256:x'\nRESOLVE=\n"
        XCTAssertEqual(AuthOutputParser.parse(out)?.resolve, "")
    }

    func testFallsBackToHost() {
        let out = "COOKIE='c'\nHOST='vpn.example.test'\nFINGERPRINT='pin-sha256:x'\n"
        XCTAssertEqual(AuthOutputParser.parse(out)?.connectURL, "https://vpn.example.test/")
    }

    func testQuotesInValue() {
        let raw = "COOKIE='a'b'\nCONNECT_URL='https://h/'\nFINGERPRINT='f'\n"
        XCTAssertEqual(AuthOutputParser.parse(raw)?.cookie, "a'b")
        let escaped = "COOKIE='a'\\''b'\nCONNECT_URL='https://h/'\nFINGERPRINT='f'\n"
        XCTAssertEqual(AuthOutputParser.parse(escaped)?.cookie, "a'b")
    }

    func testRejectsIncompleteOrAmbiguousOutput() {
        XCTAssertNil(AuthOutputParser.parse(""))
        XCTAssertNil(AuthOutputParser.parse("COOKIE='c'\nCONNECT_URL='https://h/'\n"))
        XCTAssertNil(AuthOutputParser.parse("COOKIE=''\nCONNECT_URL='https://h/'\nFINGERPRINT='f'\n"))
        XCTAssertNil(AuthOutputParser.parse("COOKIE='c'\nCOOKIE='d'\nCONNECT_URL='https://h/'\nFINGERPRINT='f'\n"))
        XCTAssertNil(AuthOutputParser.parse("COOKIE='c\u{1}d'\nCONNECT_URL='https://h/'\nFINGERPRINT='f'\n"))
    }

    func testDescriptionHidesCookie() {
        let r = AuthResult(cookie: "topsecret", connectURL: "u", fingerprint: "f", resolve: "")
        XCTAssertFalse("\(r)".contains("topsecret"))
        XCTAssertFalse(String(reflecting: r).contains("topsecret"))
    }
}

final class TunnelLogParserTests: XCTestCase {
    private func utc(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date {
        var c = DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)
        c.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: c)!
    }

    func testExpiryEST() {
        XCTAssertEqual(TunnelLogParser.parseExpiry("Wed, 16 Dec 2026 10:40:11 EST"), utc(2026, 12, 16, 15, 40, 11))
    }

    func testExpiryEDT() {
        XCTAssertEqual(TunnelLogParser.parseExpiry("Thu, 16 Jul 2026 10:40:11 EDT"), utc(2026, 7, 16, 14, 40, 11))
    }

    func testExpiryUTC() {
        XCTAssertEqual(TunnelLogParser.parseExpiry("Wed, 16 Dec 2026 15:40:11 UTC"), utc(2026, 12, 16, 15, 40, 11))
    }

    func testExpiryUnknownZoneUsesFallback() {
        XCTAssertEqual(TunnelLogParser.parseExpiry("Wed, 16 Dec 2026 16:40:11 XYZ", fallback: TimeZone(secondsFromGMT: 3600)!),
                       utc(2026, 12, 16, 15, 40, 11))
    }

    func testExpiryGarbage() {
        XCTAssertNil(TunnelLogParser.parseExpiry("soon"))
        XCTAssertNil(TunnelLogParser.parseExpiry(""))
    }

    func testFullLog() {
        let s = TunnelLogParser.parse("""
        __UOVPN_PID__ 4242
        Got CONNECT response: HTTP/1.1 200 OK
        CSTP connected. DPD 30, Keepalive 30
        Configured as 192.0.2.10, with SSL connected and DTLS connected
        Session authentication will expire at Wed, 16 Dec 2026 15:40:11 UTC

        """)
        XCTAssertEqual(s.pid, 4242)
        XCTAssertEqual(s.address, "192.0.2.10")
        XCTAssertEqual(s.expiry, utc(2026, 12, 16, 15, 40, 11))
        XCTAssertNil(s.exitStatus)
    }

    func testDualStackAddress() {
        let s = TunnelLogParser.parse("Configured as 192.0.2.10 + 2001:db8::10/64, with SSL connected and DTLS connected\n")
        XCTAssertEqual(s.address, "192.0.2.10")
    }

    func testExitAndError() {
        let s = TunnelLogParser.parse("__UOVPN_ERROR__ invalid connect URL\n__UOVPN_EXIT__ 1\n")
        XCTAssertEqual(s.error, "invalid connect URL")
        XCTAssertEqual(s.exitStatus, "1")
    }

    func testIgnoresUnfinishedLine() {
        XCTAssertNil(TunnelLogParser.parse("Configured as 192.0.2.1").address)
        XCTAssertNil(TunnelLogParser.parse("__UOVPN_PID__ 42").pid)
    }
}

final class LogSanitizerTests: XCTestCase {
    func testRemovesSecretsAndCookies() {
        let text = """
        user someuser logged in with hunter22
        COOKIE='openconnect_strapkey=abc; webvpn=xyz'
        Set-Cookie: webvpn=deadbeef; secure
        webvpnc=1234
        <session-token>abcd1234</session-token>
        openconnect_strapkey=MHcCAQ==
        """
        let out = LogSanitizer.sanitize(text, secrets: ["hunter22", "someuser"])
        for leaked in ["someuser", "hunter22", "deadbeef", "xyz", "1234", "MHcCAQ"] {
            XCTAssertFalse(out.contains(leaked), "leaked \(leaked) in:\n\(out)")
        }
    }

    func testLeavesOrdinaryLinesAlone() {
        let text = "Configured as 192.0.2.10, with SSL connected and DTLS connected"
        XCTAssertEqual(LogSanitizer.sanitize(text), text)
    }
}
