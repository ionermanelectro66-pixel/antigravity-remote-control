# Antigravity Remote Control v2 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Enable encrypted cross-network remote control (`https://` + `wss://` via Tailscale MagicDNS/`tailscale cert` as primary mode, plus generic TLS/public-host tunnel support, one-time QR v2 device pairing, epoch-aware reconnect) and redesign the iPadOS client to an authentic 2022 iOS 16 / iPadOS 16 Dark Mode aesthetic with zero blue accent.

**Architecture:** The Windows FastAPI bridge (`bridge/`) adds configurable network bind modes (`auto`, `tailscale`, `loopback`, `lan`), optional Uvicorn TLS (`ssl_certfile`/`ssl_keyfile` + `tailscale cert`), Tailscale MagicDNS discovery, single-use pairing code exchange (`POST /v1/pair`) issuing revocable per-device tokens, IP rate limiting, audit logging, startup `epoch`, and 20s WebSocket keepalives. The Flutter client (`client/`) adds `v=2` QR code-exchange + `tls` URI/UI support, `epoch`-aware `seq` reset + exponential backoff with jitter, and an explicit UIKit iOS 16 Dark Mode theme (`#000000` / `#1C1C1E` / `#2C2C2E` / `#38383A`) with a monochrome Ivory (`#F2F2F7`) accent.

**Tech Stack:** Python 3.11 (`fastapi`, `uvicorn[standard]`, `pydantic-settings`, `pytest`, `ruff`), Flutter 3.47.7 / Dart 3.13.5 (`flutter_riverpod`, `http`, `web_socket_channel`, `mobile_scanner`, `shared_preferences`, `flutter_test`).

**Spec:** `docs/superpowers/specs/2026-12-06-antigravity-remote-control-v2-design.md`

---

## Global Constraints

- Target OS: iPadOS 17.7.11+ (`IPHONEOS_DEPLOYMENT_TARGET = 16.0`), unsigned `.ipa` build (`flutter build ios --release --no-codesign`, zero paid Apple entitlements).
- Disk D: Rule: All project files, `.venv`, `PIP_CACHE_DIR=D:\Caches\pip`, `PUB_CACHE=D:\Caches\pub-cache`, and scratch files stay on `D:\` (`d:\antigravity remote control`), never on `C:\`.
- Backward Compatibility: `v1` pairing URIs (`antigravity-rc://pair?host=...&port=...&token=...`) and existing `SharedPreferences` JSON payloads remain valid.
- Security Invariants: Constant-time token checks (`secrets.compare_digest`), SHA-256 hashed device tokens at rest, no `?token=` in HTTP/WS URLs, and zero `badCertificateCallback` TLS bypasses on the client.
- Visual Invariant: Zero occurrences of `ColorScheme.fromSeed`, `0xFF0A84FF`, `0xFF007AFF`, or `0xFF5E5CE6` in `client/lib/`.

## Review Focus

1. **Expired, reused, or brute-forced pairing code (`Task 1 & Task 2`):** Reusing a single-use `v=2` code, submitting an expired code, or exceeding 10 failed auth/pair attempts in 60s must return HTTP `401`/`410`/`429` and never issue a device token.
2. **Revoked device token mid-session (`Task 1 & Task 2`):** Calling `POST /v1/devices/{device_id}/revoke` must immediately reject subsequent REST requests with `401` and reject/close WS handshakes with `1008`.
3. **Bridge restart (`epoch` change) while iPad sleeps (`Task 3 & Task 5`):** When the bridge restarts (`epoch` changes) and `seq` resets to `1`, the client must detect the new `epoch` in `auth_ok` / `/health`, reset its `last_seq` cursors to `0`, and reload `/v1/sessions` instead of missing events.
4. **v1 vs v2 QR URI + `toPairingUri()` TLS round-trip (`Task 4`):** Both `v1` (`token=`) and `v2` (`v=2&tls=1&code=`) URIs must parse accurately, `toPairingUri()` must preserve `tls=1`, and port `443` must be inferred when `tls=1` omits `port`.
5. **No blue tint or contrast regression in Dark & High-Contrast modes (`Task 6, Task 7 & Task 8`):** All primary buttons, active session cards, user chat bubbles, and badges must use `#F2F2F7`/`#2C2C2E`/`#787880` neutrals while preserving `#30D158` / `#FF9F0A` / `#FF453A` semantic status clarity.

---

## File Map

- Modify: `bridge/src/bridge/config.py` — Add bind mode, TLS cert/key paths, Tailscale auto-cert, public host/port, pairing code TTL, heartbeat, and device/audit file paths.
- Modify: `bridge/src/bridge/auth.py` — Add `DeviceRegistry`, single-use `PairingCodeStore`, `RateLimiter`, `append_audit_log`, and `v=2` `build_pairing_uri`.
- Modify: `bridge/src/bridge/models.py` — Add `PairExchangeRequest`, `PairExchangeResponse`, `DeviceRecordView`, `DevicesListResponse`, and `epoch`/`version`/`uptime_s` on `HealthResponse` + `WsAuthOkMessage`.
- Modify: `bridge/src/bridge/ws_hub.py` — Add server-side heartbeat ping (`20s` interval / `60s` pong timeout) and `epoch` propagation.
- Modify: `bridge/src/bridge/app.py` — Wire `POST /v1/pair`, `GET /v1/devices`, `POST /v1/devices/{id}/revoke`, device token auth fallback, rate limiting, audit log on permission decisions, and `epoch` in `/health` + `auth_ok`.
- Modify: `bridge/src/bridge/main.py` — Support `ARC_BIND_MODE`, MagicDNS `*.ts.net` detection, optional `tailscale cert` invocation, Uvicorn `ssl_certfile`/`ssl_keyfile`, and `v=2` QR banner.
- Test: `bridge/tests/test_auth.py`, `bridge/tests/test_app_ws.py`, `bridge/tests/test_v2_pairing_network.py` (new).
- Modify: `client/lib/domain/models.dart` — Update `PairingConfig` (`tls=1` in `toPairingUri`, `v=2` `PairingUriPayload` support, default port `443` when `tls=1`, optional `deviceId`/`epoch`).
- Modify: `client/lib/data/bridge_client.dart` — Add `exchangePairingCode(...)`, `health()`, Tailscale/TLS-aware error messages in `LocalNetworkException`.
- Modify: `client/lib/data/bridge_socket.dart` — Parse `epoch` from `auth_ok`, expose `onEpochChanged`, and clean reconnect backoff with jitter.
- Modify: `client/lib/state/providers.dart` — Handle `v=2` code exchange in `PairingConfigNotifier.pairFromUri`, `epoch` reset + exponential backoff in `ConnectionNotifier`, and network reachability diagnostics.
- Create: `client/lib/shared/apple_theme.dart` — Exact iOS 16 Dark (`#000000` / `#1C1C1E` / `#2C2C2E` / `#38383A` / `#F2F2F7`) & neutral Light color tokens and `ThemeData` builders.
- Modify: `client/lib/app/app.dart` — Use `AppleTheme.dark()` / `AppleTheme.light()` instead of `ColorScheme.fromSeed`.
- Modify: `client/lib/shared/apple_motion.dart` — Refine `AppleGlassBar` (`#1C1C1E`@`0.82` + `#38383A` hairline) and `AppleTypography` iOS 16 scale.
- Modify: `client/lib/shared/split_layout.dart` — Apply `#000000` / `#1C1C1E` surfaces and `0.5dp` `#38383A` separator.
- Modify: `client/lib/features/sessions/sessions_panel.dart` — Inset grouped list styling, neutral badges, `#2C2C2E` selected card, `#48484A` chevron.
- Modify: `client/lib/features/chat/chat_pane.dart` — `#2C2C2E` user bubble, `#000000` editorial assistant layout, `#1C1C1E` tool/thought cards, ivory Send CTA.
- Modify: `client/lib/features/chat/permission_gate_card.dart` — `#1C1C1E` card with `#38383A` / `#FF9F0A` border, `#30D158` Approve / `#FF453A` Deny buttons.
- Modify: `client/lib/features/pairing/pairing_screen.dart` — Inset grouped form, `Use HTTPS / WSS (TLS)` switch, `Test Connection` (`/health` probe), `v=2` QR support, ivory primary CTA.
- Test: `client/test/protocol_test.dart`, `client/test/bridge_socket_test.dart`, `client/test/split_layout_test.dart`, `client/test/chat_gate_test.dart`, `client/test/theme_ios16_test.dart` (new).

---

### Task 1: Bridge Config, Device Token Registry, Pairing Codes & Rate Limiter

**Files:**
- Modify: `bridge/src/bridge/config.py:11-26`
- Modify: `bridge/src/bridge/auth.py:1-91`
- Test: `bridge/tests/test_auth.py`

**Interfaces:**
- Produces (`config.py`):
  - `BridgeConfig` fields: `bind_mode: Literal["auto", "tailscale", "loopback", "lan"] = "auto"`, `ssl_certfile: Path | None = None`, `ssl_keyfile: Path | None = None`, `tailscale_cert_auto: bool = False`, `public_host: str | None = None`, `public_port: int = 443`, `pairing_code_ttl_s: int = 300`, `devices_file: Path`, `audit_log_file: Path`, `ws_ping_interval_s: float = 20.0`, `ws_pong_timeout_s: float = 60.0`
- Produces (`auth.py`):
  - `class PairingCodeStore` with `issue(ttl_s: int) -> tuple[str, datetime]` and `consume(code: str) -> bool`
  - `class DeviceTokenStore` with `issue_device(device_name: str, platform: str) -> tuple[str, str]`, `verify_device_token(token: str) -> str | None`, `revoke_device(device_id: str) -> bool`, `list_devices() -> list[dict]`
  - `class SlidingWindowRateLimiter` with `allow(key: str) -> bool` and `record_failure(key: str) -> None`
  - `append_audit_event(audit_file: Path, event: dict[str, Any]) -> None`
  - `build_pairing_uri(host: str, port: int, token: str | None = None, *, tls: bool = False, code: str | None = None, exp: int | None = None) -> str`

- [ ] **Step 1: Write failing unit tests in `bridge/tests/test_auth.py`**

Add tests asserting:
- `PairingCodeStore.consume(code)` returns `True` once, `False` on second use, and `False` after TTL expiry.
- `DeviceTokenStore` persists hashed tokens (`sha256`), verifies valid token -> `device_id`, and returns `None` immediately after `revoke_device(device_id)`.
- `SlidingWindowRateLimiter(max_failures=3, window_s=60)` returns `True` until 3 failures are recorded, then `False`.
- `build_pairing_uri("my-pc.ts.net", 8787, tls=True, code="abc", exp=1700000000)` produces `antigravity-rc://pair?v=2&host=my-pc.ts.net&port=8787&tls=1&code=abc&exp=1700000000`.

- [ ] **Step 2: Run pytest to verify the new tests fail**

Run: `.\.venv\Scripts\pytest.exe tests/test_auth.py -v` (in `D:\antigravity remote control\bridge`)
Expected: FAIL (`ImportError` / missing classes).

- [ ] **Step 3: Extend `BridgeConfig` in `bridge/src/bridge/config.py` and implement v2 auth primitives in `bridge/src/bridge/auth.py`**

Keep existing `load_or_create_token`, `verify_token`, `validate_workspace_path`, and `v1` `build_pairing_uri(host, port, token)` behavior intact. Store only SHA-256 hex digests of device tokens in `devices_file`.

- [ ] **Step 4: Run pytest & ruff to verify Task 1 passes**

Run: `.\.venv\Scripts\pytest.exe tests/test_auth.py -v; .\.venv\Scripts\ruff.exe check src/bridge/config.py src/bridge/auth.py tests/test_auth.py`
Expected: PASS, 0 lint errors.

- [ ] **Step 5: Commit**

```bash
git add bridge/src/bridge/config.py bridge/src/bridge/auth.py bridge/tests/test_auth.py
git commit -m "feat(bridge): add v2 pairing codes, device token store, rate limiter, and TLS config"
```

---

### Task 2: Bridge Pairing Exchange, Device Revocation, Audit Log & Rate-Limited Auth

**Files:**
- Modify: `bridge/src/bridge/models.py:118-165`
- Modify: `bridge/src/bridge/app.py:158-650`
- Test: `bridge/tests/test_v2_pairing_network.py` (create)

**Interfaces:**
- Consumes (`auth.py`, `config.py`): `PairingCodeStore`, `DeviceTokenStore`, `SlidingWindowRateLimiter`, `append_audit_event`, `BridgeConfig`
- Produces (`models.py`): `PairExchangeRequest`, `PairExchangeResponse`, `DeviceRecordView`, `DevicesListResponse`, updated `HealthResponse` (`version: str = "2.0.0"`, `epoch: str`, `uptime_s: float`) and `WsAuthOkMessage` (`epoch: str`, `device_id: str | None = None`)
- Produces (`app.py`):
  - `POST /v1/pair` -> `200 PairExchangeResponse` (or `401` invalid/expired code, `429` rate-limited)
  - `GET /v1/devices` -> `200 DevicesListResponse` (authenticated)
  - `POST /v1/devices/{device_id}/revoke` -> `200 {"device_id": str, "revoked": True}` (authenticated)

- [ ] **Step 1: Write failing integration tests in `bridge/tests/test_v2_pairing_network.py`**

Test using FastAPI `TestClient`:
- `GET /health` includes `epoch` (non-empty string) and `version == "2.0.0"`.
- `POST /v1/pair` exchanges a valid single-use code for a `device_id` + `token`; second exchange with the same code returns `401`.
- Returned device token authenticates `GET /v1/sessions` and `/v1/ws` (receiving `auth_ok` with `epoch` and `device_id`).
- `POST /v1/devices/{device_id}/revoke` immediately causes `GET /v1/sessions` with that token to return `401` and WS auth to close with `1008`.
- 11 consecutive bad tokens from the same IP return `429`.
- Permission approval/denial appends a JSON line to `config.audit_log_file` with `device_id` (or `"master"`), `request_id`, and `decision`.

- [ ] **Step 2: Run pytest to verify tests fail**

Run: `.\.venv\Scripts\pytest.exe tests/test_v2_pairing_network.py -v`
Expected: FAIL (`404` on `/v1/pair`).

- [ ] **Step 3: Implement Pydantic v2 schemas in `models.py` and endpoints/middleware in `app.py`**

Ensure `verify_request_token(provided)` checks both the master `.bridge_token` (returning `"master"`) and `DeviceTokenStore.verify_device_token(provided)` (returning `device_id`), records client IP failures in `SlidingWindowRateLimiter`, and emits `epoch` at `create_app` startup.

- [ ] **Step 4: Run full bridge test suite & ruff**

Run: `.\.venv\Scripts\pytest.exe -v; .\.venv\Scripts\ruff.exe check src tests`
Expected: All existing + new bridge tests PASS.

- [ ] **Step 5: Commit**

```bash
git add bridge/src/bridge/models.py bridge/src/bridge/app.py bridge/tests/test_v2_pairing_network.py
git commit -m "feat(bridge): add v2 pairing exchange, device revocation, epoch health, and audit log"
```

---

### Task 3: Bridge Bind Modes, Tailscale MagicDNS/`tailscale cert`, Uvicorn TLS & WS Heartbeat

**Files:**
- Modify: `bridge/src/bridge/ws_hub.py:20-152`
- Modify: `bridge/src/bridge/main.py:1-88`
- Modify: `bridge/src/bridge/app.py` (WS heartbeat loop in `/v1/ws`)
- Test: `bridge/tests/test_v2_pairing_network.py`

**Interfaces:**
- Produces (`main.py`):
  - `detect_tailscale_magicdns() -> str | None` (parses `tailscale status --json` `Self.DNSName`, stripping trailing `.`)
  - `resolve_bind_host(config: BridgeConfig, lan_ip: str, tailscale_ip: str | None) -> str`
  - `ensure_tailscale_tls_certs(dns_name: str, cert_dir: Path) -> tuple[Path, Path] | None`
- Produces (`ws_hub.py`):
  - Server-side ping loop (`ws_ping_interval_s`, `ws_pong_timeout_s`) sending JSON `{"v": 1, "type": "ping"}` / WS ping and closing dead sockets cleanly with `1001`.

- [ ] **Step 1: Write failing tests for bind resolution, MagicDNS parsing, and WS heartbeat**

Add unit tests in `bridge/tests/test_v2_pairing_network.py` mocking `subprocess.run` output for `tailscale status --json`, verifying `resolve_bind_host` for `"tailscale"` -> `100.x.y.z`, `"loopback"` -> `127.0.0.1`, `"auto"` -> `0.0.0.0`, and verifying `build_pairing_uri` outputs `tls=1` when TLS cert/key or `public_host` is active.

- [ ] **Step 2: Run pytest to verify failure**

Run: `.\.venv\Scripts\pytest.exe tests/test_v2_pairing_network.py -v`
Expected: FAIL (`ImportError`).

- [ ] **Step 3: Implement bind resolution, MagicDNS + optional `tailscale cert`, Uvicorn SSL kwargs in `main.py`, and heartbeat in `ws_hub.py` / `app.py`**

In `main.py`, issue a 5-minute single-use `PairingCodeStore` code on startup banner? Note: since the bridge starts Uvicorn in the same process, persist or share the `PairingCodeStore` instance passed into `create_app(config, token=token, pairing_codes=pairing_codes)` so the QR code printed at startup works immediately via `POST /v1/pair`! Also keep an option/ENV (`ARC_QR_V1=1`) if the user ever needs legacy `v1` static token QR.

- [ ] **Step 4: Run pytest & ruff**

Run: `.\.venv\Scripts\pytest.exe -v; .\.venv\Scripts\ruff.exe check src tests`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add bridge/src/bridge/main.py bridge/src/bridge/ws_hub.py bridge/src/bridge/app.py bridge/tests/test_v2_pairing_network.py
git commit -m "feat(bridge): add Tailscale MagicDNS TLS, bind modes, and WS keepalive heartbeat"
```

---

### Task 4: Client Protocol v2 Models, Code Exchange & Reachability Diagnostics

**Files:**
- Modify: `client/lib/domain/models.dart:103-225`
- Modify: `client/lib/data/bridge_client.dart:10-165`
- Test: `client/test/protocol_test.dart`

**Interfaces:**
- Produces (`models.dart`):
  - `enum PairingUriVersion { v1, v2 }`
  - `class PairingUriPayload` (`version`, `host`, `port`, `useTls`, `token`, `code`, `expiresAt`) + `PairingUriPayload.parse(String raw)`
  - `PairingConfig` gains optional `String? deviceId` and `String? lastEpoch`; `toPairingUri()` includes `'tls': useTls ? '1' : '0'`; `PairingConfig.fromPairingUri(String raw)` preserves `v1` compatibility and sets `useTls` from `tls=1` (defaulting `port` to `443` when `tls=1` and `port` omitted).
- Produces (`bridge_client.dart`):
  - `Future<PairingConfig> exchangePairingCode({required String host, required int port, required bool useTls, required String code, required String deviceName})`
  - Context-aware `LocalNetworkException` messages distinguishing Tailscale (`*.ts.net` / `100.64.0.0/10`), TLS (`useTls == true`), and local Wi-Fi errors.

- [ ] **Step 1: Write failing Dart unit tests in `client/test/protocol_test.dart`**

Add tests for:
- `PairingUriPayload.parse('antigravity-rc://pair?v=2&host=pc.ts.net&tls=1&code=xyz')` -> `port == 443`, `useTls == true`, `code == 'xyz'`.
- `PairingConfig(host: 'pc.ts.net', port: 8787, token: 'tok', useTls: true).toPairingUri()` contains `tls=1` and round-trips `useTls == true` via `PairingConfig.fromPairingUri`.
- `PairingConfig.fromJson` reads legacy v1 JSON without `device_id` / `last_epoch` cleanly.

- [ ] **Step 2: Run flutter test to verify failure**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter test test/protocol_test.dart` (in `D:\antigravity remote control\client`)
Expected: FAIL.

- [ ] **Step 3: Implement `PairingUriPayload`, updated `PairingConfig`, and `exchangePairingCode` in `models.dart` & `bridge_client.dart`**

- [ ] **Step 4: Run flutter test & analyze**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter analyze; flutter test test/protocol_test.dart`
Expected: PASS, 0 analyzer issues.

- [ ] **Step 5: Commit**

```bash
git add client/lib/domain/models.dart client/lib/data/bridge_client.dart client/test/protocol_test.dart
git commit -m "feat(client): support v2 TLS pairing URIs, code exchange, and remote diagnostics"
```

---

### Task 5: Client Epoch-Aware Resync & Exponential Backoff Reconnect

**Files:**
- Modify: `client/lib/data/bridge_socket.dart:27-354`
- Modify: `client/lib/state/providers.dart:20-185`
- Test: `client/test/bridge_socket_test.dart`

**Interfaces:**
- Produces (`bridge_socket.dart`):
  - `BridgeSocket` adds `void Function(String epoch)? onEpochChanged`, `void resetAllSeq()`, and handles `{"v": 1, "type": "ping"}` server keepalive frames without advancing `last_seq`.
- Produces (`providers.dart`):
  - `PairingConfigNotifier.pairFromUri(String raw, {String deviceName = 'iPad'})` handles both `v1` direct save and `v2` `exchangePairingCode` flow.
  - `ConnectionNotifier` implements bounded exponential backoff with jitter (`500ms` -> `30s`) and resets session `seq` + triggers `loadSessions()` when `epoch` changes.

- [ ] **Step 1: Write failing tests in `client/test/bridge_socket_test.dart`**

Add tests verifying:
- When `auth_ok` carries a new `epoch` differing from previous `epoch`, `onEpochChanged` fires and `lastSeqFor(sessionId)` resets to `0` before `subscribe`.
- Server `ping` envelope does not emit a chat event or corrupt `last_seq`.

- [ ] **Step 2: Run flutter test to verify failure**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter test test/bridge_socket_test.dart`
Expected: FAIL.

- [ ] **Step 3: Update `bridge_socket.dart` and `providers.dart`**

- [ ] **Step 4: Run flutter test & analyze**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter analyze; flutter test test/bridge_socket_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add client/lib/data/bridge_socket.dart client/lib/state/providers.dart client/test/bridge_socket_test.dart
git commit -m "feat(client): add epoch-aware seq reset and exponential backoff reconnect"
```

---

### Task 6: 2022 iOS 16 Dark Mode Token System (`AppleColors`, `AppleTheme`, `AppleGlassBar`)

**Files:**
- Create: `client/lib/shared/apple_theme.dart`
- Modify: `client/lib/app/app.dart:46-81`
- Modify: `client/lib/shared/apple_motion.dart:159-365`
- Test: `client/test/theme_ios16_test.dart` (create)

**Interfaces:**
- Produces (`apple_theme.dart`):
  - `abstract final class AppleDarkColors`: `systemBackground = Color(0xFF000000)`, `secondarySystemBackground = Color(0xFF1C1C1E)`, `tertiarySystemBackground = Color(0xFF2C2C2E)`, `separator = Color(0xFF38383A)`, `label = Color(0xFFFFFFFF)`, `secondaryLabel = Color(0x99EBEBF5)`, `tertiaryLabel = Color(0x4DEBEBF5)`, `chevron = Color(0xFF48484A)`, `systemFill = Color(0x52787880)`, `accent = Color(0xFFF2F2F7)`, `onAccent = Color(0xFF000000)`, `systemGreen = Color(0xFF30D158)`, `systemOrange = Color(0xFFFF9F0A)`, `systemRed = Color(0xFFFF453A)`
  - `abstract final class AppleTheme`: `static ThemeData dark()`, `static ThemeData light()` (explicit `ColorScheme`, `surfaceTintColor: Colors.transparent`, `splashFactory: NoSplash.splashFactory`, `DividerThemeData(thickness: 0.5, space: 0.5, color: AppleDarkColors.separator)`)

- [ ] **Step 1: Write failing widget/theme tests in `client/test/theme_ios16_test.dart`**

Assert on `AppleTheme.dark()`:
- `scaffoldBackgroundColor == const Color(0xFF000000)`
- `colorScheme.primary == const Color(0xFFF2F2F7)` (monochrome ivory, NOT blue)
- `colorScheme.surface == const Color(0xFF000000)`
- `colorScheme.surfaceContainerLow == const Color(0xFF1C1C1E)`
- `colorScheme.surfaceContainerHighest == const Color(0xFF2C2C2E)`
- `colorScheme.outlineVariant == const Color(0xFF38383A)`
- `splashFactory == NoSplash.splashFactory`

- [ ] **Step 2: Run flutter test to verify failure**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter test test/theme_ios16_test.dart`
Expected: FAIL (`apple_theme.dart` missing).

- [ ] **Step 3: Create `client/lib/shared/apple_theme.dart`, wire into `app.dart`, and update `AppleGlassBar` in `apple_motion.dart`**

Update `AppleGlassBar` dark fill to `AppleDarkColors.secondarySystemBackground.withValues(alpha: 0.82)` and hairline border to `AppleDarkColors.separator` (`0.5dp`). Remove `0xFF0A84FF` / `0xFF007AFF` / `ColorScheme.fromSeed` from `app.dart`.

- [ ] **Step 4: Run flutter test & analyze**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter analyze; flutter test test/theme_ios16_test.dart`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add client/lib/shared/apple_theme.dart client/lib/app/app.dart client/lib/shared/apple_motion.dart client/test/theme_ios16_test.dart
git commit -m "style(client): add 2022 iOS 16 dark mode palette without blue accent"
```

---

### Task 7: Redesign SplitLayout, SessionsPanel, ChatPane & PermissionGateCard to iOS 16 Dark

**Files:**
- Modify: `client/lib/shared/split_layout.dart:35-65`
- Modify: `client/lib/features/sessions/sessions_panel.dart:30-270`
- Modify: `client/lib/features/chat/chat_pane.dart:245-586`
- Modify: `client/lib/features/chat/permission_gate_card.dart:25-165`
- Test: `client/test/split_layout_test.dart`, `client/test/chat_gate_test.dart`, `client/test/theme_ios16_test.dart`

**Interfaces:**
- Consumes (`apple_theme.dart`): `AppleDarkColors`

- [ ] **Step 1: Add failing widget tests verifying no blue/indigo colors remain**

In `client/test/theme_ios16_test.dart`, pump `SessionsPanel` (with ACP & Desktop sessions, one selected) and `ChatPane` (with `UserMessageEntry` and `PermissionEntry`) under `AppleTheme.dark()`. Assert:
- Selected session card uses `#2C2C2E` (not blue `primaryContainer`).
- Desktop/ACP badges use neutral `systemFill` (`#787880`@32%) / `#EBEBF5` text (never `#5E5CE6` indigo or `#0A84FF` blue).
- User chat bubble uses `#2C2C2E` with `#FFFFFF` text.
- Permission card pending badge remains `#FF9F0A`, Approve `#30D158`, Deny `#FF453A`.

- [ ] **Step 2: Run flutter test to verify failure**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter test test/theme_ios16_test.dart`
Expected: FAIL on existing `0xFF5E5CE6` / `primaryContainer` / `colors.primary` user bubble.

- [ ] **Step 3: Update `split_layout.dart`, `sessions_panel.dart`, `chat_pane.dart`, and `permission_gate_card.dart`**

- `split_layout.dart`: `#000000` master & detail canvas, `0.5dp` `#38383A` separator.
- `sessions_panel.dart`: Inset grouped list (`16dp` horizontal margin, `#1C1C1E` card, `#2C2C2E` selected row with `0.5dp` `#48484A` border, uppercase `SESSIONS` section header, neutral `#787880`@32% pill, `#48484A` trailing chevron).
- `chat_pane.dart`: User bubble `#2C2C2E` (radius `18` / `6` tail), assistant prose directly on `#000000` with `#1C1C1E` code blocks, tool & thought cards in `#1C1C1E` + `0.5dp` `#38383A` border, ivory Send button (`#F2F2F7` / `#000000`).
- `permission_gate_card.dart`: `#1C1C1E` container, `0.5dp` `#38383A` (or `#FF9F0A` @45% when pending), Approve `#30D158`, Deny `#2C2C2E` + `#FF453A`.

- [ ] **Step 4: Run all Flutter widget tests & analyzer**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter analyze; flutter test`
Expected: All Flutter tests PASS.

- [ ] **Step 5: Commit**

```bash
git add client/lib/shared/split_layout.dart client/lib/features/sessions/sessions_panel.dart client/lib/features/chat/chat_pane.dart client/lib/features/chat/permission_gate_card.dart client/test/theme_ios16_test.dart
git commit -m "style(client): apply iOS 16 inset-grouped dark aesthetic across workspace UI"
```

---

### Task 8: PairingScreen v2 TLS UI, Test Connection & End-to-End Verification

**Files:**
- Modify: `client/lib/features/pairing/pairing_screen.dart:22-318`
- Test: `client/test/theme_ios16_test.dart`
- Modify: `README.md` (document v2 TLS/Tailscale & Cloudflare Tunnel setup)

**Interfaces:**
- Consumes: `PairingConfigNotifier.pairFromUri`, `BridgeRestClient.health`

- [ ] **Step 1: Write failing widget test for `PairingScreen` TLS toggle & `Test Connection`**

Pump `PairingScreen` under `AppleTheme.dark()`, verify presence of `Use HTTPS / WSS (TLS)` switch, auto-toggling when entering `*.ts.net` or `443`, `Test Connection` button, and inset grouped `#1C1C1E` form container.

- [ ] **Step 2: Run flutter test to verify failure**

Run: `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter test test/theme_ios16_test.dart`
Expected: FAIL (missing TLS switch / Test Connection).

- [ ] **Step 3: Update `pairing_screen.dart` & `README.md`**

- Style `PairingScreen` with iOS 16 inset grouped sections (`BRIDGE ADDRESS`, `TRANSPORT & SECURITY`), `#1C1C1E` surface with `0.5dp` `#38383A` dividers, `Switch.adaptive` (`activeTrackColor: AppleDarkColors.systemGreen`), `Test Connection` probing `/health`, and QR scanning delegating to `pairFromUri` (supporting both `v1` and `v2`).
- Verify zero occurrences of `0xFF0A84FF`, `0xFF007AFF`, `0xFF5E5CE6`, or `ColorScheme.fromSeed` remain across `client/lib/`.

- [ ] **Step 4: Run full Bridge + Client test suites**

Run:
- Bridge (`D:\antigravity remote control\bridge`): `.\.venv\Scripts\ruff.exe check src tests; .\.venv\Scripts\pytest.exe -v`
- Client (`D:\antigravity remote control\client`): `$env:PUB_CACHE = "D:\Caches\pub-cache"; flutter analyze; flutter test`
Expected: 100% PASS on both suites.

- [ ] **Step 5: Commit**

```bash
git add client/lib/features/pairing/pairing_screen.dart client/test/theme_ios16_test.dart README.md
git commit -m "feat(client): add v2 TLS pairing UI and iOS 16 dark grouped form"
```
