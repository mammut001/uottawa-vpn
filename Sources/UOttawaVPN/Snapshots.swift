#if DEBUG
import AppKit
import SwiftUI
import VPNCore

/// Debug-only: `UOttawaVPN --snapshot <dir>` renders every panel state to PNG and exits.
/// Touches neither the Keychain nor openconnect.
@MainActor
enum Snapshots {
    static func render(to directory: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let challenge = Challenge(message: "Enter Your Microsoft verification code", label: "Response:", isSecret: false)
        let connected = ConnectedInfo(since: Date().addingTimeInterval(-3725), address: "192.0.2.10",
                                      expiry: Date().addingTimeInterval(9 * 3600 + 125),
                                      publicIP: .known("203.0.113.25"))
        let cases: [(String, ConnectionState, String?, Bool)] = [
            ("01-form", .disconnected, nil, true),
            ("02-saved", .disconnected, "placeholder-user", true),
            ("03-install", .disconnected, nil, false),
            ("04-signing-in", .connecting(.authenticating), nil, true),
            ("05-authorizing", .connecting(.authorizing), nil, true),
            ("06-mfa", .challenge(challenge), nil, true),
            ("07-connected", .connected(connected), nil, true),
            ("08-disconnecting", .disconnecting, nil, true),
            ("09-error", .failed(.alreadyRunning, log: ""), nil, true),
            ("10-error-log", .failed(.auth(.wrongCredentials), log: "Login failed."), nil, true),
        ]
        for (name, state, user, installed) in cases {
            let host = NSHostingView(rootView:
                PanelContent(state: state, savedUsername: user, installed: installed, actions: PanelActions())
                    .background(Color(nsColor: .windowBackgroundColor)))
            host.frame.size = host.fittingSize
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }
}
#endif
