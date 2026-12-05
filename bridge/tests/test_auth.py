from pathlib import Path
from urllib.parse import quote

import pytest

from bridge.auth import (
    WorkspaceForbiddenError,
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
