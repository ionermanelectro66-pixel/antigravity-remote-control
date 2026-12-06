from pathlib import Path
from typing import Literal

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


def _default_workspaces() -> list[Path]:
    return [Path(r"D:\Projects"), Path(r"D:\antigravity remote control")]


class BridgeConfig(BaseSettings):
    """Runtime configuration for the Antigravity Remote Control bridge."""

    model_config = SettingsConfigDict(
        env_prefix="ARC_",
        extra="ignore",
    )

    host: str = "0.0.0.0"
    port: int = 8787
    allowed_workspaces: list[Path] = Field(default_factory=_default_workspaces)
    token_file: Path = Path(r"D:\antigravity remote control\bridge\.bridge_token")
    ring_buffer_size: int = 500
    acp_request_timeout_s: float = 60.0
    permission_timeout_s: float = 300.0
    agy_binary: str = "agy"

    bind_mode: Literal["auto", "tailscale", "loopback", "lan"] = "auto"
    ssl_certfile: Path | None = None
    ssl_keyfile: Path | None = None
    tailscale_cert_auto: bool = False
    public_host: str | None = None
    public_port: int = 443
    pairing_code_ttl_s: int = 300
    devices_file: Path = Path(r"D:\antigravity remote control\bridge\.bridge_devices.json")
    audit_log_file: Path = Path(r"D:\antigravity remote control\bridge\.bridge_audit.jsonl")
    ws_ping_interval_s: float = 20.0
    ws_pong_timeout_s: float = 60.0
