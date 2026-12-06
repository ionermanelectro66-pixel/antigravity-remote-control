from __future__ import annotations

import json
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from bridge.app import _client_ip_from_connection, create_app
from bridge.auth import DeviceTokenStore, PairingCodeStore
from bridge.config import BridgeConfig
from bridge.models import PendingPermission
from bridge.registry import SessionRegistry
from bridge.ring_buffer import EventRingBuffer
from bridge.ws_hub import WsHub


class _StubSupervisor:
    def __init__(self) -> None:
        self.workers: dict[str, Any] = {}

    def get_worker(self, session_id: str) -> Any | None:
        return self.workers.get(session_id)

    async def shutdown_all(self) -> None:
        return None


class _StubDesktopHub:
    def is_available(self) -> bool:
        return False

    async def list_conversations(self, page_size: int = 20) -> list[dict[str, Any]]:
        return []


def _make_v2_env(
    tmp_path: Path,
    *,
    pairing_codes: PairingCodeStore | None = None,
    device_store: DeviceTokenStore | None = None,
) -> tuple[
    BridgeConfig,
    SessionRegistry,
    EventRingBuffer,
    WsHub,
    PairingCodeStore,
    DeviceTokenStore,
    str,
]:
    allowed_dir = tmp_path / "allowed"
    allowed_dir.mkdir(parents=True, exist_ok=True)
    master_token = "master-secret-token-256bit"
    config = BridgeConfig(
        allowed_workspaces=[allowed_dir],
        token_file=tmp_path / ".bridge_token",
        devices_file=tmp_path / ".bridge_devices.json",
        audit_log_file=tmp_path / ".bridge_audit.jsonl",
    )
    registry = SessionRegistry()
    ring_buffer = EventRingBuffer(max_events=100)
    ws_hub = WsHub()
    codes = pairing_codes or PairingCodeStore()
    devices = device_store or DeviceTokenStore(config.devices_file)
    return config, registry, ring_buffer, ws_hub, codes, devices, master_token


def _read_audit_events(audit_file: Path) -> list[dict[str, Any]]:
    if not audit_file.exists():
        return []
    return [
        json.loads(line)
        for line in audit_file.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]


def test_health_exposes_version_epoch_and_uptime(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)
    app1 = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )
    app2 = create_app(
        config,
        token=master_token,
        registry=SessionRegistry(),
        ring_buffer=EventRingBuffer(),
        ws_hub=WsHub(),
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )

    with TestClient(app1) as client1:
        r1 = client1.get("/health")
        assert r1.status_code == 200
        body1 = r1.json()
        assert body1["status"] == "ok"
        assert body1["version"] == "2.0.0"
        assert isinstance(body1["epoch"], str) and len(body1["epoch"]) >= 8
        assert isinstance(body1["uptime_s"], (int, float)) and body1["uptime_s"] >= 0.0

        r1_again = client1.get("/health")
        assert r1_again.json()["epoch"] == body1["epoch"]

    with TestClient(app2) as client2:
        r2 = client2.get("/health")
        assert r2.status_code == 200
        assert r2.json()["epoch"] != body1["epoch"]


def test_pair_exchange_single_use_and_device_auth_flow(tmp_path: Path) -> None:
    now = [datetime(2026, 12, 6, 12, 0, 0, tzinfo=UTC)]
    codes = PairingCodeStore(now_fn=lambda: now[0])
    config, registry, ring_buffer, ws_hub, _, devices, master_token = _make_v2_env(
        tmp_path,
        pairing_codes=codes,
    )
    registry.upsert_session(source="acp", native_id="demo-1", state="ready", title="Demo")

    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )

    code, _ = codes.issue(ttl_s=300)
    expired_code, _ = codes.issue(ttl_s=30)

    with TestClient(app) as client:
        health_epoch = client.get("/health").json()["epoch"]

        pair_resp = client.post(
            "/v1/pair",
            json={"code": code, "device_name": "My iPad Pro", "platform": "ipados"},
        )
        assert pair_resp.status_code == 200
        pair_data = pair_resp.json()
        device_id = pair_data["device_id"]
        device_token = pair_data["token"]
        assert device_id.startswith("dev_")
        assert len(device_token) >= 32
        assert pair_data["expires_at"] is None
        assert pair_data["scopes"] == ["read", "exec", "approve"]

        # Single-use: second exchange with the same code fails with 401
        reuse_resp = client.post(
            "/v1/pair",
            json={"code": code, "device_name": "Attacker", "platform": "ios"},
        )
        assert reuse_resp.status_code == 401

        # Expired code fails with 401
        now[0] = now[0] + timedelta(seconds=31)
        expired_resp = client.post(
            "/v1/pair",
            json={"code": expired_code, "device_name": "Late iPad", "platform": "ipados"},
        )
        assert expired_resp.status_code == 401

        # Paired device token authenticates REST endpoints
        dev_headers = {"Authorization": f"Bearer {device_token}"}
        sess_resp = client.get("/v1/sessions", headers=dev_headers)
        assert sess_resp.status_code == 200
        assert sess_resp.json()["items"][0]["session_id"] == "acp:demo-1"

        # Paired device appears in GET /v1/devices without leaking token/hash
        devices_resp = client.get("/v1/devices", headers=dev_headers)
        assert devices_resp.status_code == 200
        dev_list = devices_resp.json()["devices"]
        assert len(dev_list) == 1
        assert dev_list[0]["device_id"] == device_id
        assert dev_list[0]["device_name"] == "My iPad Pro"
        assert dev_list[0]["platform"] == "ipados"
        assert dev_list[0]["revoked"] is False
        assert "token_hash" not in dev_list[0]
        assert "token" not in dev_list[0]

        # Paired device token authenticates WS and returns epoch + device_id in auth_ok
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": device_token})
            ack = ws.receive_json()
            assert ack["v"] == 1
            assert ack["type"] == "auth_ok"
            assert ack["epoch"] == health_epoch
            assert ack["device_id"] == device_id

        events = _read_audit_events(config.audit_log_file)
        assert any(
            ev.get("event") == "pairing_exchange" and ev.get("device_id") == device_id
            for ev in events
        )


def test_device_revocation_immediately_blocks_rest_and_ws(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)
    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )

    code1, _ = codes.issue(ttl_s=300)
    code2, _ = codes.issue(ttl_s=300)

    with TestClient(app) as client:
        d1 = client.post(
            "/v1/pair",
            json={"code": code1, "device_name": "iPad 1", "platform": "ipados"},
        ).json()
        d2 = client.post(
            "/v1/pair",
            json={"code": code2, "device_name": "iPad 2", "platform": "ipados"},
        ).json()

        d1_headers = {"Authorization": f"Bearer {d1['token']}"}
        d2_headers = {"Authorization": f"Bearer {d2['token']}"}
        master_headers = {"Authorization": f"Bearer {master_token}"}

        assert client.get("/v1/sessions", headers=d1_headers).status_code == 200
        assert client.get("/v1/sessions", headers=d2_headers).status_code == 200

        # Unauthenticated revoke is rejected
        assert client.post(f"/v1/devices/{d1['device_id']}/revoke").status_code == 401
        # Unknown device returns 404
        assert (
            client.post("/v1/devices/dev_nonexistent/revoke", headers=master_headers).status_code
            == 404
        )

        # Revoke device 1 using master token
        revoke_resp = client.post(
            f"/v1/devices/{d1['device_id']}/revoke",
            headers=master_headers,
        )
        assert revoke_resp.status_code == 200
        assert revoke_resp.json() == {"device_id": d1["device_id"], "revoked": True}

        # Device 1 is immediately rejected on REST and WS
        assert client.get("/v1/sessions", headers=d1_headers).status_code == 401
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": d1["token"]})
            with pytest.raises(WebSocketDisconnect) as exc_info:
                ws.receive_json()
            assert exc_info.value.code == 1008

        # Device 2 and master token continue working normally
        assert client.get("/v1/sessions", headers=d2_headers).status_code == 200
        assert client.get("/v1/sessions", headers=master_headers).status_code == 200

        events = _read_audit_events(config.audit_log_file)
        assert any(
            ev.get("event") == "device_revoked" and ev.get("device_id") == d1["device_id"]
            for ev in events
        )


def test_rate_limiter_blocks_after_10_failures_on_rest_pair_and_ws(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)
    app_rest = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )

    with TestClient(app_rest) as client:
        for _ in range(10):
            resp = client.get("/v1/sessions", headers={"Authorization": "Bearer wrong-token"})
            assert resp.status_code == 401

        # 11th consecutive bad token returns 429 (even with valid token from same blocked IP)
        blocked_resp = client.get(
            "/v1/sessions",
            headers={"Authorization": "Bearer wrong-token"},
        )
        assert blocked_resp.status_code == 429
        valid_while_blocked = client.get(
            "/v1/sessions",
            headers={"Authorization": f"Bearer {master_token}"},
        )
        assert valid_while_blocked.status_code == 429

        # Blocked IP is also rejected on WS with 1008
        with client.websocket_connect("/v1/ws") as ws:
            with pytest.raises(WebSocketDisconnect) as exc_info:
                ws.receive_json()
            assert exc_info.value.code == 1008

    # Separate app instance verifies POST /v1/pair rate-limiting independently
    app_pair = create_app(
        config,
        token=master_token,
        registry=SessionRegistry(),
        ring_buffer=EventRingBuffer(),
        ws_hub=WsHub(),
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )
    valid_code, _ = codes.issue(ttl_s=300)
    with TestClient(app_pair) as client_pair:
        for _ in range(10):
            r = client_pair.post(
                "/v1/pair",
                json={"code": "bad-code", "device_name": "Probe", "platform": "ios"},
            )
            assert r.status_code == 401

        r11 = client_pair.post(
            "/v1/pair",
            json={"code": valid_code, "device_name": "Valid After Flood", "platform": "ipados"},
        )
        assert r11.status_code == 429


def test_permission_decisions_write_audit_log_with_device_or_master(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)
    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )

    session = registry.upsert_session(
        source="acp",
        native_id="s-audit",
        state="awaiting_permission",
    )
    registry.register_permission(
        session.session_id,
        PendingPermission(
            request_id="perm-rest-1",
            call_id="call-1",
            tool_name="run_command",
            description="Run pytest",
            args={"cmd": "pytest"},
        ),
    )
    registry.register_permission(
        session.session_id,
        PendingPermission(
            request_id="perm-ws-2",
            call_id="call-2",
            tool_name="write_file",
            description="Write secret.txt",
            args={"path": "secret.txt"},
        ),
    )

    code, _ = codes.issue(ttl_s=300)
    with TestClient(app) as client:
        paired = client.post(
            "/v1/pair",
            json={"code": code, "device_name": "Audit iPad", "platform": "ipados"},
        ).json()
        device_id = paired["device_id"]
        dev_headers = {"Authorization": f"Bearer {paired['token']}"}

        # Approve via REST with paired device token
        approve_resp = client.post(
            f"/v1/sessions/{session.session_id}/permissions/perm-rest-1",
            headers=dev_headers,
            json={"decision": "approve", "client_request_id": "req-approve-1"},
        )
        assert approve_resp.status_code == 200

        # Idempotent retry should NOT add a second permission_decision audit entry
        idem_resp = client.post(
            f"/v1/sessions/{session.session_id}/permissions/perm-rest-1",
            headers=dev_headers,
            json={"decision": "approve", "client_request_id": "req-approve-1"},
        )
        assert idem_resp.status_code == 200

        # Deny via WS with master token
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": master_token})
            ack = ws.receive_json()
            assert ack["type"] == "auth_ok"
            ws.send_json(
                {
                    "v": 1,
                    "type": "subscribe",
                    "session_id": session.session_id,
                    "last_seq": 0,
                }
            )
            while ws.receive_json()["type"] != "replay_complete":
                pass

            ws.send_json(
                {
                    "v": 1,
                    "type": "permission_response",
                    "client_msg_id": "ws-deny-2",
                    "session_id": session.session_id,
                    "data": {"request_id": "perm-ws-2", "decision": "deny"},
                }
            )
            ev = ws.receive_json()
            assert ev["type"] == "permission_response"
            assert ev["data"]["decision"] == "deny"

    audit_events = _read_audit_events(config.audit_log_file)
    perm_events = [ev for ev in audit_events if ev.get("event") == "permission_decision"]
    assert len(perm_events) == 2

    assert perm_events[0]["device_id"] == device_id
    assert perm_events[0]["session_id"] == session.session_id
    assert perm_events[0]["request_id"] == "perm-rest-1"
    assert perm_events[0]["tool_name"] == "run_command"
    assert perm_events[0]["decision"] == "approve"
    assert "ts" in perm_events[0]

    assert perm_events[1]["device_id"] == "master"
    assert perm_events[1]["session_id"] == session.session_id
    assert perm_events[1]["request_id"] == "perm-ws-2"
    assert perm_events[1]["tool_name"] == "write_file"
    assert perm_events[1]["decision"] == "deny"
    assert "ts" in perm_events[1]


def test_ws_bad_tokens_rate_limit_and_active_ws_revocation(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)
    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )

    code, _ = codes.issue(ttl_s=300)
    with TestClient(app) as client:
        paired = client.post(
            "/v1/pair",
            json={"code": code, "device_name": "Live WS iPad", "platform": "ipados"},
        ).json()
        dev_id = paired["device_id"]
        dev_token = paired["token"]
        master_headers = {"Authorization": f"Bearer {master_token}"}

        # Revoking while a WS connection is open closes the active WS with 1008
        with client.websocket_connect("/v1/ws") as live_ws:
            live_ws.send_json({"v": 1, "type": "auth", "token": dev_token})
            assert live_ws.receive_json()["device_id"] == dev_id

            rev1 = client.post(f"/v1/devices/{dev_id}/revoke", headers=master_headers)
            assert rev1.status_code == 200
            assert rev1.json() == {"device_id": dev_id, "revoked": True}

            with pytest.raises(WebSocketDisconnect) as exc_info:
                live_ws.receive_json()
            assert exc_info.value.code == 1008

        # Second revoke is idempotent and does not write a duplicate audit line
        rev2 = client.post(f"/v1/devices/{dev_id}/revoke", headers=master_headers)
        assert rev2.status_code == 200
        assert rev2.json() == {"device_id": dev_id, "revoked": True}
        revoke_events = [
            ev
            for ev in _read_audit_events(config.audit_log_file)
            if ev.get("event") == "device_revoked"
        ]
        assert len(revoke_events) == 1

        # 10 consecutive bad WS auth attempts trigger rate limiting on 11th WS + REST
        for _ in range(10):
            with client.websocket_connect("/v1/ws") as bad_ws:
                bad_ws.send_json({"v": 1, "type": "auth", "token": "bad-ws-token"})
                with pytest.raises(WebSocketDisconnect) as bad_exc:
                    bad_ws.receive_json()
                assert bad_exc.value.code == 1008

        with client.websocket_connect("/v1/ws") as blocked_ws:
            with pytest.raises(WebSocketDisconnect) as blocked_exc:
                blocked_ws.receive_json()
            assert blocked_exc.value.code == 1008

        assert client.get("/v1/sessions", headers=master_headers).status_code == 429


def test_worker_permission_audit_and_default_create_app_stores(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)

    class _FakeWorker:
        def __init__(self, session_id: str) -> None:
            self.session_id = session_id

        async def respond_permission(
            self,
            request_id: str,
            decision: Any,
            client_request_id: str | None = None,
        ) -> None:
            registry.resolve_permission(
                self.session_id,
                request_id,
                decision,
                client_request_id or f"worker:{request_id}",
            )

    supervisor = _StubSupervisor()
    session = registry.upsert_session(source="acp", native_id="w1", state="awaiting_permission")
    supervisor.workers[session.session_id] = _FakeWorker(session.session_id)
    registry.register_permission(
        session.session_id,
        PendingPermission(
            request_id="perm-worker-1",
            call_id="call-w1",
            tool_name="edit_file",
            description="Edit main.py",
            args={"path": "main.py"},
        ),
    )

    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=supervisor,
        desktop_hub=_StubDesktopHub(),
    )
    assert isinstance(app.state.pairing_codes, PairingCodeStore)
    assert isinstance(app.state.device_store, DeviceTokenStore)
    code, _ = app.state.pairing_codes.issue(ttl_s=300)

    class _DummyConn:
        client = None

    assert _client_ip_from_connection(_DummyConn()) == "unknown"  # type: ignore[arg-type]

    with TestClient(app) as client:
        paired = client.post(
            "/v1/pair",
            json={"code": code, "device_name": "Worker iPad", "platform": "ipados"},
        ).json()
        dev_id = paired["device_id"]
        dev_headers = {"Authorization": f"Bearer {paired['token']}"}

        resp = client.post(
            f"/v1/sessions/{session.session_id}/permissions/perm-worker-1",
            headers=dev_headers,
            json={"decision": "approve", "client_request_id": "req-w1"},
        )
        assert resp.status_code == 200

        # Idempotent replay on active worker does not duplicate audit event
        replay = client.post(
            f"/v1/sessions/{session.session_id}/permissions/perm-worker-1",
            headers=dev_headers,
            json={"decision": "approve", "client_request_id": "req-w1"},
        )
        assert replay.status_code == 200

    perm_events = [
        ev
        for ev in _read_audit_events(config.audit_log_file)
        if ev.get("event") == "permission_decision"
    ]
    assert len(perm_events) == 1
    assert perm_events[0]["device_id"] == dev_id
    assert perm_events[0]["session_id"] == session.session_id
    assert perm_events[0]["request_id"] == "perm-worker-1"
    assert perm_events[0]["tool_name"] == "edit_file"
    assert perm_events[0]["decision"] == "approve"


def test_revoked_ws_rejects_buffered_command_frames(tmp_path: Path) -> None:
    config, registry, ring_buffer, ws_hub, codes, devices, master_token = _make_v2_env(tmp_path)
    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=ring_buffer,
        ws_hub=ws_hub,
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=codes,
        device_store=devices,
    )
    session = registry.upsert_session(
        source="acp",
        native_id="s-rev-buf",
        state="awaiting_permission",
    )
    registry.register_permission(
        session.session_id,
        PendingPermission(
            request_id="perm-buf-1",
            call_id="call-buf-1",
            tool_name="run_command",
            description="Run command",
            args={"cmd": "echo hi"},
        ),
    )
    code, _ = codes.issue(ttl_s=300)

    with TestClient(app) as client:
        paired = client.post(
            "/v1/pair",
            json={"code": code, "device_name": "Buffered Frame iPad", "platform": "ipados"},
        ).json()
        dev_id = paired["device_id"]

        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": paired["token"]})
            assert ws.receive_json()["device_id"] == dev_id

            # Revoke directly at store level before sending another frame
            assert devices.revoke_device(dev_id) is True
            ws.send_json(
                {
                    "v": 1,
                    "type": "permission_response",
                    "client_msg_id": "ws-buf-approve",
                    "session_id": session.session_id,
                    "data": {"request_id": "perm-buf-1", "decision": "approve"},
                }
            )
            with pytest.raises(WebSocketDisconnect) as exc_info:
                ws.receive_json()
            assert exc_info.value.code == 1008

    # Permission must still be pending and no permission_decision audit entry written
    latest_session = registry.get_session(session.session_id)
    assert latest_session is not None
    assert len(latest_session.pending_permissions) == 1
    perm_events = [
        ev
        for ev in _read_audit_events(config.audit_log_file)
        if ev.get("event") == "permission_decision"
    ]
    assert perm_events == []
