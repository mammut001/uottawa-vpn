import AppKit
import SwiftUI
import VPNCore

@main
enum Main {
    static func main() {
        #if DEBUG
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            let directory = CommandLine.arguments[i + 1]
            MainActor.assumeIsolated { Snapshots.render(to: directory) }
            return
        }
        #endif
        UOttawaVPNApp.main()
    }
}

struct UOttawaVPNApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            PanelView(controller: delegate.controller)
        } label: {
            MenuBarIcon(state: delegate.controller.state)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarIcon: View {
    let state: ConnectionState

    var body: some View {
        switch state {
        case .connected:
            Image(systemName: "checkmark.shield.fill").accessibilityLabel(Text("Connected"))
        case .connecting, .challenge, .disconnecting:
            Image(systemName: "shield.lefthalf.filled").accessibilityLabel(Text("Connecting"))
        case .disconnected, .failed:
            Image(systemName: "shield").accessibilityLabel(Text("Disconnected"))
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let notifier = SystemNotifier()

    lazy var controller: ConnectionController = ConnectionController(dependencies: .init(
        locateOpenConnect: { OpenConnect.locate() },
        processes: SystemProcessLister(),
        credentials: KeychainStore(),
        makeAuthenticator: { openconnect, server in AuthDriver(executable: openconnect, server: server.url) },
        launcher: TunnelLauncher(),
        notifier: notifier,
        adminPrompt: { String(localized: "uOttawa VPN needs an administrator password to set up the VPN tunnel.") },
        unlockReason: { String(localized: "use your saved uOttawa VPN login") }
    ))

    func applicationDidFinishLaunching(_ notification: Notification) {
        notifier.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
        notifier.cancelExpiryWarning()
    }
}
