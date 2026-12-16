import AppKit
import SwiftUI
import VPNCore

/// Menu bar icon plus the popover holding the panel.
///
/// Not a `MenuBarExtra`: its window keeps the height of the tallest page shown so far,
/// which leaves transparent bands above and below shorter pages.
@MainActor
final class StatusItemController: NSObject {
    let popover = NSPopover()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let state: () -> ConnectionState
    private var wasChallenged = false

    init<Content: View>(content: Content, state: @escaping () -> ConnectionState) {
        self.state = state
        super.init()
        let host = NSHostingController(rootView: content)
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = false
        item.button?.target = self
        item.button?.action = #selector(toggle)
        observe()
    }

    @objc private func toggle() {
        if popover.isShown { popover.performClose(nil) } else { show() }
    }

    func show() {
        guard let button = item.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func observe() {
        let current = withObservationTracking {
            state()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
        update(for: current)
    }

    private func update(for state: ConnectionState) {
        let (symbol, label): (String, String)
        switch state {
        case .connected:
            (symbol, label) = ("checkmark.shield.fill", String(localized: "Connected"))
        case .connecting, .challenge, .disconnecting:
            (symbol, label) = ("shield.lefthalf.filled", String(localized: "Connecting"))
        case .disconnected, .failed:
            (symbol, label) = ("shield", String(localized: "Disconnected"))
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        item.button?.image = image

        // A code is waiting to be typed: bring the panel up, it may have closed behind Touch ID.
        if case .challenge = state {
            if !wasChallenged { show() }
            wasChallenged = true
        } else {
            wasChallenged = false
        }
    }
}
