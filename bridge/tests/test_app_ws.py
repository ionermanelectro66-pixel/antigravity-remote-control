from __future__ import annotations

import asyncio
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from bridge.acp_worker import AcpSupervisor
from bridge.app import create_app
from bridge.config import BridgeConfig
from bridge.models import PendingPermission, PermissionDecision, SessionView, WsEnvelope
from bridge.registry import SessionRegistry
from bridge.ring_buffer import EventRingBuffer
from bridge.ws_hub import WsHub


class FakeAcpWorker:
    """In-memory fake AcpWorker for FastAPI REST/WS gateway tests."""

    def __init__(
        self,
        *,
        native_id: str,
        cwd: Path,
        registry: SessionRegistry,
        ring_buffer: EventRingBuffer,
        on_event: Any,
    ) -> None:
        self.native_id = native_id
        self.session_id = registry.make_session_id("acp", native_id)
        self.cwd = cwd
        self._registry = registry
        self._ring_buffer = ring_buffer
        self._on_event = on_event
        self.prompts: list[str] = []
        self.permission_calls: list[tuple[str, PermissionDecision, str | None]] = []
        self.cancelled = False
        self.closed = False

    async def start(self) -> None:
        self._registry.upsert_session(
            source="acp",
            native_id=self.native_id,
            state="ready",
            title=self.cwd.name,
            cwd=str(self.cwd),
        )

    async def emit(self, event_type: str, data: dict[str, Any]) -> WsEnvelope:
        env = self._ring_buffer.append(self.session_id, "acp", event_type, data)
        if self._on_event is not None:
            res = self._on_event(env)
            if asyncio.iscoroutine(res):
                await res
        return env

    async def send_prompt(self, text: str) -> None:
        self.prompts.append(text)
        self._registry.update_state(self.session_id, "running")
        await self.emit("session_state", {"state": "running"})
        await self.emit("stream_delta", {"text": f"echo:{text}"})
        self._registry.update_state(self.session_id, "idle")
        await self.emit("session_state", {"state": "idle"})

    async def respond_permission(
        self,
        request_id: str,
        decision: PermissionDecision,
        client_request_id: str | None = None,
    ) -> None:
        req_id = client_request_id or f"worker:{request_id}"
        changed, _ = self._registry.resolve_permission(
            self.session_id,
            request_id,
            decision,
            req_id,
        )
        if not changed:
            return
        self.permission_calls.append((request_id, decision, client_request_id))
        await self.emit(
            "permission_response",
            {
                "request_id": request_id,
                "decision": decision,
                "status": "resolved",
            },
        )

    async def cancel(self) -> None:
        self.cancelled = True

    async def close(self) -> None:
        self.closed = True
        if self._registry.get_session(self.session_id) is not None:
            self._registry.update_state(self.session_id, "closed")


class FakeAcpSupervisor(AcpSupervisor):
    """Fake AcpSupervisor tracking spawned sessions without launching subprocesses."""

    def __init__(
        self,
        *,
        config: BridgeConfig,
        registry: SessionRegistry,
        ring_buffer: EventRingBuffer,
        on_event: Any,
    ) -> None:
        super().__init__(
            config=config,
            registry=registry,
            ring_buffer=ring_buffer,
            on_event=on_event,
        )
        self.spawn_calls: list[tuple[Path, str | None, str | None, str]] = []
        self.shutdown_called = False
        self._counter = 0

    async def create_session(
        self,
        cwd: Path,
        initial_prompt: str | None,
        model: str | None,
        client_request_id: str,
    ) -> SessionView:
        status, existing = self._registry.get_or_reserve_create_request(client_request_id)
        if status == "completed" and existing is not None:
            return existing

        self.spawn_calls.append((cwd, initial_prompt, model, client_request_id))
        self._counter += 1
        worker = FakeAcpWorker(
            native_id=f"s{self._counter}",
            cwd=cwd,
            registry=self._registry,
            ring_buffer=self._ring_buffer,
            on_event=self._on_event,
        )
        await worker.start()
        self._workers[worker.session_id] = worker  # type: ignore[assignment]
        view = self._registry.get_session(worker.session_id)
        assert view is not None
        stored = self._registry.store_create_result(client_request_id, view)
        if initial_prompt:
            await worker.send_prompt(initial_prompt)
        return stored

    async def shutdown_all(self) -> None:
        self.shutdown_called = True
        await super().shutdown_all()


class FakeDesktopHubClient:
    """Fake DesktopHubClient for sync and prompt delegation tests."""

    def __init__(self, available: bool = True) -> None:
        self.available = available
        self.conversations: list[dict[str, Any]] = []
        self.sent_prompts: list[tuple[str, str]] = []

    def is_available(self) -> bool:
        return self.available

    async def list_conversations(self, page_size: int = 20) -> list[dict[str, Any]]:
        return list(self.conversations)

    async def send_prompt(self, conversation_id: str, text: str) -> dict[str, Any]:
        self.sent_prompts.append((conversation_id, text))
        return {"conversationId": conversation_id, "ok": True}


def _make_test_env(
    tmp_path: Path,
    *,
    ring_buffer_size: int = 500,
    auth_timeout_s: float = 5.0,
) -> tuple[
    BridgeConfig,
    SessionRegistry,
    EventRingBuffer,
    WsHub,
    FakeAcpSupervisor,
    FakeDesktopHubClient,
    str,
]:
    allowed_dir = tmp_path / "allowed"
    allowed_dir.mkdir(parents=True, exist_ok=True)
    token = "test-secret-token-256bit"
    config = BridgeConfig(
        allowed_workspaces=[allowed_dir],
        token_file=tmp_path / ".bridge_token",
        devices_file=tmp_path / ".bridge_devices.json",
        audit_log_file=tmp_path / ".bridge_audit.jsonl",
        ring_buffer_size=ring_buffer_size,
    )
    registry = SessionRegistry()
    ring_buffer = EventRingBuffer(max_events=ring_buffer_size)
    ws_hub = WsHub()
    supervisor = FakeAcpSupervisor(
        config=config,
        registry=registry,
        ring_buffer=ring_buffer,
        on_event=ws_hub.broadcast_session_event,
    )
    desktop_hub = FakeDesktopHubClient()
    return config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token


def test_rest_requires_bearer_token_and_health_is_public(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    registry.upsert_session(source="acp", native_id="abc", state="ready", title="Demo")
    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
    )

    with TestClient(app) as client:
        health = client.get("/health")
        assert health.status_code == 200
        health_body = health.json()
        assert health_body["status"] == "ok"
        assert isinstance(health_body["acp_available"], bool)
        assert health_body["desktop_hub_available"] is True

        assert client.get("/v1/sessions").status_code == 401
        assert client.get("/v1/workspaces").status_code == 401
        assert client.get("/v1/sessions/acp:abc").status_code == 401
        assert (
            client.get(
                "/v1/sessions",
                headers={"Authorization": "Bearer wrong-token"},
            ).status_code
            == 401
        )

        auth_headers = {"Authorization": f"Bearer {token}"}
        ws_resp = client.get("/v1/workspaces", headers=auth_headers)
        assert ws_resp.status_code == 200
        assert ws_resp.json()["roots"] == [str(config.allowed_workspaces[0])]

        sessions_resp = client.get("/v1/sessions", headers=auth_headers)
        assert sessions_resp.status_code == 200
        body = sessions_resp.json()
        assert body["revision"] == registry.revision
        assert len(body["items"]) == 1
        assert body["items"][0]["session_id"] == "acp:abc"

        one_resp = client.get("/v1/sessions/acp:abc", headers=auth_headers)
        assert one_resp.status_code == 200
        assert one_resp.json()["session_id"] == "acp:abc"

        missing_resp = client.get("/v1/sessions/acp:missing", headers=auth_headers)
        assert missing_resp.status_code == 404


def test_create_acp_session_rejects_path_escape(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    allowed_sub = config.allowed_workspaces[0] / "project-a"
    allowed_sub.mkdir()
    outside_dir = tmp_path / "outside"
    outside_dir.mkdir()

    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
    )
    headers = {"Authorization": f"Bearer {token}"}

    with TestClient(app) as client:
        for bad_cwd in ["../../Windows", str(outside_dir)]:
            resp = client.post(
                "/v1/sessions/acp",
                headers=headers,
                json={"client_request_id": "req-bad", "cwd": bad_cwd},
            )
            assert resp.status_code == 403
        assert supervisor.spawn_calls == []

        resp1 = client.post(
            "/v1/sessions/acp",
            headers=headers,
            json={"client_request_id": "req-good-1", "cwd": str(allowed_sub)},
        )
        assert resp1.status_code == 201
        session1 = resp1.json()["session"]
        assert session1["session_id"] == "acp:s1"
        assert session1["cwd"] == str(allowed_sub.resolve())
        assert len(supervisor.spawn_calls) == 1

        resp2 = client.post(
            "/v1/sessions/acp",
            headers=headers,
            json={"client_request_id": "req-good-1", "cwd": str(allowed_sub)},
        )
        assert resp2.status_code == 201
        assert resp2.json()["session"]["session_id"] == "acp:s1"
        assert len(supervisor.spawn_calls) == 1


def _assert_auth_ok(ack: dict[str, Any]) -> None:
    assert ack["v"] == 1
    assert ack["type"] == "auth_ok"
    assert isinstance(ack.get("epoch"), str) and ack["epoch"]


def test_ws_first_frame_auth_rejects_bad_token_and_timeout(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
        auth_timeout_s=0.05,
    )

    with TestClient(app) as client:
        # Bad token closes with 1008
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": "wrong-token"})
            with pytest.raises(WebSocketDisconnect) as exc_info:
                ws.receive_json()
            assert exc_info.value.code == 1008

        # Missing auth frame without query param times out and closes with 1008
        with client.websocket_connect("/v1/ws") as ws:
            with pytest.raises(WebSocketDisconnect) as exc_info:
                ws.receive_json()
            assert exc_info.value.code == 1008

        # Query param ?token=<valid> must NOT authenticate without first-frame auth
        with client.websocket_connect(f"/v1/ws?token={token}") as ws:
            with pytest.raises(WebSocketDisconnect) as exc_info:
                ws.receive_json()
            assert exc_info.value.code == 1008

        # Valid first-frame auth succeeds
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": token})
            ack = ws.receive_json()
            _assert_auth_ok(ack)


def test_ws_subscribe_replay_and_eviction_reset(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(
        tmp_path,
        ring_buffer_size=3,
    )
    registry.upsert_session(source="acp", native_id="s1", state="awaiting_permission")
    perm = PendingPermission(
        request_id="perm-1",
        call_id="call-1",
        tool_name="run_command",
        description="Run tests",
        args={"cmd": "pytest"},
        expires_at=datetime.now(UTC),
    )
    registry.register_permission("acp:s1", perm)

    ring_buffer.append("acp:s1", "acp", "stream_delta", {"text": "chunk-1"})
    ring_buffer.append("acp:s1", "acp", "stream_delta", {"text": "chunk-2"})
    ring_buffer.append("acp:s1", "acp", "thought", {"text": "thinking-3"})

    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
    )

    with TestClient(app) as client:
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": token})
            _assert_auth_ok(ws.receive_json())

            ws.send_json({"v": 1, "type": "subscribe", "session_id": "acp:s1", "last_seq": 1})
            ev2 = ws.receive_json()
            ev3 = ws.receive_json()
            complete = ws.receive_json()

            assert ev2["seq"] == 2
            assert ev2["type"] == "stream_delta"
            assert ev2["data"] == {"text": "chunk-2"}
            assert ev3["seq"] == 3
            assert ev3["type"] == "thought"
            assert ev3["data"] == {"text": "thinking-3"}
            assert complete["type"] == "replay_complete"
            assert complete["session_id"] == "acp:s1"
            assert len(complete["pending_permissions"]) == 1
            assert complete["pending_permissions"][0]["request_id"] == "perm-1"

        # Append 2 more events so seq 1 & 2 are evicted (buffer holds 3, 4, 5)
        ring_buffer.append("acp:s1", "acp", "stream_delta", {"text": "chunk-4"})
        ring_buffer.append("acp:s1", "acp", "stream_delta", {"text": "chunk-5"})

        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": token})
            _assert_auth_ok(ws.receive_json())

            ws.send_json({"v": 1, "type": "subscribe", "session_id": "acp:s1", "last_seq": 1})
            reset_msg = ws.receive_json()
            assert reset_msg["type"] == "replay_reset"
            assert reset_msg["session_id"] == "acp:s1"
            assert reset_msg["oldest_seq"] == 3
            assert len(reset_msg["pending_permissions"]) == 1
            assert reset_msg["pending_permissions"][0]["request_id"] == "perm-1"


def test_ws_permission_response_dedup(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    allowed_dir = config.allowed_workspaces[0]
    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
    )
    headers = {"Authorization": f"Bearer {token}"}

    with TestClient(app) as client:
        create_resp = client.post(
            "/v1/sessions/acp",
            headers=headers,
            json={"client_request_id": "create-perm-1", "cwd": str(allowed_dir)},
        )
        assert create_resp.status_code == 201
        session_id = create_resp.json()["session"]["session_id"]
        worker = supervisor.get_worker(session_id)
        assert isinstance(worker, FakeAcpWorker)

        registry.register_permission(
            session_id,
            PendingPermission(
                request_id="req-perm-1",
                call_id="call-1",
                tool_name="write_file",
                description="Write demo.py",
                args={"path": "demo.py"},
            ),
        )

        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": token})
            _assert_auth_ok(ws.receive_json())
            ws.send_json({"v": 1, "type": "subscribe", "session_id": session_id, "last_seq": 0})
            assert ws.receive_json()["type"] == "replay_complete"

            cmd = {
                "v": 1,
                "type": "permission_response",
                "client_msg_id": "ws-msg-1",
                "session_id": session_id,
                "data": {"request_id": "req-perm-1", "decision": "approve"},
            }
            ws.send_json(cmd)
            ws.send_json(cmd)  # duplicate client_msg_id

            ev = ws.receive_json()
            assert ev["type"] == "permission_response"
            assert ev["session_id"] == session_id
            assert ev["data"] == {
                "request_id": "req-perm-1",
                "decision": "approve",
                "status": "resolved",
            }
            assert len(worker.permission_calls) == 1

            # Confirm no duplicate permission_response event was emitted
            ws.send_json({"v": 1, "type": "subscribe", "session_id": session_id, "last_seq": 1})
            assert ws.receive_json()["type"] == "replay_complete"

        # REST duplicate with same client_request_id + decision returns 200 idempotently
        idem_resp = client.post(
            f"/v1/sessions/{session_id}/permissions/req-perm-1",
            headers=headers,
            json={"decision": "approve", "client_request_id": "ws-msg-1"},
        )
        assert idem_resp.status_code == 200
        assert idem_resp.json() == {
            "request_id": "req-perm-1",
            "status": "resolved",
            "decision": "approve",
        }

        # REST duplicate with different client_request_id or decision returns 409 Conflict
        conflict_resp = client.post(
            f"/v1/sessions/{session_id}/permissions/req-perm-1",
            headers=headers,
            json={"decision": "deny", "client_request_id": "other-req"},
        )
        assert conflict_resp.status_code == 409


def test_prompt_cancel_close_and_desktop_sync(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    allowed_dir = config.allowed_workspaces[0]
    desktop_hub.conversations = [
        {
            "conversationId": "conv-1",
            "title": "Desktop Task",
            "cwd": str(allowed_dir),
            "status": "idle",
        }
    ]
    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
    )
    headers = {"Authorization": f"Bearer {token}"}

    with TestClient(app) as client:
        # Sync desktop conversations
        sync_resp = client.post("/v1/sessions/desktop/sync", headers=headers)
        assert sync_resp.status_code == 200
        assert sync_resp.json()["synced"] == 1

        sessions = client.get("/v1/sessions", headers=headers).json()["items"]
        assert any(
            s["session_id"] == "desktop:conv-1" and s["title"] == "Desktop Task"
            for s in sessions
        )

        # Prompt desktop session via REST
        desk_prompt = client.post(
            "/v1/sessions/desktop:conv-1/prompt",
            headers=headers,
            json={"client_msg_id": "desk-m1", "text": "hello desktop"},
        )
        assert desk_prompt.status_code == 202
        assert desk_prompt.json() == {"accepted": True}
        assert desktop_hub.sent_prompts == [("conv-1", "hello desktop")]

        # Create ACP session and prompt/cancel/close
        create_resp = client.post(
            "/v1/sessions/acp",
            headers=headers,
            json={"client_request_id": "acp-create-1", "cwd": str(allowed_dir)},
        )
        assert create_resp.status_code == 201
        acp_id = create_resp.json()["session"]["session_id"]
        worker = supervisor.get_worker(acp_id)
        assert isinstance(worker, FakeAcpWorker)

        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": token})
            _assert_auth_ok(ws.receive_json())
            ws.send_json({"v": 1, "type": "subscribe", "session_id": acp_id, "last_seq": 0})
            assert ws.receive_json()["type"] == "replay_complete"

            prompt_resp = client.post(
                f"/v1/sessions/{acp_id}/prompt",
                headers=headers,
                json={"client_msg_id": "acp-m1", "text": "run check"},
            )
            assert prompt_resp.status_code == 202
            assert prompt_resp.json() == {"accepted": True}

            # Receive streamed delta from ACP prompt
            received_types = []
            for _ in range(3):
                received_types.append(ws.receive_json()["type"])
            assert received_types == ["session_state", "stream_delta", "session_state"]
            assert worker.prompts == ["run check"]

        cancel_resp = client.post(f"/v1/sessions/{acp_id}/cancel", headers=headers)
        assert cancel_resp.status_code == 204
        assert worker.cancelled is True

        close_resp = client.post(f"/v1/sessions/{acp_id}/close", headers=headers)
        assert close_resp.status_code == 204
        assert worker.closed is True
        assert registry.get_session(acp_id).state == "closed"  # type: ignore[union-attr]

    assert supervisor.shutdown_called is True


def test_ws_input_cancel_and_background_desktop_sync(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    allowed_dir = config.allowed_workspaces[0]
    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
        desktop_sync_interval_s=0.05,
    )
    headers = {"Authorization": f"Bearer {token}"}

    with TestClient(app) as client:
        create_resp = client.post(
            "/v1/sessions/acp",
            headers=headers,
            json={"client_request_id": "ws-cmd-create", "cwd": str(allowed_dir)},
        )
        assert create_resp.status_code == 201
        acp_id = create_resp.json()["session"]["session_id"]
        worker = supervisor.get_worker(acp_id)
        assert isinstance(worker, FakeAcpWorker)

        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": token})
            _assert_auth_ok(ws.receive_json())
            ws.send_json({"v": 1, "type": "subscribe", "session_id": acp_id, "last_seq": 0})
            assert ws.receive_json()["type"] == "replay_complete"

            input_cmd = {
                "v": 1,
                "type": "input",
                "client_msg_id": "ws-in-1",
                "session_id": acp_id,
                "data": {"text": "via ws"},
            }
            ws.send_json(input_cmd)
            ws.send_json(input_cmd)  # deduped

            received = [ws.receive_json()["type"] for _ in range(3)]
            assert received == ["session_state", "stream_delta", "session_state"]
            assert worker.prompts == ["via ws"]

            ws.send_json(
                {
                    "v": 1,
                    "type": "cancel",
                    "client_msg_id": "ws-cancel-1",
                    "session_id": acp_id,
                    "data": {},
                }
            )

            # Switch to global sync and verify background desktop poll pushes sessions_sync
            ws.send_json({"v": 1, "type": "subscribe", "session_id": None, "last_seq": 0})
            desktop_hub.conversations = [
                {"conversationId": "bg-1", "title": "BG Sync", "status": "running"}
            ]
            sync_msg = ws.receive_json()
            assert sync_msg["type"] == "sessions_sync"
            assert sync_msg["seq"] == 0
            assert any(
                item["session_id"] == "desktop:bg-1"
                for item in sync_msg["data"]["items"]
            )
            assert worker.cancelled is True


def test_ws_hub_bounded_dedup_cache() -> None:
    hub = WsHub(max_dedup_ids=2)
    assert hub.check_and_record_msg_id("m1") is True
    assert hub.check_and_record_msg_id("m1") is False
    assert hub.check_and_record_msg_id("m2") is True
    assert hub.check_and_record_msg_id("m3") is True
    # m1 was evicted once cache exceeded max_dedup_ids=2
    assert hub.check_and_record_msg_id("m1") is True


def test_main_ip_detection_and_pairing_banner(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    import socket

    from bridge import main as bridge_main

    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda *_args, **_kwargs: [
            (socket.AF_INET, socket.SOCK_DGRAM, 0, "", ("192.168.1.42", 0)),
            (socket.AF_INET, socket.SOCK_DGRAM, 0, "", ("100.88.12.34", 0)),
        ],
    )

    class _FakeSocket:
        def __enter__(self) -> _FakeSocket:
            return self

        def __exit__(self, *_args: object) -> None:
            return None

        def connect(self, _addr: tuple[str, int]) -> None:
            return None

        def getsockname(self) -> tuple[str, int]:
            return ("192.168.1.42", 12345)

    monkeypatch.setattr(socket, "socket", lambda *_args, **_kwargs: _FakeSocket())

    lan_ip, tailscale_ip = bridge_main.detect_host_ips()
    assert lan_ip == "192.168.1.42"
    assert tailscale_ip == "100.88.12.34"

    cfg = BridgeConfig(token_file=tmp_path / ".bridge_token", port=8787)
    bridge_main.print_pairing_banner(cfg, "tok-xyz", lan_ip, tailscale_ip)
    out = capsys.readouterr().out
    assert "antigravity-rc://pair?host=192.168.1.42&port=8787&token=tok-xyz" in out
    assert "antigravity-rc://pair?host=100.88.12.34&port=8787&token=tok-xyz" in out


def test_desktop_sync_parses_real_conversation_service_shape(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, supervisor, desktop_hub, token = _make_test_env(tmp_path)
    desktop_hub.conversations = [
        {
            "id": "conv-real-1",
            "annotations": {"title": "Automated Apple Design Project Execution"},
            "metadata": {"createTime": "2026-12-05T17:40:23.976483300Z"},
            "state": {
                "summary": "Fallback summary",
                "runState": "RUN_STATE_RUNNING",
                "updateTime": "2026-12-06T02:41:54.135555400Z",
            },
        },
        {
            "id": "conv-real-2",
            "state": {
                "summary": "Line one\nLine two summary",
                "runState": "RUN_STATE_WAITING_FOR_USER",
            },
        },
    ]

    app = create_app(
        config,
        token=token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=desktop_hub,
    )
    headers = {"Authorization": f"Bearer {token}"}

    with TestClient(app) as client:
        sync_resp = client.post("/v1/sessions/desktop/sync", headers=headers)
        assert sync_resp.status_code == 200
        assert sync_resp.json()["synced"] == 2

        sessions_json = client.get("/v1/sessions", headers=headers).json()["items"]
        items = {s["session_id"]: s for s in sessions_json}
        assert items["desktop:conv-real-1"]["title"] == "Automated Apple Design Project Execution"
        assert items["desktop:conv-real-1"]["state"] == "running"
        assert items["desktop:conv-real-2"]["title"] == "Line one Line two summary"
        assert items["desktop:conv-real-2"]["state"] == "awaiting_permission"


