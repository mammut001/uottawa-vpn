# uOttawa VPN (unofficial)

A small macOS menu bar app that connects to the University of Ottawa AnyConnect VPN
through [OpenConnect](https://www.infradead.org/openconnect/). Sign in, type your
verification code, approve the administrator prompt once. Disconnecting needs no password.

**Not affiliated with or endorsed by the University of Ottawa.**

## Build and run

Requires macOS 14+, Xcode (Swift 5.10+) and OpenConnect:

```sh
brew install openconnect
scripts/build-app.sh
open "dist/uOttawa VPN.app"
```

The script signs with the first Developer ID identity it finds, or ad-hoc otherwise
(`SIGN_IDENTITY=-` forces ad-hoc).

Tests: `swift test`. To also run the installed openconnect, unprivileged, against a
throwaway server on 127.0.0.1: `UOVPN_REAL_OPENCONNECT=1 swift test`.

## Known v1 limitations

- Homebrew's `openconnect` and `vpnc-script` are user-writable, and the app runs them as
  root. This is the same exposure as running `sudo openconnect` by hand: malware running as
  your user could replace them and gain root the next time you connect. This is to be closed
  by bundling openconnect with a privileged helper.
- The Touch ID check is enforced by the app before it reads the Keychain item; the item
  itself does not carry a biometric access control.
- Only the graduate student endpoint has been tested. The employee endpoint is untested.

---

# uOttawa VPN（非官方）

一个 macOS 菜单栏小工具，通过 [OpenConnect](https://www.infradead.org/openconnect/)
连接渥太华大学的 AnyConnect VPN。登录、输入验证码、输一次管理员密码即可；断开时不用再输密码。

**与渥太华大学无任何隶属或背书关系。**

## 构建和运行

需要 macOS 14+、Xcode（Swift 5.10+）和 OpenConnect：

```sh
brew install openconnect
scripts/build-app.sh
open "dist/uOttawa VPN.app"
```

脚本优先用钥匙串里第一个 Developer ID 证书签名，没有则 ad-hoc 签名（`SIGN_IDENTITY=-` 强制 ad-hoc）。

测试：`swift test`。加上 `UOVPN_REAL_OPENCONNECT=1` 会同时用本机 openconnect（无 root）连一个
127.0.0.1 上的临时测试服务器。

## v1 已知限制

- Homebrew 安装的 `openconnect` 和 `vpnc-script` 当前用户可写，而本应用会以 root 运行它们。
  风险和手动执行 `sudo openconnect` 相同：以你身份运行的恶意程序可以替换它们，并在你下次连接时获得 root。
  计划在之后内置 openconnect 并改用特权 helper 来解决。
- Touch ID 验证由应用在读取钥匙串条目前执行，条目本身没有绑定生物识别访问控制。
- 只测试过研究生入口，教职员工入口未测试。

## Network requests

Besides the VPN itself, the app makes one request to https://api.ipify.org after it connects, to show your public IP address.

除了 VPN 本身，app 只在连上之后请求一次 https://api.ipify.org，用来显示出口 IP。
