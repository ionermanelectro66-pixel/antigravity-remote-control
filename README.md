# Antigravity Remote Control

Control Antigravity (via `agy` ACP) running on your Windows PC from an iPad (iPadOS 17.7.11+) over your local Wi-Fi network, Tailscale MagicDNS (`*.ts.net` TLS), or a Cloudflare Named Tunnel, with zero Apple Developer fee required.

## Architecture Overview

```text
+-----------------------------------+     HTTPS / WSS (TLS) or LAN HTTP/WS     +-------------------------------------+
|   iPadOS 17.7.11+ Flutter Client  | <--------------------------------------> |   Windows PC FastAPI Bridge         |
|   client/                         |   v2 single-use QR -> /v1/pair token     |   bridge/                           |
|   - iOS 16 Dark Mode SplitLayout  |   Per-device Bearer + Sec-WebSocket-Prot |   - FastAPI REST + WebSocket        |
|   - Riverpod state & WS reconnect |                                          |   - ACP stdio JSON-RPC to `agy`     |
|   - QR pairing (mobile_scanner)   |                                          |   - Workspace allowlist + ring buf  |
+-----------------------------------+                                          +-------------------------------------+
```

- **`bridge/` (Windows PC):** A Python 3.11+ FastAPI + Uvicorn gateway (`bridge.main`) that issues v2 single-use time-limited pairing codes (`POST /v1/pair`) backed by revocable per-device tokens (`POST /v1/devices/{id}/revoke`), prints LAN / Tailscale MagicDNS / Remote `antigravity-rc://pair?v=2&...` QR codes in the terminal, supports direct TLS (`tailscale cert` or custom PEM files) and `loopback` tunnel binding, validates workspace allowlists, and streams ACP/Desktop events over WebSockets with a replay ring buffer (`ring_buffer_size = 500`).
- **`client/` (iPadOS 17.7.11+):** A Flutter client (`antigravity_remote_client`, iOS deployment target `16.0`, bundle ID `dev.antigravity.antigravityRemoteClient`) styled in **iOS 16 Dark Mode** (`#000000` OLED canvas, `#1C1C1E` inset grouped cards, `0.5dp` `#38383A` hairline dividers, monochrome `#F2F2F7` ivory accent, zero blue/indigo), using `flutter_riverpod`, `web_socket_channel`, `mobile_scanner`, `flutter_markdown_plus`, and `shared_preferences`.

---

## Quick Start on Windows (Bridge)

> **Disk D: Policy:** Keep the Python virtual environment and package caches on drive `D:` so drive `C:` stays clean.

### 1. Create and populate the virtual environment

```powershell
$env:PIP_CACHE_DIR = "D:\Caches\pip"
cd "D:\antigravity remote control\bridge"
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install --upgrade pip
.\.venv\Scripts\python.exe -m pip install -e ".[dev]"
```

### 2. Configure environment variables (optional)

All settings use the `ARC_` prefix (`BridgeConfig` in `bridge/src/bridge/config.py`):

| Variable | Default | Description |
| --- | --- | --- |
| `ARC_HOST` | `0.0.0.0` | Fallback bind address when `ARC_BIND_MODE=auto`. |
| `ARC_PORT` | `8787` | TCP port for REST and WebSocket endpoints. |
| `ARC_BIND_MODE` | `auto` | Interface binding mode: `auto` (`ARC_HOST`), `tailscale` (Tailscale CGNAT IP), `loopback` (`127.0.0.1`), or `lan` (LAN IP). |
| `ARC_TAILSCALE_CERT_AUTO` | `false` | Set `true` to auto-generate Let's Encrypt certs via `tailscale cert` for your `*.ts.net` MagicDNS hostname. |
| `ARC_SSL_CERTFILE` | `None` | Path to a custom TLS certificate PEM file (requires `ARC_SSL_KEYFILE`). |
| `ARC_SSL_KEYFILE` | `None` | Path to a custom TLS private key PEM file (requires `ARC_SSL_CERTFILE`). |
| `ARC_PUBLIC_HOST` | `None` | Public hostname (e.g. `bridge.example.com`) for a remote HTTPS reverse proxy / Cloudflare Named Tunnel. |
| `ARC_PUBLIC_PORT` | `443` | Public HTTPS port advertised in the Remote Pairing URI when `ARC_PUBLIC_HOST` is set. |
| `ARC_PAIRING_CODE_TTL_S` | `300` | Lifetime in seconds for `v2` single-use QR pairing codes. |
| `ARC_DEVICES_FILE` | `D:\antigravity remote control\bridge\.bridge_devices.json` | Persistent device registry storing SHA-256 hashes of per-device bearer tokens. |
| `ARC_AUDIT_LOG_FILE` | `D:\antigravity remote control\bridge\.bridge_audit.jsonl` | JSONL audit log for pairing exchanges and device revocations. |
| `ARC_ALLOWED_WORKSPACES` | `["D:\\Projects", "D:\\antigravity remote control"]` | JSON list of root directories allowed for remote sessions. |
| `ARC_TOKEN_FILE` | `D:\antigravity remote control\bridge\.bridge_token` | Path where the master/bootstrap bearer token is persisted across restarts. |
| `ARC_AGY_BINARY` | `agy` | Executable name or full path to the Antigravity CLI binary. |

> **Legacy v1 QR fallback:** By default, `bridge.main` generates `v2` single-use pairing URIs (`v=2&code=...&exp=...`). Set `$env:ARC_QR_V1 = "1"` only if you explicitly need static-token `v1` QR URIs.

Ensure Windows Defender Firewall allows inbound TCP traffic on `ARC_PORT` (default `8787`) on Private networks (and Tailscale if applicable) unless running in `loopback` mode behind a tunnel.

### 3. Start the bridge

```powershell
cd "D:\antigravity remote control\bridge"
.\.venv\Scripts\python.exe -m bridge.main
```

On startup, the terminal prints:
- Listening address (`http://...` or `https://...`) and active `bind_mode`
- Pairing mode (`v2 single-use code (ttl=300s)`)
- `LAN Pairing URI` (`antigravity-rc://pair?v=2&host=...&port=8787&tls=0&code=...&exp=...`) + ASCII QR code (when `bind_mode` is `auto` or `lan`)
- `Tailscale Pairing URI` + ASCII QR code (automatically shown using MagicDNS `*.ts.net` or `100.64.0.0/10` when active)
- `Remote Pairing URI` (`tls=1`, port `ARC_PUBLIC_PORT`) + ASCII QR code when `ARC_PUBLIC_HOST` is configured

---

## v2 Pairing, Device Tokens & Revocation

1. **Single-use QR code exchange (`v2`):**
   - The bridge prints a short-lived single-use code (`ARC_PAIRING_CODE_TTL_S`, default `300s`) inside `antigravity-rc://pair?v=2&...`.
   - When the iPad scans the QR code, the Flutter client calls `POST /v1/pair` with `{"code": "...", "device_name": "iPad", "platform": "ipados"}`.
   - The bridge consumes the code once, generates a unique `device_id` (`dev_...`) and per-device bearer token, stores only its SHA-256 digest in `ARC_DEVICES_FILE`, and logs the event to `ARC_AUDIT_LOG_FILE`.
2. **Listing & revoking paired devices:**
   - List registered devices: `GET /v1/devices` (with `Authorization: Bearer <token>`).
   - Immediately revoke a lost or untrusted device (invalidating its token and closing active WebSockets with `1008`):
     ```powershell
     Invoke-RestMethod -Method Post `
       -Uri "https://my-pc.tailnet.ts.net:8787/v1/devices/<device_id>/revoke" `
       -Headers @{ Authorization = "Bearer $(Get-Content 'D:\antigravity remote control\bridge\.bridge_token')" }
     ```

---

## Secure Remote Access (v2 TLS Options)

### Option A: Tailscale MagicDNS + `tailscale cert` (Recommended)

Use Tailscale with trusted Let's Encrypt HTTPS certificates on your `*.ts.net` MagicDNS hostname:

1. Install and sign in to **Tailscale** on both your Windows PC and your iPad, and enable **MagicDNS** + **HTTPS Certificates** in your Tailscale admin DNS settings.
2. Start the bridge bound to Tailscale with automatic certificate provisioning:
   ```powershell
   cd "D:\antigravity remote control\bridge"
   $env:ARC_BIND_MODE = "tailscale"
   $env:ARC_TAILSCALE_CERT_AUTO = "true"
   .\.venv\Scripts\python.exe -m bridge.main
   ```
   The bridge runs `tailscale cert` for your `*.ts.net` hostname (storing certs in `.certs/` beside `ARC_TOKEN_FILE`), serves `https://` + `wss://`, and prints a `Tailscale Pairing URI` with `tls=1`.
3. Scan the QR code on your iPad (or enter the `*.ts.net` host manually — the pairing screen automatically enables **Use HTTPS / WSS (TLS)** for `*.ts.net` hosts).

### Option B: Cloudflare Named Tunnel (`loopback` + `ARC_PUBLIC_HOST`)

Expose the bridge over HTTPS/WSS without opening any inbound Windows Firewall ports:

1. Bind the bridge exclusively to loopback (`127.0.0.1`) and advertise your Cloudflare Tunnel hostname:
   ```powershell
   cd "D:\antigravity remote control\bridge"
   $env:ARC_BIND_MODE = "loopback"
   $env:ARC_PUBLIC_HOST = "arc.yourdomain.com"
   $env:ARC_PUBLIC_PORT = "443"
   .\.venv\Scripts\python.exe -m bridge.main
   ```
2. Point your Cloudflare Named Tunnel ingress rule for `arc.yourdomain.com` to `http://127.0.0.1:8787` (with Cloudflare Access / Zero Trust recommended in front).
3. Scan the printed `Remote Pairing URI` (`tls=1`, port `443`) or enter `arc.yourdomain.com` and port `443` manually (the pairing screen auto-enables **Use HTTPS / WSS (TLS)** for port `443`).

---

## Pairing on iPadOS 17.7.11 (iOS 16 Dark Mode Client)

1. Open **Antigravity Remote Client** on your iPad (rendered in pure `#000000` OLED iOS 16 Dark Mode with `#1C1C1E` inset grouped sections and monochrome `#F2F2F7` ivory controls).
2. **Allow permissions when prompted:**
   - **Camera** (`NSCameraUsageDescription`): required to scan the terminal QR code.
   - **Local Network** (`NSLocalNetworkUsageDescription`): required on iPadOS to reach your PC's LAN or Tailscale IP.
3. Choose one of two pairing methods:
   - **Scan QR Code:** Point the iPad camera at the `LAN`, `Tailscale`, or `Remote` `v=2` QR code printed in the Windows terminal. The client automatically exchanges the single-use code via `POST /v1/pair`.
   - **Manual Entry:**
     - **BRIDGE ADDRESS:** Enter **Bridge Host / IP** (`192.168.1.50`, `my-pc.tailnet.ts.net`, or `arc.yourdomain.com`) and **Port** (`8787` or `443`).
     - **TRANSPORT & SECURITY:** **Use HTTPS / WSS (TLS)** auto-toggles on for `*.ts.net` hosts or port `443` (or toggle manually), and enter your **Bearer Token**.
     - Tap **Test Connection** to probe `/health` and confirm reachability (`Connected — v2.0.0, epoch ...`) before tapping **Connect to Bridge**.

---

## Zero-Cost Unsigned `.ipa` Build & Sideloading

You do not need a paid Apple Developer account ($99/year) or a local Mac to install the iPad client.

### 1. Build `AntigravityRemote-unsigned.ipa` via GitHub Actions

The workflow [`.github/workflows/build-ios-ipa.yml`](.github/workflows/build-ios-ipa.yml) builds an unsigned release `.ipa` on `macos-latest`:

- Trigger manually from GitHub **Actions -> Build Unsigned iOS IPA -> Run workflow** (`workflow_dispatch`), or push a tag matching `v*`.
- Download the `AntigravityRemote-unsigned` artifact (retained for 30 days) and extract `AntigravityRemote-unsigned.ipa`.

### 2. Sideload onto iPad (Free Apple ID)

Install `AntigravityRemote-unsigned.ipa` using **SideStore**, **AltStore**, or **Sideloadly**:

- **SideStore (recommended for on-device refresh):** Install SideStore once via PC/AltServer, then refresh apps directly on your iPad over Wi-Fi + WireGuard loopback without needing your PC connected.
- **AltStore / Sideloadly:** Connect your iPad to your Windows PC over USB (or Wi-Fi sync), open the sideloader, drag in `AntigravityRemote-unsigned.ipa`, and sign with your free Apple ID.
- On the iPad, trust your Apple ID certificate under **Settings -> General -> VPN & Device Management**.

### Important Free-Account Notes

- **7-day expiration & refresh:** Apps signed with a free Apple ID expire after **7 days**. Refresh the app in SideStore/AltStore (or re-sign in Sideloadly) before day 7 to keep using it without data loss.
- **Bundle ID consistency:** Always keep the same Bundle ID (`dev.antigravity.antigravityRemoteClient`, or whatever unique ID your sideloader assigns when rewriting bundle IDs) across refreshes/updates so `shared_preferences` (your saved host, port, TLS setting, device ID, and bearer token) is preserved.

---

## Running Local Test Suites

### Bridge (Python)

```powershell
cd "D:\antigravity remote control\bridge"
.\.venv\Scripts\ruff.exe check src tests
.\.venv\Scripts\pytest.exe -v
```

### Client (Flutter)

```powershell
$env:PUB_CACHE = "D:\Caches\pub-cache"
cd "D:\antigravity remote control\client"
flutter analyze --no-pub
flutter test --no-pub
```
