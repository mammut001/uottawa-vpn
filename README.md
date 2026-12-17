<p align="center"><img src="docs/icon.png" width="128" alt=""></p>

<h1 align="center">uOttawa VPN (unofficial)</h1>

<p align="center">Connect to the University of Ottawa VPN from the macOS menu bar. No Cisco AnyConnect needed.</p>

<p align="center">
<img src="docs/mfa.png" width="280" alt="Entering the Microsoft verification code">
<img src="docs/connected.png" width="280" alt="Connected, showing the public IP">
</p>

> [!IMPORTANT]
> This is a student project. It is **not made by, affiliated with, or endorsed by the University of Ottawa**.
> The uOttawa name and the Tabaret Hall mark belong to the University of Ottawa. For official support, use
> [the university's VPN instructions](https://www.uottawa.ca/about-us/information-technology/services/internet/vpn).

[English](#install) · [中文](#中文)

## Install

Requires macOS 14+. Nothing else to install: OpenConnect is built in.

1. Download `uOttawa-VPN.zip` from the [latest release](https://github.com/mammut001/uottawa-vpn/releases/latest),
   unzip it and move **uOttawa VPN** to Applications. It is signed and notarized.
2. Open it and click the shield in the menu bar.

Connecting: enter your uoAccess login (only once if you save it to the Keychain), click Connect, approve with
your Mac password, then type the Microsoft verification code. The interface is in English, French and Simplified Chinese.

### Optional: approve with Touch ID

The app uses Touch ID instead of the Mac password if Touch ID is enabled for `sudo`:

```sh
echo 'auth       sufficient     pam_tid.so' | sudo tee /etc/pam.d/sudo_local
```

This is a system-wide setting: **every** `sudo` on your Mac will then accept your fingerprint.
Undo it with `sudo rm /etc/pam.d/sudo_local`. (If that file already exists, add the line to it instead.)

## What it does with your data

- Your uoAccess password goes to `uovpn.uottawa.ca` through OpenConnect. It is stored only if you tick
  "Remember", as an item in your login Keychain, which the app reads after you have approved a connection.
- After connecting, the app makes one request to `https://api.ipify.org` to show your public IP.
- No analytics, no other servers.

## Known limitations

- The tunnel needs root, so each connection asks for your approval. Before running anything as root, the app
  copies its built-in `openconnect` and `vpnc-script` to a root-owned directory and checks the copies (code
  signature and SHA-256). A build from source without the built-in copy falls back to Homebrew's `openconnect`,
  which your user can modify.
- Developed and tested on Apple Silicon. The Intel build is included but has not been tested.
- Only the **graduate student** endpoint has been tested. The employee endpoint is untested.
- All traffic goes through the university while connected.

## Build from source

```sh
scripts/build-openconnect.sh   # once: compiles OpenConnect + OpenSSL from checksummed sources
scripts/build-app.sh
open "dist/uOttawa VPN.app"
```

OpenConnect is bundled only when the app is signed with a Developer ID. Without one, `brew install openconnect`
and the app will use that. Tests: `swift test`.

---

## 中文

在 macOS 菜单栏里连渥太华大学的 VPN，不用装 Cisco AnyConnect。

**这是学生个人项目，与渥太华大学无任何隶属或背书关系。** uOttawa 名称和 Tabaret Hall 标志归渥太华大学所有。

### 安装

需要 macOS 14+。不用装别的，OpenConnect 已经内置。

1. 从 [最新 Release](https://github.com/mammut001/uottawa-vpn/releases/latest) 下载 `uOttawa-VPN.zip`，
   解压后把 **uOttawa VPN** 拖进「应用程序」。已签名并经过 Apple 公证。
2. 打开，点菜单栏里的盾牌。

连接时：输 uoAccess 账号（存进钥匙串的话只输一次）、点连接、输 Mac 密码授权、输 Microsoft 验证码。

想用指纹代替 Mac 密码，给 `sudo` 开 Touch ID 即可（命令见上面英文部分）。注意这是全局设置，你所有的 `sudo` 都会接受指纹。

### 你的数据

- uoAccess 密码只经 OpenConnect 发给 `uovpn.uottawa.ca`。只有勾了「存入钥匙串」才会保存，且在你授权一次连接之后 app 才会读它。
- 连上后请求一次 `https://api.ipify.org`，用来显示出口 IP。
- 没有统计，不连其他服务器。

### 已知限制

- 建隧道需要 root，所以每次连接都要你授权一次。以 root 运行之前，app 会先把内置的 `openconnect` 和 `vpnc-script`
  复制到只有 root 能改的目录，并校验副本（代码签名和 SHA-256）。自己从源码编、没有内置时会退回用 Homebrew 的 `openconnect`，
  那一份你的用户可以改。
- 在 Apple Silicon 上开发和测试。Intel 版本已包含，但没有实测过。
- 只测试过**研究生**入口，教职员工入口未测试。
- 连接期间所有流量都经过学校网络。

## License

MIT for the code in this repository. The university's name and marks are not covered by it.

Release builds include [OpenConnect](https://www.infradead.org/openconnect/) 9.21 (LGPL-2.1) statically linked with
[OpenSSL](https://www.openssl.org/) 3.5 (Apache-2.0), built by `scripts/build-openconnect.sh`, and
[vpnc-script](https://gitlab.com/openconnect/vpnc-scripts) (GPL-2.0-or-later). License texts are in
[`Resources/licenses`](Resources/licenses).
