# Antigravity Remote Control (iPadOS 17.7.11 MVP) — Architecture & Design Spec

**Date:** 2026-12-06
**Status:** Approved Design (via `/grill-me` + OpenCode Go Multi-Model Review)
**Target Workspace:** `d:\antigravity remote control`

---

## 1. Goal & Scope

Build a **zero-cost ("\$0") MVP ("пробник")** of **Antigravity Remote Control** tailored for **iPadOS 17.7.11**, allowing the user to monitor and drive Antigravity AI coding sessions running on their Windows PC from an iPad without paying for an Apple Developer account (\$99/year), cloud VPS hosting, or extra API keys.

### In Scope (MVP / Пробник)
1. **Windows PC Bridge (`bridge/`):** Python 3.11 FastAPI + WebSocket server listening on `0.0.0.0:8787` (works over local Wi-Fi now and Tailscale IP later with zero code changes).
2. **Hybrid Antigravity Integration:**
   - **Live Interactive Sessions via `agy acp`:** Spawns and supervises `agy acp` (Antigravity ACP Server v1.5.24, JSON-RPC 2.0 over newline-delimited stdio) for streaming tokens, collapsible thoughts, tool call status cards, cancellation, and interactive **Approve / Deny** permission gates.
   - **Desktop Session Sync via `ConversationService`:** Auto-discovers the active Antigravity language server from `%USERPROFILE%\.gemini\antigravity\daemon\hub_*.json` (validating PID liveness and caching with a short TTL), polling `ConversationService` (`ListConversations`, `GetConversation`, `CreateConversation`, `UpdateConversation`) to display desktop sessions alongside ACP sessions.
3. **Reconnect Resilience:** In-memory per-session ring buffer (`max 500 events`) with monotonic `seq` numbers and explicit `pending_permissions` state tracking so iPadOS background WebSocket drops (~30s after screen lock) recover cleanly via `last_seq` replay.
4. **iPadOS 17.7.11 Flutter Client (`client/`):** Split-layout Master-Detail tablet UI (Flutter 3.47.7, Dart 3.13.5), QR code + manual pairing, Bearer token auth, streaming Markdown/thoughts/tool cards, and Approve/Deny gates.
5. **Zero-Cost CI & Distribution (`.github/workflows/`):** Automated `pytest` + `flutter test` on CI, plus `macos-latest` workflow building an **unsigned `.ipa`** (`flutter build ios --release --no-codesign` packaged into `Payload/Runner.app`) for sideloading onto iPadOS 17.7.11 via SideStore / AltStore / Sideloadly.

### Out of Scope (Deferred Post-MVP)
- App Store / TestFlight distribution, APNs push notifications, Keychain Access Groups, iCloud sync (require \$99 Apple Developer Program entitlements).
- Built-in Tailscale / `cloudflared` daemon wrapper inside the bridge.
- Full workspace file browser, git diff viewer, and interactive PTY terminal.

---

## 2. System Architecture

```
+---------------------------------------+          LAN / Tailscale (WS + REST)         +---------------------------------------------+
|        iPad (iPadOS 17.7.11)          |  <==========================================>  |          Windows 11/10 PC (Host)            |
|  Flutter 3.47.7 App (Unsigned .ipa)   |   First-frame Bearer Auth + JSON Envelope      |  bridge/ (Python 3.11, FastAPI, Uvicorn)    |
|                                       |                                                |                                             |
|  - Pairing (QR Scanner / Manual)      |                                                |  - AuthManager (256-bit token + QR)         |
|  - SplitLayout (>=700dp Master-Detail)|                                                |  - SessionRegistry (ACP + Desktop snapshot) |
|    * Left: Sessions & New ACP Session |                                                |  - EventRingBuffer (seq + pending perms)    |
|    * Right: Stream, Thoughts, Tools,  |                                                |  - AcpWorkerSupervisor (agy acp stdio)      |
|      Approve/Deny Gates, Prompt Bar   |                                                |  - DesktopHubClient (hub_*.json + HTTP)   |
+---------------------------------------+                                                +---------------------------------------------+
                                                                                                   |                        |
                                                                                      stdio JSON-RPC|                        | HTTP+JSON (Connect)
                                                                                                   v                        v
                                                                                         [ agy.exe acp ]         [ language_server.exe ]
                                                                                     (workspace-allowlisted)     (localhost:<httpPort>)
```

---

## 3. Global Constraints

- **Target OS:** iPadOS 17.7.11 (`IPHONEOS_DEPLOYMENT_TARGET = 16.0` in `ios/Podfile` and Xcode Runner target; `UIDeviceFamily` supports iPad).
- **Zero-Cost Build:** Client builds with `flutter build ios --release --no-codesign` on GitHub Actions `macos-latest`; NO paid Apple entitlements (no APNs, no App Groups, no `kSecAttrAccessGroup` Keychain sharing).
- **Local Toolchain Versions (Verified on Host):** Python `3.11.18`, Flutter `3.47.7` (stable), Dart `3.13.5`, `agy.exe` (`Antigravity ACP Server v1.5.24`), Node `node.exe`, Git.
- **Disk D: Rule:** All project code, `.venv`, caches, and temporary files reside on `D:\` (`d:\antigravity remote control`), never on `C:\`.
- **iOS `Info.plist` Required Keys:** `NSLocalNetworkUsageDescription`, `NSCameraUsageDescription`, `NSAppTransportSecurity.NSAllowsLocalNetworking = true`, `UIRequiresFullScreen = true`, `UISupportedInterfaceOrientations~ipad` (all 4 orientations), `UIApplicationSupportsIndirectInputEvents = true`.
- **Security Invariants:**
  - Startup generates ephemeral or persisted 256-bit token (`secrets.token_urlsafe(32)`) and prints pairing QR (`antigravity-rc://pair?host=<ip>&port=<port>&token=<token>`).
  - Token verification strictly uses `secrets.compare_digest` on UTF-8 bytes; WebSocket authenticates via first-frame JSON (`{"v": 1, "type": "auth", "token": "..."}`), **never** via URL query parameters.
  - ACP session working directories (`cwd`) are strictly checked against a configured `ALLOWED_WORKSPACES` root list (`os.path.realpath` + `os.path.commonpath`); escapes with `..` or out-of-root paths are rejected with HTTP 403.
  - Subprocesses spawn with `creationflags=subprocess.CREATE_NO_WINDOW` (on Windows), `StreamReader` limit set to `10 * 1024 * 1024` (10 MB), and full process-tree termination (`taskkill /T /F /PID <pid>` on Windows).

---

## 4. API & WebSocket Protocol Contract (`v1`)

### 4.1 REST Endpoints (All require `Authorization: Bearer <token>`, except `GET /health`)
- `GET /health` → `200 {"status": "ok", "acp_available": true, "desktop_hub_available": true}`
- `GET /v1/workspaces` → `200 {"roots": ["D:\\Projects", ...]}`
- `GET /v1/sessions` → `200 {"items": [Session], "revision": int}`
- `POST /v1/sessions/acp` → Body: `{"client_request_id": str, "cwd": str, "prompt": str | null, "model": str | null}` → `201 {"session": Session}` (idempotent by `client_request_id`)
- `POST /v1/sessions/{session_id}/prompt` → Body: `{"client_msg_id": str, "text": str}` → `202 {"accepted": true}` (works for ACP `session/prompt` and Desktop `CreateConversation`/follow-up)
- `POST /v1/sessions/{session_id}/permissions/{request_id}` → Body: `{"decision": "approve" | "deny", "client_request_id": str}` → `200 {"request_id": str, "status": "resolved", "decision": str}` (idempotent & atomic one-shot transition)
- `POST /v1/sessions/{session_id}/cancel` → `204`
- `POST /v1/sessions/{session_id}/close` → `204`
- `POST /v1/sessions/desktop/sync` → `200 {"revision": int, "synced": int}`

`Session` schema:
```json
{
  "session_id": "acp:uuid-or-desktop:id",
  "source": "acp",
  "native_id": "uuid",
  "state": "connecting | ready | running | awaiting_permission | idle | error | closed",
  "title": "string",
  "cwd": "D:\\Projects\\...",
  "updated_at": "2026-12-06T00:00:00Z",
  "pending_permissions": [
    {
      "request_id": "req-1",
      "call_id": "call-1",
      "tool_name": "run_command",
      "description": "git status",
      "args": {},
      "expires_at": "2026-12-06T00:02:00Z"
    }
  ]
}
```

### 4.2 WebSocket Endpoint (`GET /v1/ws`)
1. **First-frame Auth (5s deadline):**
   - Client sends: `{"v": 1, "type": "auth", "token": "<bearer>"}`
   - Server responds: `{"v": 1, "type": "auth_ok"}` or closes with `1008` (Policy Violation).
2. **Subscribe / Replay:**
   - Client sends: `{"v": 1, "type": "subscribe", "session_id": "acp:...", "last_seq": 42}` (or `session_id: null` for global `sessions_sync` only).
   - If `last_seq` is older than the ring buffer's oldest retained `seq`, server sends `{"v": 1, "type": "replay_reset", "session_id": "...", "oldest_seq": N, "pending_permissions": [...]}` so the client reloads via `GET /v1/sessions/{id}` instead of silently missing turns.
   - Otherwise server replays all events with `seq > last_seq` and sends `{"v": 1, "type": "replay_complete", "session_id": "...", "pending_permissions": [...]}`.
3. **Server Event Envelope:**
   ```json
   {"v": 1, "seq": 43, "session_id": "acp:...", "source": "acp", "type": "<event_type>", "data": {}}
   ```
   Event types:
   - `stream_delta`: `{"text": "..."}`
   - `thought`: `{"text": "..."}`
   - `tool_call`: `{"call_id": "...", "name": "...", "args": {}, "status": "running|completed|failed", "output_preview": "..."}`
   - `permission_request`: `{"request_id": "...", "call_id": "...", "tool_name": "...", "description": "...", "args": {}, "expires_at": "..."}`
   - `permission_response`: `{"request_id": "...", "decision": "approve|deny", "status": "resolved|expired"}`
   - `session_state`: `{"state": "..."}`
   - `sessions_sync`: `{"revision": 12, "items": [...]}` (sent with `seq: 0`, non-buffered broadcast)
   - `error`: `{"code": "...", "message": "...", "retryable": true|false}`
4. **Client Commands over WS (carry `client_msg_id` for dedup, never receive `seq`):**
   - `{"v": 1, "type": "input", "client_msg_id": "...", "session_id": "...", "data": {"text": "..."}}`
   - `{"v": 1, "type": "permission_response", "client_msg_id": "...", "session_id": "...", "data": {"request_id": "...", "decision": "approve"|"deny"}}`
   - `{"v": 1, "type": "cancel", "client_msg_id": "...", "session_id": "..."}`

---

## 5. Multi-Model Review Synthesis (OpenCode Go Advisory Panel)

The lead architect consulted 4 OpenCode Go models, resolving tensions as follows:
- **`opencode-go/claude-haiku-5-5` (Flutter & iPadOS UX):** Recommended `web_socket_channel` (15s ping), `mobile_scanner`, `flutter_markdown_plus`, `flutter_riverpod` (no codegen), `shared_preferences`, and `WidgetsBindingObserver.didChangeAppLifecycleState` forced socket reset on `resumed`. Note: Haiku suggested `flutter_secure_storage`, which was **overridden** in favor of `shared_preferences` for the unsigned MVP based on Grok's sideloading entitlement finding.
- **`opencode-go/gpt-6-luna` (Bridge Protocol):** Designed the `revision`-based snapshot for unifying `acp` and `desktop` sessions without duplicate IDs (`(source, native_id)` unique key), idempotent `client_request_id` / `client_msg_id`, and atomic one-shot `permission_request` resolution plus `pending_permissions` reconciliation on reconnect.
- **`opencode-go/deepseek-v4-pro` (Security & Windows Subprocesses):** Enforced first-frame WS auth (no token in URL query), `secrets.compare_digest`, strict `cwd` path-escape checks, `CREATE_NO_WINDOW` + `taskkill /T /F` process-tree cleanup, 10 MB `StreamReader` limit for large ACP JSON-RPC frames, and worker supervisor timeouts (`permission_prompt_timeout`, never auto-approving).
- **`opencode-go/grok-4.7` (CI/CD & Unsigned Sideloading):** Defined the `macos-latest` workflow (`pod install --repo-update` → `flutter build ios --release --no-codesign` → `Payload/Runner.app` zip), flagged `--no-codesign` dropping entitlements (avoiding `kSecAttrAccessGroup` Keychain crashes and fixing `platform :ios, '16.0'`), and defined device-free `pytest` + `flutter test` CI on Windows/Ubuntu.
