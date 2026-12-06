from __future__ import annotations

import json
import re
import subprocess
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

import pytest
import uvicorn
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from bridge import main as bridge_main
from bridge.app import _client_ip_from_connection, create_app
from bridge.auth import DeviceTokenStore, PairingCodeStore
from bridge.config import BridgeConfig
from bridge.main import (
    detect_tailscale_magicdns,
    ensure_tailscale_tls_certs,
    resolve_bind_host,
)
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


def test_detect_tailscale_magicdns_parses_and_handles_failures(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    calls: list[list[str]] = []

    def _ok_run(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        calls.append(cmd)
        return subprocess.CompletedProcess(
            args=cmd,
            returncode=0,
            stdout=json.dumps({"Self": {"DNSName": "dev-box.tail1234.ts.net."}}),
            stderr="",
        )

    monkeypatch.setattr(subprocess, "run", _ok_run)
    assert detect_tailscale_magicdns() == "dev-box.tail1234.ts.net"
    assert calls == [["tailscale", "status", "--json"]]

    monkeypatch.setattr(
        subprocess,
        "run",
        lambda cmd, **_kwargs: subprocess.CompletedProcess(
            args=cmd, returncode=1, stdout="", stderr="not logged in"
        ),
    )
    assert detect_tailscale_magicdns() is None

    def _missing_binary(*_args: Any, **_kwargs: Any) -> Any:
        raise FileNotFoundError("tailscale not installed")

    monkeypatch.setattr(subprocess, "run", _missing_binary)
    assert detect_tailscale_magicdns() is None

    monkeypatch.setattr(
        subprocess,
        "run",
        lambda cmd, **_kwargs: subprocess.CompletedProcess(
            args=cmd, returncode=0, stdout="{bad-json", stderr=""
        ),
    )
    assert detect_tailscale_magicdns() is None

    monkeypatch.setattr(
        subprocess,
        "run",
        lambda cmd, **_kwargs: subprocess.CompletedProcess(
            args=cmd, returncode=0, stdout=json.dumps({"Self": {}}), stderr=""
        ),
    )
    assert detect_tailscale_magicdns() is None


@pytest.mark.parametrize(
    ("bind_mode", "host", "lan_ip", "tailscale_ip", "want"),
    [
        ("auto", "0.0.0.0", "192.168.1.10", "100.64.0.5", "0.0.0.0"),
        ("auto", "192.168.1.99", "192.168.1.10", "100.64.0.5", "192.168.1.99"),
        ("tailscale", "0.0.0.0", "192.168.1.10", "100.64.0.5", "100.64.0.5"),
        ("tailscale", "0.0.0.0", "192.168.1.10", None, "127.0.0.1"),
        ("loopback", "0.0.0.0", "192.168.1.10", "100.64.0.5", "127.0.0.1"),
        ("lan", "0.0.0.0", "192.168.1.10", "100.64.0.5", "192.168.1.10"),
    ],
)
def test_resolve_bind_host_modes(
    tmp_path: Path,
    bind_mode: str,
    host: str,
    lan_ip: str,
    tailscale_ip: str | None,
    want: str,
) -> None:
    cfg = BridgeConfig(
        bind_mode=bind_mode,  # type: ignore[arg-type]
        host=host,
        token_file=tmp_path / ".bridge_token",
    )
    assert resolve_bind_host(cfg, lan_ip, tailscale_ip) == want


def test_ensure_tailscale_tls_certs(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    cert_dir = tmp_path / ".certs"
    recorded_cmds: list[list[str]] = []

    def _cert_ok(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        recorded_cmds.append(cmd)
        cert_path = Path(cmd[cmd.index("--cert-file") + 1])
        key_path = Path(cmd[cmd.index("--key-file") + 1])
        cert_path.write_text("CERT-PEM", encoding="utf-8")
        key_path.write_text("KEY-PEM", encoding="utf-8")
        return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="", stderr="")

    monkeypatch.setattr(subprocess, "run", _cert_ok)
    result = ensure_tailscale_tls_certs("pc.tail.ts.net.", cert_dir)
    assert result == (cert_dir / "pc.tail.ts.net.crt", cert_dir / "pc.tail.ts.net.key")
    assert result[0].is_file() and result[1].is_file()
    assert recorded_cmds == [
        [
            "tailscale",
            "cert",
            "--cert-file",
            str(cert_dir / "pc.tail.ts.net.crt"),
            "--key-file",
            str(cert_dir / "pc.tail.ts.net.key"),
            "pc.tail.ts.net",
        ]
    ]

    # Empty 0-byte cert/key files with exit code 0 must be rejected
    zero_dir = tmp_path / ".zero_certs"

    def _cert_empty_files(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        Path(cmd[cmd.index("--cert-file") + 1]).write_text("", encoding="utf-8")
        Path(cmd[cmd.index("--key-file") + 1]).write_text("", encoding="utf-8")
        return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="", stderr="")

    monkeypatch.setattr(subprocess, "run", _cert_empty_files)
    assert ensure_tailscale_tls_certs("pc.tail.ts.net", zero_dir) is None

    empty_dir = tmp_path / ".empty_certs"
    monkeypatch.setattr(
        subprocess,
        "run",
        lambda cmd, **_kwargs: subprocess.CompletedProcess(
            args=cmd, returncode=1, stdout="", stderr="cert denied"
        ),
    )
    assert ensure_tailscale_tls_certs("pc.tail.ts.net", empty_dir) is None

    def _raise_missing(*_args: Any, **_kwargs: Any) -> Any:
        raise FileNotFoundError("no tailscale")

    monkeypatch.setattr(subprocess, "run", _raise_missing)
    assert ensure_tailscale_tls_certs("pc.tail.ts.net", empty_dir) is None
    assert ensure_tailscale_tls_certs("../evil", empty_dir) is None

    # Pre-existing cached certs are returned if tailscale cert renewal fails offline
    cached_dir = tmp_path / ".cached_certs"
    cached_dir.mkdir(parents=True, exist_ok=True)
    cached_crt = cached_dir / "pc.tail.ts.net.crt"
    cached_key = cached_dir / "pc.tail.ts.net.key"
    cached_crt.write_text("CACHED-CERT", encoding="utf-8")
    cached_key.write_text("CACHED-KEY", encoding="utf-8")
    assert ensure_tailscale_tls_certs("pc.tail.ts.net", cached_dir) == (cached_crt, cached_key)

    # Half-configured manual SSL cert/key fails loudly instead of silently serving HTTP
    with pytest.raises(ValueError, match="ARC_SSL_CERTFILE"):
        bridge_main.resolve_tls_certs(
            BridgeConfig(token_file=tmp_path / ".bridge_token", ssl_certfile=cached_crt),
            None,
        )


def test_print_pairing_banner_v2_tls_and_public_host(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    cert_file = tmp_path / "server.crt"
    key_file = tmp_path / "server.key"
    cert_file.write_text("CERT", encoding="utf-8")
    key_file.write_text("KEY", encoding="utf-8")

    cfg_tls = BridgeConfig(
        token_file=tmp_path / ".bridge_token",
        port=8787,
        ssl_certfile=cert_file,
        ssl_keyfile=key_file,
    )
    expires = datetime(2026, 12, 6, 13, 0, 0, tzinfo=UTC)
    bridge_main.print_pairing_banner(
        cfg_tls,
        "master-tok",
        "192.168.1.40",
        "100.64.0.10",
        pairing_code="code-tls-1",
        pairing_expires_at=expires,
        magicdns_host="workstation.tail.ts.net",
    )
    out_tls = capsys.readouterr().out
    uris_tls = re.findall(r"antigravity-rc://pair\?\S+", out_tls)
    assert len(uris_tls) == 2
    qs0 = parse_qs(urlparse(uris_tls[0]).query)
    qs1 = parse_qs(urlparse(uris_tls[1]).query)
    assert qs0["v"] == ["2"] and qs0["host"] == ["192.168.1.40"] and qs0["tls"] == ["1"]
    assert qs0["code"] == ["code-tls-1"]
    assert qs1["v"] == ["2"] and qs1["host"] == ["workstation.tail.ts.net"] and qs1["tls"] == ["1"]
    assert qs1["code"] == ["code-tls-1"]

    cfg_tunnel = BridgeConfig(
        token_file=tmp_path / ".bridge_token",
        bind_mode="loopback",
        port=8787,
        public_host="bridge.example.com",
        public_port=443,
    )
    bridge_main.print_pairing_banner(
        cfg_tunnel,
        "master-tok",
        "192.168.1.40",
        "100.64.0.10",
        pairing_code="code-pub-1",
        pairing_expires_at=expires,
        listen_host="127.0.0.1",
    )
    out_tunnel = capsys.readouterr().out
    uris_tunnel = re.findall(r"antigravity-rc://pair\?\S+", out_tunnel)
    assert len(uris_tunnel) == 1
    qs_pub = parse_qs(urlparse(uris_tunnel[0]).query)
    assert qs_pub["v"] == ["2"]
    assert qs_pub["host"] == ["bridge.example.com"]
    assert qs_pub["port"] == ["443"]
    assert qs_pub["tls"] == ["1"]
    assert qs_pub["code"] == ["code-pub-1"]


def test_print_pairing_banner_tailscale_offline_falls_back_to_loopback(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    cfg = BridgeConfig(
        token_file=tmp_path / ".bridge_token",
        bind_mode="tailscale",
        port=8787,
    )
    bridge_main.print_pairing_banner(
        cfg,
        "master-tok",
        "192.168.1.40",
        None,
        pairing_code="code-offline-ts",
        magicdns_host="stale.tail.ts.net",
        listen_host="127.0.0.1",
    )
    out = capsys.readouterr().out
    assert "Loopback Pairing URI:" in out
    assert "Tailscale Pairing URI:" not in out
    assert "stale.tail.ts.net" not in out
    uris = re.findall(r"antigravity-rc://pair\?\S+", out)
    assert len(uris) == 1
    qs = parse_qs(urlparse(uris[0]).query)
    assert qs["host"] == ["127.0.0.1"]
    assert qs["code"] == ["code-offline-ts"]


def test_main_shares_pairing_code_store_uvicorn_ssl_and_v1_fallback(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.setenv("ARC_TOKEN_FILE", str(tmp_path / ".bridge_token"))
    monkeypatch.setenv("ARC_DEVICES_FILE", str(tmp_path / ".bridge_devices.json"))
    monkeypatch.setenv("ARC_AUDIT_LOG_FILE", str(tmp_path / ".bridge_audit.jsonl"))
    monkeypatch.setenv("ARC_BIND_MODE", "tailscale")
    monkeypatch.setenv("ARC_TAILSCALE_CERT_AUTO", "true")
    monkeypatch.setenv("ARC_PORT", "9443")
    monkeypatch.delenv("ARC_QR_V1", raising=False)

    monkeypatch.setattr(bridge_main, "detect_host_ips", lambda: ("192.168.1.50", "100.77.88.99"))

    def _fake_subprocess_run(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        if cmd[:3] == ["tailscale", "status", "--json"]:
            return subprocess.CompletedProcess(
                args=cmd,
                returncode=0,
                stdout=json.dumps({"Self": {"DNSName": "my-pc.tail99.ts.net."}}),
                stderr="",
            )
        if cmd[:2] == ["tailscale", "cert"]:
            cert_path = Path(cmd[cmd.index("--cert-file") + 1])
            key_path = Path(cmd[cmd.index("--key-file") + 1])
            cert_path.write_text("TS-CERT", encoding="utf-8")
            key_path.write_text("TS-KEY", encoding="utf-8")
            return subprocess.CompletedProcess(args=cmd, returncode=0, stdout="", stderr="")
        raise AssertionError(f"Unexpected command: {cmd}")

    monkeypatch.setattr(subprocess, "run", _fake_subprocess_run)

    captured: dict[str, Any] = {}

    def _fake_uvicorn_run(app: Any, **kwargs: Any) -> None:
        captured["app"] = app
        captured["kwargs"] = kwargs

    monkeypatch.setattr(uvicorn, "run", _fake_uvicorn_run)

    bridge_main.main()
    out = capsys.readouterr().out

    expected_cert = tmp_path / ".certs" / "my-pc.tail99.ts.net.crt"
    expected_key = tmp_path / ".certs" / "my-pc.tail99.ts.net.key"
    assert captured["kwargs"] == {
        "host": "100.77.88.99",
        "port": 9443,
        "ssl_certfile": str(expected_cert),
        "ssl_keyfile": str(expected_key),
    }

    uris = re.findall(r"antigravity-rc://pair\?\S+", out)
    assert len(uris) == 1
    qs = parse_qs(urlparse(uris[0]).query)
    assert qs["v"] == ["2"]
    assert qs["host"] == ["my-pc.tail99.ts.net"]
    assert qs["port"] == ["9443"]
    assert qs["tls"] == ["1"]
    assert "exp" in qs
    startup_code = qs["code"][0]

    # Shared PairingCodeStore in create_app allows immediate POST /v1/pair exchange
    with TestClient(captured["app"]) as client:
        pair_resp = client.post(
            "/v1/pair",
            json={"code": startup_code, "device_name": "Startup iPad", "platform": "ipados"},
        )
        assert pair_resp.status_code == 200
        assert pair_resp.json()["device_id"].startswith("dev_")
        assert (
            client.post(
                "/v1/pair",
                json={"code": startup_code, "device_name": "Replay", "platform": "ipados"},
            ).status_code
            == 401
        )

    # Legacy ARC_QR_V1=1 prints static token URI
    monkeypatch.setenv("ARC_QR_V1", "1")
    bridge_main.main()
    out_v1 = capsys.readouterr().out
    uris_v1 = re.findall(r"antigravity-rc://pair\?\S+", out_v1)
    assert len(uris_v1) == 1
    qs_v1 = parse_qs(urlparse(uris_v1[0]).query)
    assert "v" not in qs_v1
    assert "code" not in qs_v1
    assert "token" in qs_v1
    assert qs_v1["tls"] == ["1"]


def test_ws_heartbeat_ping_pong_timeout_and_stripped_token(tmp_path: Path) -> None:
    allowed_dir = tmp_path / "allowed"
    allowed_dir.mkdir(parents=True, exist_ok=True)
    master_token = "master-secret-token-256bit"
    config = BridgeConfig(
        allowed_workspaces=[allowed_dir],
        token_file=tmp_path / ".bridge_token",
        devices_file=tmp_path / ".bridge_devices.json",
        audit_log_file=tmp_path / ".bridge_audit.jsonl",
        ws_ping_interval_s=0.05,
        ws_pong_timeout_s=0.18,
    )
    ws_hub = WsHub()
    codes = PairingCodeStore()
    devices = DeviceTokenStore(config.devices_file)
    app = create_app(
        config,
        token=master_token,
        registry=SessionRegistry(),
        ring_buffer=EventRingBuffer(max_events=50),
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
            json={"code": code, "device_name": "Heartbeat iPad", "platform": "ipados"},
        ).json()
        dev_id = paired["device_id"]
        dev_token = paired["token"]

        # Padded device token passes first-frame auth AND _is_ws_subject_active check
        with client.websocket_connect("/v1/ws") as ws:
            ws.send_json({"v": 1, "type": "auth", "token": f"  {dev_token}  "})
            ack = ws.receive_json()
            assert ack["type"] == "auth_ok"
            assert ack["device_id"] == dev_id

            # Answer 4 server pings with pong (>200ms total > 180ms timeout) to keep WS alive
            for _ in range(4):
                ping_msg = ws.receive_json()
                assert ping_msg == {"v": 1, "type": "ping"}
                ws.send_json({"v": 1, "type": "pong"})

            # Stop answering pings: server closes silent connection with 1001 after pong timeout
            with pytest.raises(WebSocketDisconnect) as exc_info:
                while True:
                    msg = ws.receive_json()
                    assert msg == {"v": 1, "type": "ping"}
            assert exc_info.value.code == 1001

    assert ws_hub.client_count == 0


def test_ws_disabled_heartbeat_stays_connected_and_pong_requires_v1(tmp_path: Path) -> None:
    allowed_dir = tmp_path / "allowed"
    allowed_dir.mkdir(parents=True, exist_ok=True)
    master_token = "master-secret-token-256bit"
    config = BridgeConfig(
        allowed_workspaces=[allowed_dir],
        token_file=tmp_path / ".bridge_token",
        devices_file=tmp_path / ".bridge_devices.json",
        audit_log_file=tmp_path / ".bridge_audit.jsonl",
        ws_ping_interval_s=0.0,
        ws_pong_timeout_s=0.0,
    )
    registry = SessionRegistry()
    session = registry.upsert_session(source="acp", native_id="no-hb", state="ready")
    app = create_app(
        config,
        token=master_token,
        registry=registry,
        ring_buffer=EventRingBuffer(max_events=50),
        ws_hub=WsHub(),
        supervisor=_StubSupervisor(),
        desktop_hub=_StubDesktopHub(),
        pairing_codes=PairingCodeStore(),
        device_store=DeviceTokenStore(config.devices_file),
    )

    with TestClient(app) as client, client.websocket_connect("/v1/ws") as ws:
        ws.send_json({"v": 1, "type": "auth", "token": master_token})
        assert ws.receive_json()["type"] == "auth_ok"

        # Socket stays open and processes subscribe when heartbeat is disabled (0, 0)
        ws.send_json(
            {
                "v": 1,
                "type": "subscribe",
                "session_id": session.session_id,
                "last_seq": 0,
            }
        )
        replay = ws.receive_json()
        assert replay["type"] == "replay_complete"
        assert replay["session_id"] == session.session_id

        # Non-v1 pong is rejected with invalid_ws_frame rather than silently accepted
        ws.send_json({"v": 2, "type": "pong"})
        err = ws.receive_json()
        assert err["type"] == "error"
        assert err["data"]["code"] == "invalid_ws_frame"
