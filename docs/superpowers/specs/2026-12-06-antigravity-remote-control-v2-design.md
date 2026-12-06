# Antigravity Remote Control v2 — Architecture & iPadOS 16 Dark Design Spec

**Date:** 2026-12-06
**Status:** Proposed Spec (synthesized via `/opencode-bridge` using `claude-haiku-5-5`, `gpt-6-luna`, `deepseek-v4.1-flash`; note `grok-4.7` timed out >90s without output)
**Target Workspace:** `d:\antigravity remote control`

---

## 1. Goal & Scope

Upgrade **Antigravity Remote Control** from a single-network MVP to **v2**, delivering:
1. **Seamless Cross-Network Access (Wi-Fi / Cellular / Away from Home):** Zero-router-config, encrypted (`https://` + `wss://`) remote connectivity across arbitrary networks while preserving the `$0` constraint and hardening remote tool-execution security.
2. **2022 iOS 16 / iPadOS 16 System Apps Dark Mode Redesign (Zero Blue Accent):** Replace Material 3 blue-seeded (`#0A84FF` / `#007AFF`) styling with an authentic iPadOS 16 dark system palette (`#000000` / `#1C1C1E` / `#2C2C2E` / `#38383A`) and a monochrome **Ivory / Graphite** primary accent (`#F2F2F7` on `#000000`).

---

## 2. Cross-Network Architecture Decision

### Evaluated Options
| Option | Monthly Cost | Router Config | Security for Tool Approvals | iPadOS UX & Stability | Verdict |
| --- | --- | --- | --- | --- | --- |
| **Tailscale Private Mesh + MagicDNS + `tailscale cert`** | **$0** (Personal) | None | **Best:** traffic stays inside private tailnet (WireGuard + Let's Encrypt TLS); bridge never exposed to public internet | Permanent `*.ts.net` hostname, trusted TLS cert, automatic CGNAT traversal | **Winner (Primary)** |
| **Cloudflare Named Tunnel (`cloudflared`)** | $0 tunnel + ~$10/yr domain | None | Public ingress unless Cloudflare Access is configured (Worker-level Access breaks WS upgrades) | Stable HTTPS/WSS on `:443`, no VPN app needed on iPad | **Supported Secondary Mode** (via generic TLS + `ARC_PUBLIC_HOST`) |
| **Cloudflare Quick Tunnel (`trycloudflare.com`)** | $0 | None | Public random URL | URL changes on every restart, no SLA (breaks saved pairing) | Rejected for saved pairing |
| **Self-Hosted VPS WebSocket Relay** | >$0 (VPS fee) | None | Requires trusting relay or building custom E2E crypto | Extra hop & operational burden | Rejected |
| **Port Forwarding + DDNS + Caddy** | $0–$10/yr | Router NAT + firewall | Exposes home IP directly; breaks behind ISP/mobile CGNAT | Unreliable across CGNAT ISPs | Rejected |

### Primary Architecture: Tailscale Mesh + TLS (`*.ts.net`) + Protocol v2 Pairing
- **Why it wins:** Because the bridge can spawn `agy acp` and execute shell commands upon approval, exposing a public endpoint to the internet increases attack surface unnecessarily. Tailscale keeps the bridge unreachable from the public internet, requires zero router changes, works across cellular/hotel/office Wi-Fi, costs `$0`, and provides real Let's Encrypt certificates via `tailscale cert <magicdns-host>` so iPadOS trusts `https://` and `wss://` natively with zero `badCertificateCallback` hacks.
- **Generic TLS / Custom Public Host Support:** By adding `ARC_PUBLIC_HOST`, `ARC_PUBLIC_PORT`, `ARC_SSL_CERTFILE`, `ARC_SSL_KEYFILE`, and `tls=1` in QR v2 (`PairingConfig.useTls`), users who *also* want to put the bridge behind a Cloudflare Named Tunnel (`127.0.0.1:8787` + `cloudflared`) or Caddy reverse proxy get first-class support without protocol changes.

---

## 3. Protocol & Security Upgrades (`v2`)

### 3.1 Pairing v2 (Short-Lived Code -> Revocable Per-Device Token)
- **QR URI v2 format:**
  `antigravity-rc://pair?v=2&host=<host>&port=<port>&tls=<0|1>&code=<one-time-code>&exp=<unix_ts>`
  - `v=2`: Signals one-time code exchange flow (`v=1` with `token=` remains supported for backward compatibility, and `toPairingUri()` preserves `tls=1` / `tls=0`).
  - `code`: Cryptographically random single-use pairing code (`secrets.token_urlsafe(24)`), valid for **5 minutes** (`pairing_code_ttl_s = 300`), invalidated immediately upon first successful exchange.
- **Device Exchange Endpoint:**
  - `POST /v1/pair` (unauthenticated, rate-limited per client IP):
    - Request: `{"code": str, "device_name": str, "platform": "ipados"}`
    - Response `200`: `{"device_id": str, "token": str, "expires_at": datetime | null, "scopes": ["read", "exec", "approve"]}`
  - Issued device tokens are stored hashed (`sha256`) in `bridge/.bridge_devices.json` with `device_id`, `device_name`, `created_at`, `last_seen_at`, `revoked: bool`.
  - `POST /v1/devices/{device_id}/revoke` (authenticated) and `GET /v1/devices` allow immediate per-device revocation without breaking other paired devices.
- **Auth Rate Limiting & Audit:**
  - Sliding-window auth failure rate limiter (e.g. max `10` failed attempts per 60s per source IP -> HTTP `429`).
  - Structured append-only audit log (`bridge/.bridge_audit.jsonl`) recording pairing exchanges, revocations, and permission `approve`/`deny` decisions (`timestamp`, `device_id`, `session_id`, `request_id`, `tool_name`, `decision`).

### 3.2 Bridge Network Binding, TLS, Epoch & Heartbeat
- **Bind Modes (`BridgeConfig`):**
  - `ARC_BIND_MODE`: `"auto"` (default: `0.0.0.0` for LAN + Tailscale backward compatibility), `"tailscale"` (binds only detected `100.64.0.0/10` + `127.0.0.1`), `"loopback"` (`127.0.0.1` only for `cloudflared` / reverse proxy), or `"lan"`.
  - `ARC_SSL_CERTFILE` / `ARC_SSL_KEYFILE` (optional) + `ARC_TAILSCALE_CERT_AUTO: bool = False`: passes TLS cert/key to `uvicorn.run(...)` when present so bridge serves native `https://` + `wss://`.
  - `ARC_PUBLIC_HOST` / `ARC_PUBLIC_PORT` (optional): emits an additional Remote/Tunnel QR banner alongside LAN and Tailscale (`*.ts.net` MagicDNS if `tailscale status --json` succeeds).
- **Bridge `epoch` & Resync:**
  - Each bridge process startup generates a unique `epoch: str` (`uuid4().hex[:12]`), exposed in `GET /health` (`status`, `version`, `epoch`, `acp_available`, `desktop_hub_available`, `uptime_s`) and `WsAuthOkMessage` (`{"v": 1, "type": "auth_ok", "epoch": "..."}`).
  - Client compares incoming `epoch` to its last known `epoch`; if `epoch` changed (bridge restarted), client resets `last_seq` cursors to `0` and fetches fresh `/v1/sessions` + session snapshots instead of relying on stale sequence numbers.
- **WebSocket Heartbeat:**
  - Server-side keepalive ping every `20s` (close with `1001` if client misses `2` consecutive pongs / `60s` timeout), complementing client `15s` `pingInterval`.
- **Client Reconnect & Network Diagnostics:**
  - Exponential backoff with jitter (`0.5s` -> `1s` -> `2s` -> `4s` -> ... capped at `30s`) on socket drops, plus immediate reconnect on `AppLifecycleState.resumed` and network interface changes (via `connectivity_plus` or `NetworkInterface` probe).
  - Differentiate Tailscale/Remote reachability errors from LAN errors in `BridgeRestClient` / UI banner (e.g., `"Cannot reach *.ts.net — verify Tailscale VPN is connected on iPad"` when host ends with `.ts.net` or `100.*`, vs generic TLS/host error when `useTls` is enabled).

---

## 4. Visual Redesign: 2022 iOS 16 / iPadOS 16 System Apps Dark Mode (No Blue Accent)

### 4.1 Design Rationale
- **Remove all blue accents:** Eliminate `ColorScheme.fromSeed(seedColor: Color(0xFF0A84FF))`, `#007AFF`, `#5E5CE6` indigo, and Material 3 blue-tinted `surfaceContainer*` tones.
- **Accent choice — Monochrome Ivory / Graphite (`#F2F2F7` + `#000000`):**
  - Chosen over Apple Notes Yellow (`#FFD60A`) because `#FF9F0A` / `#FFD60A` must remain unambiguous for **pending tool-execution permission gates** (`Action Required`).
  - Primary interactive fills use crisp `#F2F2F7` (`ivory`) with `#000000` label/icon; secondary surfaces use pure Apple UIKit dark neutrals (`#000000`, `#1C1C1E`, `#2C2C2E`).
  - Semantic colors are reserved strictly for live state:
    - Connected / Ready / Approved: `#30D158` (`systemGreen`)
    - Pending Approval / Reconnecting: `#FF9F0A` (`systemOrange`)
    - Error / Denied: `#FF453A` (`systemRed`)

### 4.2 Exact Dark Mode Color Tokens (`AppleColorsDark`)
| UIKit Semantic Role | Hex / ARGB | Usage |
| --- | --- | --- |
| `systemBackground` / `systemGroupedBackground` | `#000000` | Root scaffold, detail canvas, sidebar grouped backdrop |
| `secondarySystemBackground` / `secondarySystemGroupedBackground` | `#1C1C1E` | Inset grouped sections, session cards, tool/thought cards, permission gate cards, code blocks |
| `tertiarySystemBackground` / `tertiarySystemGroupedBackground` | `#2C2C2E` | User chat bubble, selected session row, input pill, secondary buttons |
| `separator` (opaque hairline) | `#38383A` | `0.5dp`–`1dp` pane dividers, inset row separators, subtle card hairlines |
| `label` | `#FFFFFF` | Primary text |
| `secondaryLabel` | `#99EBEBF5` (`#EBEBF5` @ 60%) | Subtitles, section headers, timestamps, metadata |
| `tertiaryLabel` | `#4DEBEBF5` (`#EBEBF5` @ 30%) | Placeholders, disabled labels |
| `quaternaryLabel` / chevron | `#48484A` | Disclosure chevrons, subtle borders |
| `systemFill` | `#52787880` (`#787880` @ 32%) | Neutral chips (`ACP`, `DESKTOP`, tool status badges) |
| `accent` / `onAccent` | `#F2F2F7` / `#000000` | Primary `FilledButton` (`Send`, `New ACP Session`, `Connect`), active highlights |

### 4.3 Component & Layout Changes
1. **`client/lib/app/app.dart` & `client/lib/shared/apple_theme.dart` (new token file):**
   - Replace `ColorScheme.fromSeed` with explicit `ColorScheme.dark(...)` and neutral `ColorScheme.light(...)` (slate `#1C1C1E` primary instead of blue), `surfaceTintColor: Colors.transparent`, `splashFactory: NoSplash.splashFactory`, `DividerThemeData(thickness: 0.5, space: 0.5, color: Color(0xFF38383A))`.
2. **`client/lib/shared/split_layout.dart`:**
   - Sidebar background `#000000` (inset grouped look) or `#1C1C1E` with `0.5dp` `#38383A` vertical divider separating master (`320dp` wide on `>=960dp`) and detail (`#000000`).
3. **`client/lib/features/sessions/sessions_panel.dart`:**
   - iPadOS 16 Inset Grouped list styling: `16dp` horizontal inset, `#1C1C1E` card/group surface with `10dp` radius, `0.5dp` `#38383A` hairline separators, uppercase `13pt` `SESSIONS` section header in `secondaryLabel`, neutral `#787880`@32% `ACP`/`Desktop` badges (no blue/indigo), selected row `#2C2C2E` with `1dp` `#48484A` border + disclosure chevron `#48484A`.
4. **`client/lib/features/chat/chat_pane.dart`:**
   - User bubble: `#2C2C2E` fill, `#FFFFFF` text, asymmetric corner radius (`18` top/left, `6` bottom-right tail).
   - Assistant response: rendered directly on `#000000` canvas (Apple Notes / clean editorial style — no heavy container around full prose; Markdown code blocks in `#1C1C1E` with `1px` `#38383A` border).
   - Thought & Tool cards: `#1C1C1E` fill + `0.5dp` `#38383A` border, monochrome icons (`#EBEBF5` @ 60% / `#F2F2F7`).
   - Bottom composer: `AppleGlassBar` (`#1C1C1E` @ `0.82` + `0.5dp` `#38383A` top hairline), `#2C2C2E` rounded input pill, ivory Send button (`#F2F2F7` + `#000000` icon).
5. **`client/lib/features/chat/permission_gate_card.dart`:**
   - `#1C1C1E` container, `1dp` `#FF9F0A` (pending) / `#38383A` (resolved) border, `#30D158` Approve button (dark text) and `#2C2C2E` Deny button with `#FF453A` text.
6. **`client/lib/features/pairing/pairing_screen.dart`:**
   - Inset grouped sections (`CONNECTION`, `TRANSPORT & SECURITY`) on `#000000` canvas, `#1C1C1E` grouped container with `0.5dp` `#38383A` dividers, `Use HTTPS / WSS (TLS)` adaptive switch (`#30D158` active track), `Test Connection` button hitting `GET /health`, and ivory `Connect` CTA.

---

## 5. Global Constraints (Preserved & Extended)
- **Target OS:** iPadOS 17.7.11+ (`IPHONEOS_DEPLOYMENT_TARGET = 16.0`), unsigned `.ipa` build (`--no-codesign`, zero paid Apple Developer entitlements).
- **Disk D: Rule:** All code, `.venv`, caches, and temporary artifacts remain on `D:\` (`d:\antigravity remote control`), never on `C:\`.
- **Backward Compatibility:** `v1` pairing URIs (`antigravity-rc://pair?host=...&port=...&token=...`) continue to parse alongside `v2` (`v=2&tls=...&code=...`), and `PairingConfig.fromJson` continues to read existing `SharedPreferences` entries seamlessly.
- **No Blue Regression:** Zero occurrences of `0xFF0A84FF`, `0xFF007AFF`, `0xFF5E5CE6`, or `ColorScheme.fromSeed` in `client/lib/`.
