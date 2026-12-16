import XCTest
@testable import VPNCore

final class AuthStateMachineTests: XCTestCase {
    private var m = AuthStateMachine()

    private func feed(_ text: String) -> AuthStateMachine.Action? {
        m.receive(Data(text.utf8))
        return m.takePrompt()
    }

    private let loginForm = "POST https://vpn.example.test/students\nXML POST enabled\nPlease enter your username and password.\nUsername:"

    func testObservedFlow() {
        XCTAssertEqual(feed(loginForm), .sendUsername)
        XCTAssertEqual(feed("Password:"), .sendPassword)
        XCTAssertEqual(
            feed("\nPOST https://vpn.example.test/students\nEnter Your Microsoft verification code\nResponse:"),
            .ask(Challenge(message: "Enter Your Microsoft verification code", label: "Response:", isSecret: false)))
    }

    func testWrongPassword() {
        XCTAssertEqual(feed(loginForm), .sendUsername)
        XCTAssertEqual(feed("Password:"), .sendPassword)
        XCTAssertEqual(feed("\nPOST https://vpn.example.test/students\nLogin failed.\nPlease enter your username and password.\nUsername:"),
                       .fail(.wrongCredentials))
    }

    func testRejectedChallenge() {
        _ = feed(loginForm)
        _ = feed("Password:")
        _ = feed("\nEnter Your Microsoft verification code\nResponse:")
        XCTAssertEqual(feed("\nLogin failed.\nPlease enter your username and password.\nUsername:"),
                       .fail(.challengeRejected))
    }

    func testChallengeCanRepeat() {
        _ = feed(loginForm)
        _ = feed("Password:")
        _ = feed("\nEnter Your Microsoft verification code\nResponse:")
        XCTAssertEqual(feed("\nThat code was not right.\nResponse:"),
                       .ask(Challenge(message: "That code was not right.", label: "Response:", isSecret: false)))
    }

    func testStoredPasswordIsNeverSentTwice() {
        _ = feed(loginForm)
        XCTAssertEqual(feed("Password:"), .sendPassword)
        XCTAssertEqual(feed("\nSecond factor\nPassword:"),
                       .ask(Challenge(message: "Second factor", label: "Password:", isSecret: true)))
        XCTAssertEqual(feed("\nPassword:"),
                       .ask(Challenge(message: "", label: "Password:", isSecret: true)))
    }

    func testPasswordLikeChallengeLabelDoesNotGetStoredPassword() {
        _ = feed(loginForm)
        guard case .ask(let challenge)? = feed("One-time password:") else { return XCTFail() }
        XCTAssertTrue(challenge.isSecret)
    }

    func testCertificatePromptIsRefused() {
        let text = """
        Server certificate verify failed: signer not found

        Certificate from VPN server "vpn.example.test" failed verification.
        Reason: signer not found
        Enter 'yes' to accept, 'no' to abort; anything else to view: 
        """
        XCTAssertEqual(feed(text), .fail(.certificateUntrusted))
    }

    func testGroupSelectionGoesToUser() {
        XCTAssertEqual(feed("GROUP: [alpha|beta]:"),
                       .ask(Challenge(message: "", label: "GROUP: [alpha|beta]:", isSecret: false)))
    }

    func testCompleteLinesAreNotPrompts() {
        XCTAssertNil(feed("POST https://vpn.example.test/students\nConnected to 192.0.2.1:443\n"))
        XCTAssertFalse(m.hasPartialLine)
    }

    func testArbitraryChunking() {
        let bytes = Array(loginForm.utf8)
        for byte in bytes { m.receive(Data([byte])) }
        XCTAssertTrue(m.tailLooksLikePrompt)
        XCTAssertEqual(m.takePrompt(), .sendUsername)
    }

    func testMultibyteCharactersSplitAcrossChunks() {
        let text = Array("Entrez le code de vérification\nRéponse:".utf8)
        for byte in text { m.receive(Data([byte])) }
        XCTAssertEqual(m.takePrompt(),
                       .ask(Challenge(message: "Entrez le code de vérification", label: "Réponse:", isSecret: false)))
    }

    func testClassifyNetworkFailure() {
        m.receive(Data("getaddrinfo failed for host 'vpn.example.test': nodename nor servname provided\nFailed to open HTTPS connection to vpn.example.test\n".utf8))
        XCTAssertEqual(m.classifyFailure(), .network)
    }

    func testClassifyCertificateFailure() {
        m.receive(Data("SSL connection failure: Error in the certificate.\nFailed to open HTTPS connection to vpn.example.test\n".utf8))
        XCTAssertEqual(m.classifyFailure(), .certificateUntrusted)
    }

    func testClassifyUnknownFailureUsesLastMeaningfulLine() {
        m.receive(Data("Something unexpected happened\nGot HTTP response: HTTP/1.1 500\n".utf8))
        XCTAssertEqual(m.classifyFailure(), .failed("Something unexpected happened"))
    }
}
