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
        // Plain AppKit: the whole UI is a status item popover, and a SwiftUI `App` would
        // insist on a scene (an empty Settings window that macOS is happy to open).
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.mainMenu = editMenu()
            withExtendedLifetime(delegate) { app.run() }
        }
    }

    /// Never visible, but copy and paste in the text fields go through it.
    @MainActor private static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem()
        item.submenu = edit
        let main = NSMenu()
        main.addItem(item)
        return main
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let notifier = SystemNotifier()
    private var statusItem: StatusItemController?

    lazy var controller: ConnectionController = {
        var dependencies = ConnectionController.Dependencies(
        locateOpenConnect: { OpenConnect.locate() },
        processes: SystemProcessLister(),
        credentials: KeychainStore(),
        makeAuthenticator: { openconnect, server in AuthDriver(executable: openconnect, server: server.url) },
        launcher: TunnelLauncher(sudoPath: "/usr/bin/sudo"),
        notifier: notifier,
        adminPrompt: { String(localized: "uOttawa VPN needs an administrator password to set up the VPN tunnel.") }
        )
        dependencies.lookUpPublicIP = { await PublicIP.lookup() }
        return ConnectionController(dependencies: dependencies)
    }()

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
