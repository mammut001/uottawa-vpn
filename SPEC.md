# uOttawa VPN (unofficial) — v1 spec

A tiny SwiftUI menu bar app for macOS that connects to the University of Ottawa
AnyConnect VPN through [OpenConnect](https://www.infradead.org/openconnect/).
Not affiliated with the University of Ottawa. The app icon uses the university's Tabaret Hall
mark (added for the public release at the author's decision) and the app is labelled unofficial.

## UI

Menu bar only (`MenuBarExtra`, window style, `LSUIElement`). One ~280pt panel, four states:

1. **Disconnected**: segmented `Graduate student | Employee`, username, password,
   "Remember in Keychain (Touch ID)" checkbox, Connect. If a credential is saved:
   show the username and a single "Connect with Touch ID" button, plus "Forget".
2. **MFA**: show the server's own prompt text, one input field, Continue, Cancel.
3. **Connected**: elapsed time, VPN IP, time until session expiry, Disconnect.
4. **Error**: one readable sentence, Retry, and a collapsible sanitized log.

Menu bar icon distinguishes disconnected / connecting / connected.
UI languages: 简体中文, English, Français (follows the system language).

## Connection

- Servers: `uovpn.uottawa.ca/students` (tested), `uovpn.uottawa.ca/uottawa` (untested).
- Step 1, **as the user**: `openconnect --protocol=anyconnect --authenticate <server>`,
  driven interactively (username, password, then whatever challenge the server sends).
- Step 2, **as root**, through one macOS administrator prompt: start openconnect with
  `--cookie-on-stdin` and the pinned `--servercert` / `--resolve` from step 1.
- **Disconnect needs no second password prompt**, and must restore routes and DNS
  (SIGINT/SIGTERM to openconnect so vpnc-script runs its disconnect phase).
- If the app quits or crashes, the tunnel must not be left orphaned with no way to stop it.
- If openconnect is already running (e.g. started from a terminal), say so and
  do not start a second tunnel or kill the existing one.

Observed server flow (students), from a real session:

```
Please enter your username and password.
Username:<user>
Password:
POST https://uovpn.uottawa.ca/students
Enter Your Microsoft verification code
Response:
POST https://uovpn.uottawa.ca/students
Got CONNECT response: HTTP/1.1 200 OK
Configured as 10.2.x.x, with SSL connected and DTLS connected
Session authentication will expire at Wed, 16 Dec 2026 10:40:11 EST
```

## Credentials

- Nothing is stored unless "Remember" is checked. Then: one generic-password item in the
  login Keychain owned by this app; reading it is gated by `LAContext`
  (`.deviceOwnerAuthentication`: Touch ID, falling back to the Mac password).
- Save only after authentication succeeded. "Forget" deletes the item.
- Passwords, MFA codes and the session cookie never appear in argv, environment
  variables, logs, or `UserDefaults`.

## Notifications

- 15 minutes before session expiry.
- When the tunnel drops unexpectedly. No auto-reconnect.

## Out of scope for v1

Bundling openconnect (v1 uses `/opt/homebrew/bin/openconnect` or `/usr/local/bin/openconnect`
and shows install instructions if missing), split tunneling, other schools,
launch at login, auto-update, notarized release.

## Known v1 limitation

Homebrew's `openconnect` and `vpnc-script` are user-writable and step 2 runs them as root.
Same exposure as running `sudo openconnect` by hand. To be closed when openconnect is
bundled with a privileged helper. Document it in the README.
