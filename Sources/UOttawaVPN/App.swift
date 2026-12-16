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

    // The UI lives in a status item popover (see StatusItemController). This empty scene
    // only exists so SwiftUI sets up the app and its Edit menu (copy and paste in fields).
    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let notifier = SystemNotifier()
    private var statusItem: StatusItemController?

    lazy var controller: ConnectionController = ConnectionController(dependencies: .init(
        locateOpenConnect: { OpenConnect.locate() },
        processes: SystemProcessLister(),
        credentials: KeychainStore(),
        makeAuthenticator: { openconnect, server in AuthDriver(executable: openconnect, server: server.url) },
        launcher: TunnelLauncher(sudoPath: "/usr/bin/sudo"),
        notifier: notifier,
        adminPrompt: { String(localized: "uOttawa VPN needs an administrator password to set up the VPN tunnel.") },
        unlockReason: { String(localized: "use your saved uOttawa VPN login") }
    ))

    func applicationDidFinishLaunching(_ notification: Notification) {
        notifier.start()
        let controller = self.controller
        statusItem = StatusItemController(content: PanelView(controller: controller),
                                          state: { controller.state })
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
        notifier.cancelExpiryWarning()
    }
}
