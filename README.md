# Antigravity Remote Control

Control Antigravity (via `agy` ACP) running on your Windows PC from an iPad (iPadOS 17.7.11+) over your local Wi-Fi network or Tailscale VPN, with zero Apple Developer fee required.

## Architecture Overview

```text
+-----------------------------------+         HTTPS / WS (LAN or Tailscale)         +-------------------------------------+
|   iPadOS 17.7.11+ Flutter Client  | <-------------------------------------------> |   Windows PC FastAPI Bridge         |
|   client/                         |   Bearer token auth + antigravity-rc:// QR    |   bridge/                           |
|   - SplitLayout (Sessions + Chat) |                                               |   - FastAPI REST + WebSocket        |
|   - Riverpod state & WS reconnect |                                               |   - ACP stdio JSON-RPC to `agy`     |
|   - QR pairing (mobile_scanner)   |                                               |   - Workspace allowlist + ring buf  |
+-----------------------------------+                                               +-------------------------------------+
```

- **`bridge/` (Windows PC):** A Python 3.11+ FastAPI + Uvicorn gateway (`bridge.main`) that generates/persists a 256-bit bearer token, prints LAN and Tailscale `antigravity-rc://` QR codes in the terminal, enforces workspace allowlist validation, spawns `agy` ACP sessions over stdio, and streams events over WebSockets with a replay ring buffer (`ring_buffer_size = 500`).
- **`client/` (iPadOS 17.7.11+):** A Flutter client (`antigravity_remote_client`, iOS deployment target `16.0`, bundle ID `dev.antigravity.antigravityRemoteClient`) using `flutter_riverpod`, `web_socket_channel`, `mobile_scanner`, `flutter_markdown_plus`, and `shared_preferences`. Designed for iPad split-view (`SplitLayout`) with QR/manual pairing, session management, markdown chat streaming, and remote permission approvals.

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
| `ARC_HOST` | `0.0.0.0` | Interface address Uvicorn binds to (`0.0.0.0` accepts both LAN and Tailscale traffic). |
| `ARC_PORT` | `8787` | TCP port for REST and WebSocket endpoints. |
| `ARC_ALLOWED_WORKSPACES` | `["D:\\Projects", "D:\\antigravity remote control"]` | JSON list of root directories allowed for remote sessions. |
| `ARC_TOKEN_FILE` | `D:\antigravity remote control\bridge\.bridge_token` | Path where the bearer token is persisted across restarts. |
| `ARC_AGY_BINARY` | `agy` | Executable name or full path to the Antigravity CLI binary. |

Example PowerShell override before starting:

```powershell
$env:ARC_HOST = "0.0.0.0"
$env:ARC_PORT = "8787"
$env:ARC_ALLOWED_WORKSPACES = '["D:\\Projects", "D:\\antigravity remote control"]'
```

Ensure Windows Defender Firewall allows inbound TCP traffic on `ARC_PORT` (default `8787`) on Private networks (and Tailscale if applicable).

### 3. Start the bridge

```powershell
cd "D:\antigravity remote control\bridge"
.\.venv\Scripts\python.exe -m bridge.main
```

On startup, the terminal prints:
- Listening address (`http://0.0.0.0:8787`)
- `LAN Pairing URI` (`antigravity-rc://pair?host=...&port=8787&token=...`) + ASCII QR code
- `Tailscale Pairing URI` + ASCII QR code (automatically shown if a Tailscale `100.64.0.0/10` interface is active)

---

## Pairing on iPadOS 17.7.11

1. Open **Antigravity Remote Client** on your iPad.
2. **Allow permissions when prompted:**
   - **Camera** (`NSCameraUsageDescription`): required to scan the terminal QR code.
   - **Local Network** (`NSLocalNetworkUsageDescription`): required on iPadOS to reach your PC's LAN or Tailscale IP.
3. Choose one of two pairing methods:
   - **Scan QR Code:** Point the iPad camera at the `LAN Pairing URI` (or `Tailscale Pairing URI`) QR code printed in the Windows terminal.
   - **Manual Entry:** Enter the **Host** (PC LAN IP or Tailscale IP), **Port** (`8787`), and **Bearer Token** (shown in the URI or stored in `bridge\.bridge_token`).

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
- **Bundle ID consistency:** Always keep the same Bundle ID (`dev.antigravity.antigravityRemoteClient`, or whatever unique ID your sideloader assigns when rewriting bundle IDs) across refreshes/updates so `shared_preferences` (your saved host, port, and bearer token) is preserved.

---

## Switching to Tailscale (`100.64.0.0/10`) for Away-from-Home Access

Because `bridge` binds to `0.0.0.0` by default (`ARC_HOST=0.0.0.0`) and `detect_host_ips()` automatically inspects the `100.64.0.0/10` CGNAT range, **zero bridge code changes** are required to access your PC away from home:

1. Install and sign in to **Tailscale** on both your Windows PC and your iPad.
2. Start the bridge on Windows (`.\.venv\Scripts\python.exe -m bridge.main`). The startup banner automatically prints a second **Tailscale Pairing URI** and QR code using your PC's `100.x.y.z` Tailscale IP.
3. On your iPad, either scan the Tailscale QR code or update the **Host** field in pairing settings to your PC's `100.x.y.z` Tailscale IP (keeping the same port and bearer token).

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
flutter analyze
flutter test
```
