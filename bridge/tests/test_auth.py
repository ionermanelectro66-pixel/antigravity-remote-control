import hashlib
import json
from datetime import UTC, datetime, timedelta
from pathlib import Path
from urllib.parse import quote

import pytest

from bridge.auth import (
    DeviceTokenStore,
    PairingCodeStore,
    SlidingWindowRateLimiter,
    WorkspaceForbiddenError,
    append_audit_event,
    build_pairing_uri,
    load_or_create_token,
    render_qr_ascii,
    validate_workspace_path,
    verify_token,
)
from bridge.config import BridgeConfig


def test_token_generation_and_constant_time_verify(tmp_path: Path) -> None:
    token_path = tmp_path / "nested" / "token.txt"
    t1 = load_or_create_token(token_path)
    t2 = load_or_create_token(token_path)
    assert t1 == t2
    assert len(t1) >= 40
    assert verify_token(t1, t1) is True
    assert verify_token(t1 + "x", t1) is False
    assert verify_token("", t1) is False
    assert verify_token("", "") is False


def test_empty_token_file_regenerates(tmp_path: Path) -> None:
    token_path = tmp_path / "token.txt"
    token_path.write_text("   \n", encoding="utf-8")
    token = load_or_create_token(token_path)
    assert len(token) >= 40
    assert token_path.read_text(encoding="utf-8").strip() == token


def test_validate_workspace_allows_subdir_and_blocks_escape(tmp_path: Path) -> None:
    root = tmp_path / "projects"
    sub = root / "my-app"
    outside = tmp_path / "secrets"
    sub.mkdir(parents=True)
    outside.mkdir(parents=True)

    assert validate_workspace_path(str(sub), [root]) == sub.resolve()
    assert validate_workspace_path(str(root), [root]) == root.resolve()

    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(sub / ".." / ".." / "secrets"), [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(outside), [root])


def test_validate_workspace_blocks_traversal_url_encoding_whitespace_and_nondir(
    tmp_path: Path,
) -> None:
    root = tmp_path / "projects"
    sub = root / "my-app"
    sub.mkdir(parents=True)
    file_inside = root / "notes.txt"
    file_inside.write_text("hello", encoding="utf-8")

    # Dot-dot traversal even when landing inside root
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(sub / ".." / "my-app"), [root])

    # URL-encoded traversal or URL-encoded valid path
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(f"{root}/%2e%2e/secrets", [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(quote(str(sub), safe=""), [root])

    # Empty, whitespace-only, or unstripped whitespace
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path("", [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path("   ", [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(f" {sub} ", [root])

    # Non-directory (file) and non-existent directory
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(file_inside), [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(root / "missing-dir"), [root])

    # Relative path and empty allowlist
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path("my-app", [root])
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(sub), [])

    # Cross-drive path comparison should raise WorkspaceForbiddenError (not ValueError)
    other_drive = (
        Path(r"C:\Windows")
        if root.drive.upper() != "C:"
        else Path(r"D:\antigravity remote control")
    )
    with pytest.raises(WorkspaceForbiddenError):
        validate_workspace_path(str(other_drive), [root])


def test_pairing_uri_format_and_qr_ascii() -> None:
    uri = build_pairing_uri("192.168.1.50", 8787, "abc_123")
    assert uri == "antigravity-rc://pair?host=192.168.1.50&port=8787&token=abc_123"

    encoded_uri = build_pairing_uri("100.64.0.1", 8787, "tok+a/b=c")
    assert encoded_uri == "antigravity-rc://pair?host=100.64.0.1&port=8787&token=tok%2Ba%2Fb%3Dc"

    qr = render_qr_ascii(uri)
    assert isinstance(qr, str)
    lines = qr.splitlines()
    assert len(lines) >= 15


def test_bridge_config_defaults_and_env_override(monkeypatch: pytest.MonkeyPatch) -> None:
    cfg = BridgeConfig()
    assert cfg.host == "0.0.0.0"
    assert cfg.port == 8787
    assert cfg.ring_buffer_size == 500
    assert cfg.acp_request_timeout_s == 60.0
    assert cfg.permission_timeout_s == 300.0
    assert cfg.agy_binary == "agy"
    assert Path(r"D:\Projects") in cfg.allowed_workspaces
    assert Path(r"D:\antigravity remote control") in cfg.allowed_workspaces
    assert cfg.token_file == Path(r"D:\antigravity remote control\bridge\.bridge_token")

    monkeypatch.setenv("ARC_PORT", "9001")
    monkeypatch.setenv("ARC_HOST", "127.0.0.1")
    overridden = BridgeConfig()
    assert overridden.port == 9001
    assert overridden.host == "127.0.0.1"


def test_bridge_config_v2_defaults_and_env_override(monkeypatch: pytest.MonkeyPatch) -> None:
    cfg = BridgeConfig()
    assert cfg.bind_mode == "auto"
    assert cfg.ssl_certfile is None
    assert cfg.ssl_keyfile is None
    assert cfg.tailscale_cert_auto is False
    assert cfg.public_host is None
    assert cfg.public_port == 443
    assert cfg.pairing_code_ttl_s == 300
    assert cfg.devices_file == Path(r"D:\antigravity remote control\bridge\.bridge_devices.json")
    assert cfg.audit_log_file == Path(r"D:\antigravity remote control\bridge\.bridge_audit.jsonl")
    assert cfg.ws_ping_interval_s == 20.0
    assert cfg.ws_pong_timeout_s == 60.0

    monkeypatch.setenv("ARC_BIND_MODE", "tailscale")
    monkeypatch.setenv("ARC_TAILSCALE_CERT_AUTO", "true")
    monkeypatch.setenv("ARC_PUBLIC_HOST", "my-pc.ts.net")
    monkeypatch.setenv("ARC_PUBLIC_PORT", "8443")
    overridden = BridgeConfig()
    assert overridden.bind_mode == "tailscale"
    assert overridden.tailscale_cert_auto is True
    assert overridden.public_host == "my-pc.ts.net"
    assert overridden.public_port == 8443


def test_pairing_code_store_single_use_and_ttl_expiry() -> None:
    now = [datetime(2026, 12, 6, 12, 0, 0, tzinfo=UTC)]
    store = PairingCodeStore(now_fn=lambda: now[0])

    code, expires_at = store.issue(ttl_s=300)
    assert len(code) >= 20
    assert expires_at == now[0] + timedelta(seconds=300)

    assert store.consume(code) is True
    assert store.consume(code) is False
    assert store.consume("") is False
    assert store.consume("nonexistent") is False

    expired_code, _ = store.issue(ttl_s=60)
    now[0] = now[0] + timedelta(seconds=60)
    assert store.consume(expired_code) is False


def test_device_token_store_hashes_persists_verifies_and_revokes(tmp_path: Path) -> None:
    devices_file = tmp_path / "nested" / ".bridge_devices.json"
    store = DeviceTokenStore(devices_file)

    device_id, token = store.issue_device("Pixel 9", "android")
    assert device_id
    assert len(token) >= 40
    assert store.verify_device_token(token) == device_id
    assert store.verify_device_token("wrong-token") is None
    assert store.verify_device_token("") is None

    raw_text = devices_file.read_text(encoding="utf-8")
    expected_hash = hashlib.sha256(token.encode("utf-8")).hexdigest()
    assert token not in raw_text
    assert expected_hash in raw_text

    # Persists across reloads
    reloaded = DeviceTokenStore(devices_file)
    assert reloaded.verify_device_token(token) == device_id
    devices = reloaded.list_devices()
    assert len(devices) == 1
    assert devices[0]["device_id"] == device_id
    assert devices[0]["device_name"] == "Pixel 9"
    assert devices[0]["platform"] == "android"
    assert devices[0]["revoked"] is False
    assert "token_hash" not in devices[0]

    # Revocation takes effect immediately and persists
    assert reloaded.revoke_device(device_id) is True
    assert reloaded.verify_device_token(token) is None
    assert reloaded.revoke_device(device_id) is False
    assert reloaded.revoke_device("unknown-id") is False

    reloaded_after_revoke = DeviceTokenStore(devices_file)
    assert reloaded_after_revoke.verify_device_token(token) is None


def test_sliding_window_rate_limiter_blocks_after_threshold_and_recovers() -> None:
    clock = [100.0]
    limiter = SlidingWindowRateLimiter(max_failures=3, window_s=60, clock=lambda: clock[0])

    assert limiter.allow("10.0.0.1") is True
    limiter.record_failure("10.0.0.1")
    assert limiter.allow("10.0.0.1") is True
    limiter.record_failure("10.0.0.1")
    assert limiter.allow("10.0.0.1") is True
    limiter.record_failure("10.0.0.1")
    assert limiter.allow("10.0.0.1") is False

    # Independent keys are unaffected
    assert limiter.allow("10.0.0.2") is True

    # After window elapses, key is allowed again
    clock[0] = 161.0
    assert limiter.allow("10.0.0.1") is True


def test_append_audit_event_writes_jsonl(tmp_path: Path) -> None:
    audit_file = tmp_path / "logs" / ".bridge_audit.jsonl"
    append_audit_event(
        audit_file,
        {"event": "permission", "device_id": "dev_1", "request_id": "req_1", "decision": "allow"},
    )
    append_audit_event(
        audit_file,
        {"event": "pair", "device_id": "dev_1"},
    )

    lines = audit_file.read_text(encoding="utf-8").splitlines()
    assert len(lines) == 2
    first = json.loads(lines[0])
    second = json.loads(lines[1])
    assert first["device_id"] == "dev_1"
    assert first["request_id"] == "req_1"
    assert first["decision"] == "allow"
    assert "ts" in first
    assert second["event"] == "pair"


def test_build_pairing_uri_v2_and_validation() -> None:
    uri = build_pairing_uri("my-pc.ts.net", 8787, tls=True, code="abc", exp=1700000000)
    assert (
        uri
        == "antigravity-rc://pair?v=2&host=my-pc.ts.net&port=8787&tls=1&code=abc&exp=1700000000"
    )

    uri_no_tls_no_exp = build_pairing_uri("192.168.1.50", 8787, tls=False, code="xyz")
    assert uri_no_tls_no_exp == "antigravity-rc://pair?v=2&host=192.168.1.50&port=8787&tls=0&code=xyz"

    with pytest.raises(ValueError):
        build_pairing_uri("my-pc.ts.net", 8787)
    with pytest.raises(ValueError):
        build_pairing_uri("my-pc.ts.net", 8787, token="tok", code="abc")
    with pytest.raises(ValueError):
        build_pairing_uri("my-pc.ts.net", 8787, code="")
