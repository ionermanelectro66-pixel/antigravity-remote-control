# Antigravity Remote Control (iPadOS 17.7.11 MVP) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build a zero-cost ("\$0") MVP of **Antigravity Remote Control** consisting of a Python 3.11 Windows bridge (hybrid `agy acp` + `ConversationService`) and a Flutter iPadOS 17.7.11 Split-layout client packaged as an unsigned `.ipa` via GitHub Actions.

**Architecture:** The Windows bridge exposes authenticated REST + a single multiplexed WebSocket (`0.0.0.0:8787`, LAN & Tailscale-ready) backed by an in-memory `seq` ring buffer, an `agy acp` stdio JSON-RPC supervisor, and a `hub_*.json` Desktop `ConversationService` poller. The Flutter client pairs via QR/token, reconnects with `last_seq` on iPadOS wake, and renders a Master-Detail Split-layout for sessions, streaming Markdown/thoughts/tools, and one-shot Approve/Deny gates.

**Tech Stack:** Python 3.11.18 (`fastapi`, `uvicorn[standard]`, `httpx`, `qrcode`, `pydantic`, `pytest`, `pytest-asyncio`), Flutter 3.47.7 / Dart 3.13.5 (`flutter_riverpod`, `web_socket_channel`, `http`, `mobile_scanner`, `flutter_markdown_plus`, `shared_preferences`), GitHub Actions (`macos-latest`, `subosito/flutter-action@v2`).

**Spec:** `docs/superpowers/specs/2026-12-06-antigravity-remote-control-design.md`

---

## Global Constraints

- Target OS: iPadOS 17.7.11 (`IPHONEOS_DEPLOYMENT_TARGET = 16.0` in `ios/Podfile` and Xcode Runner target; `UIDeviceFamily` supports iPad).
- Zero-Cost Build: Client builds with `flutter build ios --release --no-codesign` on GitHub Actions `macos-latest`; NO paid Apple entitlements (no APNs, no App Groups, no `kSecAttrAccessGroup` Keychain sharing).
- Host Toolchain: Python `3.11.18`, Flutter `3.47.7` (stable), Dart `3.13.5`, `agy.exe` (`Antigravity ACP Server v1.5.24`), Git.
- Disk D: Rule: All project files, `.venv`, caches, and temporary artifacts stay on `D:\` (`d:\antigravity remote control`), never on `C:\`.
- Required `Info.plist` Keys: `NSLocalNetworkUsageDescription`, `NSCameraUsageDescription`, `NSAppTransportSecurity.NSAllowsLocalNetworking = true`, `UIRequiresFullScreen = true`, `UISupportedInterfaceOrientations~ipad` (all 4 orientations), `UIApplicationSupportsIndirectInputEvents = true`.
- Security Invariants: 256-bit Bearer token (`secrets.token_urlsafe(32)`), `secrets.compare_digest` on UTF-8 bytes, first-frame WebSocket auth (no `?token=` in URL), `ALLOWED_WORKSPACES` path-escape guard, Windows `CREATE_NO_WINDOW`, 10 MB `StreamReader` limit, and `taskkill /T /F /PID` process-tree cleanup.

## Review Focus

1. **Stale `last_seq` eviction & unauthenticated WS handshake (Tasks 2 & 5):** When iPadOS wakes with `last_seq` older than the ring buffer or sends bad/delayed first-frame auth, the server must emit `replay_reset` with `pending_permissions` or close with `1008` within 5s.
2. **Workspace path traversal on ACP creation (Tasks 1 & 5):** Requests passing `cwd` with `..` or outside `ALLOWED_WORKSPACES` must return HTTP `403` before spawning `agy`.
3. **Duplicate or hung permission gate (Tasks 2 & 4):** Double-tapping Approve/Deny or replaying after reconnect must resolve atomically once (`resolved`), and unanswered prompts must emit `permission_prompt_timeout` without auto-approving.
4. **Oversized >64 KB ACP JSON-RPC frames & stale `hub_*.json` PIDs (Tasks 3 & 4):** Large ACP diffs/outputs must parse cleanly under the 10 MB `StreamReader` cap, and dead `hub_*.json` entries must degrade gracefully (`desktop_hub_available: false`).
5. **iPadOS 17.7.11 permission/sideload traps (Tasks 6, 7, 8):** Denied Local Network or missing camera permission must surface actionable UI errors (no silent hang/crash), and the CI `.ipa` must contain `Payload/Runner.app` with `--no-codesign`.

---

## File Map

- `bridge/pyproject.toml` — Python 3.11 package & pytest dependencies.
- `bridge/src/bridge/config.py` — `BridgeConfig` (env/CLI settings, `ALLOWED_WORKSPACES`, port `8787`, buffer size `500`, timeouts).
- `bridge/src/bridge/auth.py` — Token generation/persistence, `verify_token`, `validate_workspace_path`, QR URI builder & ASCII printer.
- `bridge/src/bridge/models.py` — Pydantic v2 schemas (`Session`, `PendingPermission`, `WsEnvelope`, REST request/response models).
- `bridge/src/bridge/ring_buffer.py` — Per-session bounded `seq` ring buffer (`EventRingBuffer`) with `replay_since` / eviction signal.
- `bridge/src/bridge/registry.py` — `SessionRegistry` unifying `acp` & `desktop` sessions by `(source, native_id)`, snapshot `revision`, idempotency cache, and atomic permission transitions.
- `bridge/src/bridge/desktop_hub.py` — `DesktopHubClient` discovering `%USERPROFILE%\.gemini\antigravity\daemon\hub_*.json`, PID liveness probe, `ConversationService` Connect HTTP+JSON calls.
- `bridge/src/bridge/acp_worker.py` — `AcpWorker` & `AcpSupervisor` managing `agy acp` stdio JSON-RPC (`initialize`, `session/new`, `session/prompt`, `session/cancel`, permission prompts, Windows tree kill).
- `bridge/src/bridge/ws_hub.py` — `WsHub` managing authenticated WS connections, subscriptions, `replay_reset`/`replay_complete`, and fan-out broadcasts.
- `bridge/src/bridge/app.py` — FastAPI application factory, REST endpoints, Bearer middleware, `/v1/ws` endpoint, lifespan hooks.
- `bridge/src/bridge/main.py` — Uvicorn CLI entrypoint printing local/Tailscale URLs and terminal QR code.
- `bridge/tests/` — `test_auth.py`, `test_ring_buffer_registry.py`, `test_desktop_hub.py`, `test_acp_worker.py`, `test_app_ws.py`.
- `client/pubspec.yaml` — Flutter dependencies (`flutter_riverpod`, `web_socket_channel`, `http`, `mobile_scanner`, `flutter_markdown_plus`, `shared_preferences`).
- `client/ios/Runner/Info.plist` & `client/ios/Podfile` — iPadOS 17.7.11 permissions, orientations, and `platform :ios, '16.0'`.
- `client/lib/` — `core/`, `domain/`, `data/`, `state/`, `shared/split_layout.dart`, `features/pairing/`, `features/sessions/`, `features/chat/`.
- `client/test/` — Unit and widget tests (`protocol_test.dart`, `bridge_socket_test.dart`, `split_layout_test.dart`, `chat_gate_test.dart`).
- `.github/workflows/ci.yml` & `.github/workflows/build-ios-ipa.yml` — Automated tests + unsigned `.ipa` builder.
- `README.md` — Setup, Tailscale & SideStore/Sideloadly runbook.

---

### Task 1: Bridge Scaffold, Config & Security Primitives

**Files:**
- Create: `bridge/pyproject.toml`
- Create: `bridge/src/bridge/__init__.py`
- Create: `bridge/src/bridge/config.py`
- Create: `bridge/src/bridge/auth.py`
- Test: `bridge/tests/test_auth.py`

**Interfaces:**
- Produces (`config.py`):
  - `class BridgeConfig(BaseSettings)` with `host: str = "0.0.0.0"`, `port: int = 8787`, `allowed_workspaces: list[Path]`, `token_file: Path`, `ring_buffer_size: int = 500`, `acp_request_timeout_s: float = 60.0`, `permission_timeout_s: float = 300.0`, `agy_binary: str = "agy"`
- Produces (`auth.py`):
  - `load_or_create_token(token_file: Path) -> str`
  - `verify_token(provided: str, expected: str) -> bool`
  - `validate_workspace_path(candidate: str, allowed_roots: list[Path]) -> Path` (raises `WorkspaceForbiddenError`)
  - `build_pairing_uri(host: str, port: int, token: str) -> str`

- [ ] **Step 1: Create `bridge/pyproject.toml` and virtual environment on `D:`**

Create `bridge/pyproject.toml` with Python `>=3.11`, dependencies (`fastapi`, `uvicorn[standard]`, `httpx`, `pydantic>=2`, `pydantic-settings`, `qrcode`), dev dependencies (`pytest`, `pytest-asyncio`, `ruff`), and `pytest` `pythonpath = ["src"]`.
Run on `D:`: `python -m venv D:\antigravity remote control\bridge\.venv` (with `PIP_CACHE_DIR=D:\Caches\pip`) and `pip install -e ".[dev]"`.

- [ ] **Step 2: Write failing tests in `bridge/tests/test_auth.py`**

```python
from pathlib import Path
import pytest
from bridge.auth import (
    WorkspaceForbiddenError,
    build_pairing_uri,
    load_or_create_token,
    validate_workspace_path,
    verify_token,
)

def test_token_generation_and_constant_time_verify(tmp_path: Path):
    token_path = tmp_path / "token.txt"
    t1 = load_or_create_token(token_path)
    t2 = load_or_create_token(token_path)
    assert t1 == t2
    assert len(t1) >= 40
    assert verify_token(t1, t1) is True
    assert verify_token(t1 + "x", t1) is False
    assert verify_token("", t1) is False

def test_validate_workspace_allows_subdir_and_blocks_escape(tmp_path: Path):
    root = tmp_path / "projects"
    sub = root / "my-app"
    outside = tmp_path / "secrets"
    sub.mkdir(parents=True)
    outside.mkdir(parents=True)

    assert validate_workspace_path(str(sub), [root]) == sub.resolve()
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(sub / ".." / ".." / "secrets"), [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(outside), [root])

def test_pairing_uri_format():
    uri = build_pairing_uri("192.168.1.50", 8787, "abc_123")
    assert uri == "antigravity-rc://pair?host=192.168.1.50&port=8787&token=abc_123"
```

- [ ] **Step 3: Run tests to verify failure**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_auth.py -v`
Expected: FAIL (`ModuleNotFoundError: No module named 'bridge'`).

- [ ] **Step 4: Implement `bridge/src/bridge/config.py` and `bridge/src/bridge/auth.py`**

- In `config.py`, define `BridgeConfig` defaulting `allowed_workspaces` to `[Path(r"D:\Projects"), Path(r"D:\antigravity remote control")]` and `token_file` to `Path(r"D:\antigravity remote control\bridge\.bridge_token")`.
- In `auth.py`:
  - `load_or_create_token` generates `secrets.token_urlsafe(32)` if `token_file` does not exist and persists it cleanly.
  - `verify_token` compares `provided.encode("utf-8")` and `expected.encode("utf-8")` via `secrets.compare_digest`.
  - `validate_workspace_path` resolves `candidate` and each root with `Path.resolve()`, checks `os.path.commonpath([str(resolved_candidate), str(resolved_root)]) == str(resolved_root)` and `resolved_candidate.is_dir()`, raising `WorkspaceForbiddenError` otherwise.
  - `build_pairing_uri` returns URL-encoded `antigravity-rc://pair?host=...&port=...&token=...`.

- [ ] **Step 5: Run tests to verify pass and commit**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_auth.py -v`
Expected: 3 passed.
Commit: `git add bridge/pyproject.toml bridge/src/bridge/__init__.py bridge/src/bridge/config.py bridge/src/bridge/auth.py bridge/tests/test_auth.py && git commit -m "feat(bridge): add config, bearer auth, and workspace allowlist"`

---

### Task 2: Protocol Models, Event Ring Buffer & Session Registry

**Files:**
- Create: `bridge/src/bridge/models.py`
- Create: `bridge/src/bridge/ring_buffer.py`
- Create: `bridge/src/bridge/registry.py`
- Test: `bridge/tests/test_ring_buffer_registry.py`

**Interfaces:**
- Consumes: none (domain layer).
- Produces (`models.py`):
  - `SessionSource = Literal["acp", "desktop"]`
  - `SessionState = Literal["connecting", "ready", "running", "awaiting_permission", "idle", "error", "closed"]`
  - `PendingPermission`, `SessionView`, `WsEnvelope`, `CreateAcpSessionRequest`, `PromptRequest`, `PermissionDecisionRequest`
- Produces (`ring_buffer.py`):
  - `class EventRingBuffer`: `append(session_id: str, source: SessionSource, event_type: str, data: dict) -> WsEnvelope`, `replay_since(session_id: str, last_seq: int) -> tuple[bool, int, list[WsEnvelope]]` (returns `(evicted, oldest_seq, events)`)
- Produces (`registry.py`):
  - `class SessionRegistry`: `upsert_session(...) -> SessionView`, `list_sessions() -> list[SessionView]`, `get_session(session_id: str) -> SessionView | None`, `register_permission(session_id: str, perm: PendingPermission) -> None`, `resolve_permission(session_id: str, request_id: str, decision: Literal["approve", "deny"], client_request_id: str) -> tuple[bool, PendingPermission]`

- [ ] **Step 1: Write failing tests in `bridge/tests/test_ring_buffer_registry.py`**

```python
import pytest
from bridge.models import PendingPermission
from bridge.registry import PermissionAlreadyResolvedError, SessionRegistry
from bridge.ring_buffer import EventRingBuffer

def test_ring_buffer_replay_and_eviction():
    buf = EventRingBuffer(max_events=3)
    e1 = buf.append("acp:1", "acp", "stream_delta", {"text": "a"})
    e2 = buf.append("acp:1", "acp", "stream_delta", {"text": "b"})
    e3 = buf.append("acp:1", "acp", "stream_delta", {"text": "c"})
    e4 = buf.append("acp:1", "acp", "stream_delta", {"text": "d"})

    assert [e.seq for e in (e1, e2, e3, e4)] == [1, 2, 3, 4]
    evicted, oldest, items = buf.replay_since("acp:1", last_seq=2)
    assert evicted is False
    assert [i.seq for i in items] == [3, 4]

    evicted, oldest, items = buf.replay_since("acp:1", last_seq=0)
    assert evicted is True
    assert oldest == 2
    assert items == []

def test_registry_upsert_and_atomic_permission():
    reg = SessionRegistry()
    s1 = reg.upsert_session(source="desktop", native_id="conv-1", state="idle", title="One")
    s2 = reg.upsert_session(source="desktop", native_id="conv-1", state="running", title="One updated")
    assert s1.session_id == s2.session_id
    assert len(reg.list_sessions()) == 1
    assert reg.revision == 2

    acp_s = reg.upsert_session(source="acp", native_id="conv-1", state="awaiting_permission", title="ACP")
    assert acp_s.session_id != s1.session_id

    perm = PendingPermission(request_id="r1", call_id="c1", tool_name="run_command", description="ls", args={})
    reg.register_permission(acp_s.session_id, perm)
    changed, resolved = reg.resolve_permission(acp_s.session_id, "r1", "approve", "creq-1")
    assert changed is True
    assert resolved.decision == "approve"

    # Idempotent replay with same client_request_id
    changed_again, _ = reg.resolve_permission(acp_s.session_id, "r1", "approve", "creq-1")
    assert changed_again is False

    # Conflicting decision raises PermissionAlreadyResolvedError
    with pytest.raises(PermissionAlreadyResolvedError):
        reg.resolve_permission(acp_s.session_id, "r1", "deny", "creq-2")
```

- [ ] **Step 2: Run tests to verify failure**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_ring_buffer_registry.py -v`
Expected: FAIL (`ModuleNotFoundError`).

- [ ] **Step 3: Implement `models.py`, `ring_buffer.py`, and `registry.py`**

- In `models.py`, define Pydantic v2 models matching Spec Section 4 exactly.
- In `ring_buffer.py`, store `collections.deque(maxlen=max_events)` + monotonic `_seq` counter per `session_id`; when `last_seq > 0` (or `last_seq == 0` after eviction) check `last_seq < oldest_retained - 1` so evicted cursors signal `evicted=True`.
- In `registry.py`, index by `(source, native_id)` with deterministic `session_id = f"{source}:{native_id}"`, increment `revision` on mutations, and use an `asyncio.Lock` or synchronous atomic dictionary transition for `resolve_permission` keyed by `(session_id, request_id)` and `client_request_id`.

- [ ] **Step 4: Run tests to verify pass and commit**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_ring_buffer_registry.py -v`
Expected: PASS.
Commit: `git add bridge/src/bridge/models.py bridge/src/bridge/ring_buffer.py bridge/src/bridge/registry.py bridge/tests/test_ring_buffer_registry.py && git commit -m "feat(bridge): add protocol models, seq ring buffer, and session registry"`

---

### Task 3: Antigravity Desktop Hub Client (`ConversationService`)

**Files:**
- Create: `bridge/src/bridge/desktop_hub.py`
- Test: `bridge/tests/test_desktop_hub.py`

**Interfaces:**
- Consumes: `models.SessionView`
- Produces (`desktop_hub.py`):
  - `class HubEndpoint(BaseModel)`: `pid: int`, `http_port: int`, `csrf_token: str`, `ls_version: str`
  - `class DesktopHubClient`: `discover(force: bool = False) -> HubEndpoint | None`, `list_conversations(page_size: int = 20) -> list[dict]`, `create_conversation(prompt: str, title: str | None = None, project_id: str | None = None) -> dict`, `is_available() -> bool`

- [ ] **Step 1: Write failing tests in `bridge/tests/test_desktop_hub.py`**

```python
import json
from pathlib import Path
import httpx
import pytest
from bridge.desktop_hub import DesktopHubClient

@pytest.mark.asyncio
async def test_discover_ignores_stale_pid_and_picks_live(tmp_path: Path):
    (tmp_path / "hub_1111.json").write_text(json.dumps({
        "pid": 999999, "httpPort": 1111, "httpsPort": 1112, "lsVersion": "2.38.0", "csrfToken": "dead"
    }))
    (tmp_path / "hub_2222.json").write_text(json.dumps({
        "pid": 4242, "httpPort": 2222, "httpsPort": 2223, "lsVersion": "2.38.0", "csrfToken": "live-csrf"
    }))

    client = DesktopHubClient(daemon_dir=tmp_path, pid_alive_fn=lambda pid: pid == 4242)
    ep = client.discover()
    assert ep is not None
    assert ep.http_port == 2222
    assert ep.csrf_token == "live-csrf"

@pytest.mark.asyncio
async def test_list_conversations_connect_headers_and_graceful_unavailable(tmp_path: Path):
    captured = {}
    def handler(request: httpx.Request) -> httpx.Response:
        captured["headers"] = dict(request.headers)
        captured["url"] = str(request.url)
        return httpx.Response(200, json={"conversations": [{"id": "c1", "state": {"summary": "Hello", "runState": "RUN_STATE_IDLE"}}]})

    (tmp_path / "hub_5000.json").write_text(json.dumps({
        "pid": 4242, "httpPort": 5000, "httpsPort": 5001, "lsVersion": "2.38.0", "csrfToken": "tok-1"
    }))
    transport = httpx.MockTransport(handler)
    client = DesktopHubClient(daemon_dir=tmp_path, pid_alive_fn=lambda pid: pid == 4242, transport=transport)
    convs = await client.list_conversations()
    assert len(convs) == 1
    assert captured["headers"]["connect-protocol-version"] == "1"
    assert captured["headers"]["x-antigravity-csrf-token"] == "tok-1"
    assert captured["url"].endswith("/product.v1.ConversationService/ListConversations")

    # Missing daemon dir returns [] cleanly
    empty_client = DesktopHubClient(daemon_dir=tmp_path / "missing")
    assert await empty_client.list_conversations() == []
    assert empty_client.is_available() is False
```

- [ ] **Step 2: Run tests to verify failure**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_desktop_hub.py -v`
Expected: FAIL.

- [ ] **Step 3: Implement `bridge/src/bridge/desktop_hub.py`**

- Scan `daemon_dir.glob("hub_*.json")`, parse `pid`, `httpPort`, `csrfToken`, `lsVersion`, verify PID liveness (Windows `OpenProcess` / `os.kill(pid, 0)` fallback via injectable `pid_alive_fn`), and cache endpoint with a 5-second TTL.
- Send Connect HTTP+JSON `POST` requests to `http://127.0.0.1:{http_port}/product.v1.ConversationService/{Method}` with `Content-Type: application/json`, `Connect-Protocol-Version: 1`, `x-antigravity-csrf-token: <csrf_token>`. Return `[]` / raise `DesktopHubUnavailableError` cleanly when no live hub exists.

- [ ] **Step 4: Run tests to verify pass and commit**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_desktop_hub.py -v`
Expected: PASS.
Commit: `git add bridge/src/bridge/desktop_hub.py bridge/tests/test_desktop_hub.py && git commit -m "feat(bridge): add Antigravity Desktop hub discovery and ConversationService client"`

---

### Task 4: ACP Worker & Process Supervisor (`agy acp`)

**Files:**
- Create: `bridge/src/bridge/acp_worker.py`
- Test: `bridge/tests/test_acp_worker.py`

**Interfaces:**
- Consumes: `EventRingBuffer`, `SessionRegistry`, `PendingPermission`
- Produces (`acp_worker.py`):
  - `class AcpWorker`: `start() -> None`, `send_prompt(text: str) -> None`, `respond_permission(request_id: str, decision: Literal["approve", "deny"]) -> None`, `cancel() -> None`, `close() -> None`
  - `class AcpSupervisor`: `create_session(cwd: Path, initial_prompt: str | None, model: str | None, client_request_id: str) -> SessionView`, `get_worker(session_id: str) -> AcpWorker | None`, `shutdown_all() -> None`

- [ ] **Step 1: Write failing tests in `bridge/tests/test_acp_worker.py`**

Write a small fake ACP script (`tests/fake_acp.py` or inline `sys.executable -c ...`) that speaks newline-delimited JSON-RPC 2.0 over stdio:
- Test 1 (`test_acp_initialize_prompt_stream_and_large_frame`): Fake ACP handles `initialize` + `session/new` + `session/prompt`, emits a >128 KB JSON notification line (verifying `StreamReader` handles >64 KB frames without `LimitOverrunError`), a thought event, and a `session/prompt` result. Assert `EventRingBuffer` captures all events in order.
- Test 2 (`test_acp_permission_gate_approve_and_timeout`): Fake ACP sends a JSON-RPC server request for permission; assert `SessionRegistry` marks session `awaiting_permission` with `pending_permissions`, `respond_permission("approve")` unblocks the fake ACP and clears the pending gate, and an unanswered permission prompt past `permission_timeout_s=0.1` emits an `error` event with `code == "permission_prompt_timeout"` without auto-approving.
- Test 3 (`test_acp_worker_clean_shutdown`): Closing the worker terminates the subprocess cleanly.

- [ ] **Step 2: Run tests to verify failure**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_acp_worker.py -v`
Expected: FAIL.

- [ ] **Step 3: Implement `bridge/src/bridge/acp_worker.py`**

- Spawn `asyncio.create_subprocess_exec` with `limit=10 * 1024 * 1024` (10 MB) and on Windows `creationflags=subprocess.CREATE_NO_WINDOW`.
- On `close()`, terminate process tree (`taskkill /T /F /PID <pid>` on `sys.platform == "win32"`, else `proc.terminate()`/`kill()`).
- Implement newline-delimited JSON-RPC 2.0 reader loop dispatching:
  - Responses matching pending `id` futures (with `acp_request_timeout_s` deadline).
  - Notifications (`session/update` streaming text deltas, thoughts, tool calls) -> `EventRingBuffer.append(...)` + notify `on_event` callback.
  - Incoming server requests (permission prompt) -> register `PendingPermission`, schedule `permission_timeout_s` watchdog that emits `permission_prompt_timeout` error if unresolved, and write JSON-RPC response only when `respond_permission` is called.

- [ ] **Step 4: Run tests to verify pass and commit**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_acp_worker.py -v`
Expected: PASS.
Commit: `git add bridge/src/bridge/acp_worker.py bridge/tests/test_acp_worker.py && git commit -m "feat(bridge): add agy acp JSON-RPC worker and Windows process supervisor"`

---

### Task 5: FastAPI Gateway, Multiplexed WebSocket Hub & CLI Entrypoint

**Files:**
- Create: `bridge/src/bridge/ws_hub.py`
- Create: `bridge/src/bridge/app.py`
- Create: `bridge/src/bridge/main.py`
- Test: `bridge/tests/test_app_ws.py`

**Interfaces:**
- Consumes: `BridgeConfig`, `auth`, `SessionRegistry`, `EventRingBuffer`, `DesktopHubClient`, `AcpSupervisor`
- Produces (`app.py`): `create_app(config: BridgeConfig, ...) -> FastAPI`
- Produces (`ws_hub.py`): `class WsHub`: `broadcast_session_event(env: WsEnvelope)`, `broadcast_sessions_sync(revision: int, items: list[SessionView])`

- [ ] **Step 1: Write failing tests in `bridge/tests/test_app_ws.py`**

Using FastAPI `TestClient` (and mocked `AcpSupervisor` + `DesktopHubClient`):
- `test_rest_requires_bearer_token_and_health_is_public`: `GET /health` returns 200 without auth; `GET /v1/sessions` returns 401 without Bearer token and 200 with valid token.
- `test_create_acp_session_rejects_path_escape`: `POST /v1/sessions/acp` with `cwd: "../../Windows"` returns 403.
- `test_ws_first_frame_auth_rejects_bad_token_and_timeout`: Sending wrong token closes WS with `1008`; connecting without sending auth closes with `1008`.
- `test_ws_subscribe_replay_and_eviction_reset`: Subscribe with `last_seq=1` replays events `2..N` and sends `replay_complete` with `pending_permissions`; subscribe with evicted `last_seq` sends `replay_reset`.
- `test_ws_permission_response_dedup`: Sending `permission_response` over WS resolves permission once and emits `permission_response` event.

- [ ] **Step 2: Run tests to verify failure**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests\test_app_ws.py -v`
Expected: FAIL.

- [ ] **Step 3: Implement `ws_hub.py`, `app.py`, and `main.py`**

- `ws_hub.py`: Manages connected sockets, subscriptions (`session_id` filter), `replay_reset` / `replay_complete` framing, and `client_msg_id` deduplication cache.
- `app.py`: Exposes all Spec Section 4.1 REST routes and `/v1/ws` (with 5-second `asyncio.wait_for` on first-frame `auth`), starts a background Desktop sync task (`ConversationService` polling every 3s when clients are connected), and cleans up `AcpSupervisor` in `lifespan`.
- `main.py`: Loads `BridgeConfig`, generates/loads token, detects LAN IP (and Tailscale IP if `100.64.0.0/10` interface exists), prints pairing URL + terminal ASCII QR code via `qrcode`, and launches `uvicorn`.

- [ ] **Step 4: Run full Python test suite and commit**

Run: `bridge\.venv\Scripts\pytest.exe bridge\tests -v`
Expected: All tests PASS.
Commit: `git add bridge/src/bridge/ws_hub.py bridge/src/bridge/app.py bridge/src/bridge/main.py bridge/tests/test_app_ws.py && git commit -m "feat(bridge): add FastAPI REST/WebSocket gateway and QR pairing CLI"`

---

### Task 6: Flutter iPadOS Client Scaffold, iOS Plist & Protocol/Socket Layer

**Files:**
- Create: `client/pubspec.yaml`
- Create: `client/ios/Runner/Info.plist`
- Create: `client/ios/Podfile`
- Create: `client/lib/core/config.dart`
- Create: `client/lib/domain/models.dart`
- Create: `client/lib/data/pairing_store.dart`
- Create: `client/lib/data/bridge_client.dart`
- Create: `client/lib/data/bridge_socket.dart`
- Test: `client/test/protocol_test.dart`
- Test: `client/test/bridge_socket_test.dart`

**Interfaces:**
- Produces (`domain/models.dart`): `PairingConfig`, `SessionItem`, `ChatEvent`, `PendingPermission`, `ConnectionPhase`
- Produces (`data/bridge_client.dart`): `BridgeRestClient` (REST calls with `Authorization: Bearer <token>`, clean error mapping for Local Network timeouts)
- Produces (`data/bridge_socket.dart`): `BridgeSocket` (injectable `WebSocketChannel` factory for testing, first-frame `auth`, `subscribe(sessionId, lastSeq)`, 15s ping, `AppLifecycleState.resumed` forced reconnect, `last_seq` cursor updated only after event processing)

- [ ] **Step 1: Scaffold Flutter app & configure `pubspec.yaml` and iPadOS 17.7.11 iOS config**

Run `flutter create --org dev.antigravity --platforms=ios,windows client` inside `d:\antigravity remote control` (note: Windows platform enables fast local UI debugging on the user's PC, while `ios/` targets iPadOS 17.7.11).
Update `client/pubspec.yaml` with `flutter_riverpod`, `web_socket_channel`, `http`, `mobile_scanner`, `flutter_markdown_plus`, `shared_preferences`.
Configure `client/ios/Podfile` (`platform :ios, '16.0'`) and `client/ios/Runner/Info.plist` with all required Global Constraints keys (`NSLocalNetworkUsageDescription`, `NSCameraUsageDescription`, `NSAppTransportSecurity.NSAllowsLocalNetworking`, `UIRequiresFullScreen`, `UISupportedInterfaceOrientations~ipad`, `UIApplicationSupportsIndirectInputEvents`).

- [ ] **Step 2: Write failing Dart tests in `client/test/protocol_test.dart` and `client/test/bridge_socket_test.dart`**

- `protocol_test.dart`: Assert parsing of `antigravity-rc://pair?host=...&port=...&token=...` URI, `SessionItem` JSON with `pending_permissions`, and `WsEnvelope` events (`stream_delta`, `thought`, `tool_call`, `permission_request`, `replay_reset`).
- `bridge_socket_test.dart`: Inject a fake `StreamChannel` / `WebSocketChannel`, verify `BridgeSocket.connect()` sends `{"v":1,"type":"auth","token":...}` as the very first frame (never in URL query), sends `subscribe` with `last_seq`, advances `lastSeq` only after yielding events, and triggers full session reload callback on `replay_reset`.

- [ ] **Step 3: Run tests to verify failure**

Run: `flutter test test/protocol_test.dart test/bridge_socket_test.dart` (from `client/`)
Expected: FAIL.

- [ ] **Step 4: Implement `domain/models.dart`, `data/pairing_store.dart`, `data/bridge_client.dart`, and `data/bridge_socket.dart`**

Keep `data/` completely decoupled from Flutter UI widgets; use `shared_preferences` in `PairingStore` (no Keychain access-group entitlements needed for unsigned sideload).

- [ ] **Step 5: Run tests to verify pass and commit**

Run: `flutter test test/protocol_test.dart test/bridge_socket_test.dart`
Expected: PASS.
Commit: `git add client/ && git commit -m "feat(client): scaffold Flutter iPadOS app, Info.plist, models, and WS client"`

---

### Task 7: Flutter State Providers & iPadOS 17.7.11 Split-Layout UI

**Files:**
- Create: `client/lib/main.dart`
- Create: `client/lib/app/app.dart`
- Create: `client/lib/state/providers.dart`
- Create: `client/lib/shared/split_layout.dart`
- Create: `client/lib/features/pairing/pairing_screen.dart`
- Create: `client/lib/features/sessions/sessions_panel.dart`
- Create: `client/lib/features/chat/chat_pane.dart`
- Create: `client/lib/features/chat/permission_gate_card.dart`
- Test: `client/test/split_layout_test.dart`
- Test: `client/test/chat_gate_test.dart`

**Interfaces:**
- Consumes: `BridgeRestClient`, `BridgeSocket`, `PairingStore`, `domain/models.dart`
- Produces: Riverpod `StateNotifier`s (`connectionProvider`, `sessionsProvider`, `chatProvider`) and responsive `SplitLayout` (`>= 700dp` two-column Master-Detail for iPad landscape/portrait; single-pane drawer fallback on narrow widths).

- [ ] **Step 1: Write failing widget tests in `client/test/split_layout_test.dart` and `client/test/chat_gate_test.dart`**

- `split_layout_test.dart`: Pump `SplitLayout` at iPad dimensions (`1024x768` and `768x1024`) and assert both `master` and `detail` panes render side-by-side simultaneously; pump at `390x844` and assert narrow navigation mode.
- `chat_gate_test.dart`: Pump `ChatPane` with an active `PendingPermission`, tap `Approve`, assert `BridgeRestClient`/`BridgeSocket` receives exactly one `approve` command and disables duplicate taps while resolving; also verify Local Network error banner renders an actionable retry message when connection fails.

- [ ] **Step 2: Run tests to verify failure**

Run: `flutter test test/split_layout_test.dart test/chat_gate_test.dart`
Expected: FAIL.

- [ ] **Step 3: Implement state providers, Split-layout, Pairing (QR + manual), Sessions Panel, and Chat Pane**

- Wire `WidgetsBindingObserver` in `app.dart` to trigger `BridgeSocket.reconnect()` on `AppLifecycleState.resumed`.
- In `pairing_screen.dart`, support both `mobile_scanner` QR parsing (`antigravity-rc://pair?...`) with camera-denied fallback message and manual `host / port / token` entry.
- In `sessions_panel.dart`, display ACP and Desktop sessions clearly badged (`ACP` vs `Desktop`), plus "New ACP Session" workspace picker modal (`GET /v1/workspaces`).
- In `chat_pane.dart`, render streaming Markdown (`flutter_markdown_plus`), collapsible `ExpansionTile` thoughts, tool-call status chips, `PermissionGateCard` (Approve / Deny), and prompt bar with Stop/Cancel button.

- [ ] **Step 4: Run all Flutter tests + `flutter analyze` and commit**

Run: `flutter analyze && flutter test` (from `client/`)
Expected: No analyzer errors, all tests PASS.
Commit: `git add client/lib client/test && git commit -m "feat(client): add Riverpod state, iPad SplitLayout, pairing, and chat UI"`

---

### Task 8: GitHub Actions CI, Unsigned `.ipa` Builder & Sideload Runbook

**Files:**
- Create: `.github/workflows/ci.yml`
- Create: `.github/workflows/build-ios-ipa.yml`
- Create: `README.md`

- [ ] **Step 1: Create `.github/workflows/ci.yml`**

Run on `push` / `pull_request`:
- Job `bridge-test` (`ubuntu-latest` or `windows-latest`, Python `3.11`): `pip install -e ".[dev]"` in `bridge/` and `pytest -v`.
- Job `client-test` (`ubuntu-latest`, `subosito/flutter-action@v2` with `flutter-version: '3.47.7'`): `flutter pub get`, `flutter analyze`, `flutter test` in `client/`.

- [ ] **Step 2: Create `.github/workflows/build-ios-ipa.yml`**

Run on `workflow_dispatch` or `v*` tags on `macos-latest`:
1. `actions/checkout@v4`
2. `subosito/flutter-action@v2` (`channel: stable`, `flutter-version: '3.47.7'`, `cache: true`)
3. `flutter pub get` (in `client/`)
4. `cd client/ios && pod install --repo-update`
5. `flutter build ios --release --no-codesign` (in `client/`)
6. Package `build/ios/iphoneos/Runner.app` into `Payload/Runner.app` and `zip -r -y AntigravityRemote-unsigned.ipa Payload`
7. `actions/upload-artifact@v4` uploading `AntigravityRemote-unsigned.ipa`

- [ ] **Step 3: Create `README.md` with Windows bridge start, Tailscale, and SideStore/Sideloadly instructions**

Document: starting `bridge`, scanning QR on iPadOS 17.7.11, sideloading `AntigravityRemote-unsigned.ipa` via SideStore or Sideloadly (noting 7-day free-account refresh and Bundle ID stability), and switching to Tailscale IP for away-from-home access.

- [ ] **Step 4: Validate YAML syntax and run final verification across `bridge/` and `client/`**

Run:
- `python -c "import pathlib, yaml"` (or validate workflow files parse cleanly)
- `bridge\.venv\Scripts\pytest.exe bridge\tests -v`
- `flutter analyze && flutter test` (inside `client/`)
Commit: `git add .github/workflows/ci.yml .github/workflows/build-ios-ipa.yml README.md && git commit -m "ci: add automated test workflow, unsigned iOS ipa build, and README"`
