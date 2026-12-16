import AppKit
import SwiftUI
import VPNCore

struct PanelView: View {
    let controller: ConnectionController

    var body: some View {
        PanelContent(
            state: controller.state,
            savedUsername: controller.savedUsername,
            installed: controller.openConnectInstalled,
            actions: PanelActions(
                connect: { controller.connect(server: $0, username: $1, password: $2, remember: $3) },
                connectSaved: { controller.connectWithSavedCredential() },
                forget: { controller.forgetCredential() },
                submit: { controller.submitChallenge($0) },
                cancel: { controller.cancel() },
                disconnect: { controller.disconnect() },
                retry: { controller.dismissError() },
                refresh: { controller.refresh() }
            )
        )
        .onAppear { controller.refresh() }
    }
}

struct PanelActions {
    var connect: (VPNServer, String, String, Bool) -> Void = { _, _, _, _ in }
    var connectSaved: () -> Void = {}
    var forget: () -> Void = {}
    var submit: (String) -> Void = { _ in }
    var cancel: () -> Void = {}
    var disconnect: () -> Void = {}
    var retry: () -> Void = {}
    var refresh: () -> Void = {}
}

/// Pure view of a `ConnectionState`; knows nothing about processes or the Keychain.
struct PanelContent: View {
    let state: ConnectionState
    let savedUsername: String?
    let installed: Bool
    let actions: PanelActions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "uOttawa VPN").font(.headline)

            switch state {
            case .disconnected:
                if !installed {
                    InstallView(refresh: actions.refresh)
                } else if let savedUsername {
                    SavedLoginView(username: savedUsername, actions: actions)
                } else {
                    LoginForm(actions: actions)
                }
            case .connecting(let step):
                ConnectingView(step: step, cancel: actions.cancel)
            case .challenge(let challenge):
                ChallengeView(challenge: challenge, actions: actions)
                    .id(challenge.message + challenge.label)
            case .connected(let info):
                ConnectedView(info: info, disconnect: actions.disconnect)
            case .disconnecting:
                BusyRow(text: "Disconnecting…")
            case .failed(let failure, let log):
                FailureView(failure: failure, log: log, retry: actions.retry)
            }

            Divider()
            HStack {
                Text("Unofficial").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}

private struct BusyRow: View {
    let text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct WideButton: View {
    let title: LocalizedStringKey
    var prominent = false
    let action: () -> Void

    var body: some View {
        let button = Button(action: action) {
            Text(title).frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        if prominent {
            button.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

private struct InstallView: View {
    let refresh: () -> Void
    private let command = "brew install openconnect"

    var body: some View {
        Text("OpenConnect is not installed. Run this in Terminal, then check again:")
            .fixedSize(horizontal: false, vertical: true)
        HStack {
            Text(verbatim: command)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
            Spacer()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
            .controlSize(.small)
        }
        WideButton(title: "Check again", prominent: true, action: refresh)
    }
}

private struct LoginForm: View {
    let actions: PanelActions
    @AppStorage("server") private var server: VPNServer = .students
    @State private var username = ""
    @State private var password = ""
    @State private var remember = false

    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespaces) }
    private var canConnect: Bool { !trimmedUsername.isEmpty && !password.isEmpty }

    var body: some View {
        Picker(selection: $server) {
            Text("Graduate student").tag(VPNServer.students)
            Text("Employee").tag(VPNServer.employees)
        } label: {
            EmptyView()
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: .infinity)

        TextField("Username", text: $username)
            .textFieldStyle(.roundedBorder)
            .textContentType(.username)
            .autocorrectionDisabled()
        SecureField("Password", text: $password)
            .textFieldStyle(.roundedBorder)
        Toggle("Remember in Keychain", isOn: $remember)
            .toggleStyle(.checkbox)
        WideButton(title: "Connect", prominent: true) {
            let secret = password
            password = ""
            actions.connect(server, trimmedUsername, secret, remember)
        }
        .disabled(!canConnect)
    }
}

private struct SavedLoginView: View {
    let username: String
    let actions: PanelActions

    var body: some View {
        Label {
            Text(verbatim: username).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: "person.crop.circle")
        }
        WideButton(title: TunnelLauncher.isTouchIDEnabledForSudo() ? "Connect with Touch ID" : "Connect",
                   prominent: true, action: actions.connectSaved)
        HStack {
            Spacer()
            Button("Forget", action: actions.forget)
                .buttonStyle(.link)
            Spacer()
        }
    }
}

private struct ConnectingView: View {
    let step: ConnectingStep
    let cancel: () -> Void

    var body: some View {
        switch step {
        case .unlocking: BusyRow(text: "Unlocking…")
        case .authenticating: BusyRow(text: "Signing in…")
        case .authorizing: BusyRow(text: "Waiting for administrator approval…")
        case .startingTunnel: BusyRow(text: "Starting the tunnel…")
        }
        // The system's password dialog has its own Cancel button.
        if step != .authorizing {
            WideButton(title: "Cancel", action: cancel)
        }
    }
}

private struct ChallengeView: View {
    let challenge: Challenge
    let actions: PanelActions
    @State private var answer = ""
    @FocusState private var focused: Bool

    private var isMicrosoftCode: Bool {
        !challenge.isSecret && challenge.message.localizedCaseInsensitiveContains("Microsoft verification code")
    }

    var body: some View {
        if isMicrosoftCode {
            VStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 30))
                    .foregroundStyle(.tint)
                Text("Microsoft verification code")
                    .font(.headline)
                Text("Enter the code from Microsoft Authenticator.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)

            TextField(text: $answer, prompt: Text(verbatim: "000000")) { Text("Microsoft verification code") }
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(.system(size: 26, weight: .medium, design: .monospaced))
                .multilineTextAlignment(.center)
                .textContentType(.oneTimeCode)
                .autocorrectionDisabled()
                .focused($focused)
                .onAppear { focused = true }
                .padding(.vertical, 8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(focused ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: focused ? 2 : 1))
        } else {
            // Any other server prompt: show it as the server wrote it.
            if !challenge.message.isEmpty {
                Text(verbatim: challenge.message)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Group {
                if challenge.isSecret {
                    SecureField(text: $answer, prompt: Text(verbatim: challenge.label)) { Text(verbatim: challenge.label) }
                } else {
                    TextField(text: $answer, prompt: Text(verbatim: challenge.label)) { Text(verbatim: challenge.label) }
                        .autocorrectionDisabled()
                }
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .onAppear { focused = true }
        }
        HStack {
            WideButton(title: "Cancel", action: actions.cancel)
            WideButton(title: "Continue", prominent: true) {
                let value = answer
                answer = ""
                actions.submit(value)
            }
            .disabled(answer.isEmpty)
        }
    }
}

private struct ConnectedView: View {
    let info: ConnectedInfo
    let disconnect: () -> Void

    var body: some View {
        Label("Connected", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
        TimelineView(.periodic(from: info.since, by: 1)) { context in
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                row("Time connected", Self.clock(context.date.timeIntervalSince(info.since)))
                row("Public IP", Self.text(for: info.publicIP))
                row("Internal IP", info.address)
                if let expiry = info.expiry {
                    let left = expiry.timeIntervalSince(context.date)
                    row("Session expires in", left > 0 ? Self.clock(left) : "0:00:00")
                }
            }
        }
        WideButton(title: "Disconnect", action: disconnect)
    }

    private func row(_ title: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value)
                .monospacedDigit()
                .textSelection(.enabled)
                .gridColumnAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    static func text(for status: PublicIPStatus) -> String {
        switch status {
        case .checking: return "…"
        case .known(let address): return address
        case .unavailable: return "—"
        }
    }

    static func clock(_ interval: TimeInterval) -> String {
        let s = max(0, Int(interval))
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

private struct FailureView: View {
    let failure: Failure
    let log: String
    let retry: () -> Void
    @State private var showLog = false

    var body: some View {
        Label {
            Text(failure.message).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        WideButton(title: "Retry", prominent: true, action: retry)
        if !log.isEmpty {
            DisclosureGroup("Log", isExpanded: $showLog) {
                ScrollView {
                    Text(verbatim: log)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 140)
            }
        }
    }
}

extension Failure {
    var message: String {
        switch self {
        case .notInstalled:
            return String(localized: "OpenConnect is not installed. Run “brew install openconnect” in Terminal.")
        case .alreadyRunning:
            return String(localized: "OpenConnect is already running on this Mac (for example from Terminal). Disconnect it there first.")
        case .auth(.wrongCredentials):
            return String(localized: "The server did not accept this username or password.")
        case .auth(.challengeRejected):
            return String(localized: "The server did not accept the verification response.")
        case .auth(.certificateUntrusted):
            return String(localized: "The server’s certificate could not be verified, so the sign-in was stopped.")
        case .auth(.network):
            return String(localized: "Could not reach the VPN server. Check your internet connection.")
        case .auth(.timeout):
            return String(localized: "Signing in took too long. Please try again.")
        case .auth(.cancelled):
            return String(localized: "Sign-in was cancelled.")
        case .auth(.failed):
            return String(localized: "Sign-in failed. The log may say why.")
        case .authorizationCancelled:
            return String(localized: "Administrator approval is needed to set up the VPN connection.")
        case .keychain:
            return String(localized: "The saved login could not be read or changed in the Keychain.")
        case .launch:
            return String(localized: "The VPN could not be started. The log may say why.")
        case .tunnelFailed:
            return String(localized: "The VPN tunnel could not be established. The log may say why.")
        case .connectTimeout:
            return String(localized: "The VPN tunnel did not come up in time.")
        case .dropped:
            return String(localized: "The VPN connection dropped.")
        case .disconnectTimeout:
            return String(localized: "The VPN did not confirm that it disconnected.")
        }
    }
}
