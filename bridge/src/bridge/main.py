from __future__ import annotations

import ipaddress
import json
import os
import socket
import subprocess
from datetime import datetime
from pathlib import Path
from typing import Any

import uvicorn

from bridge.app import create_app
from bridge.auth import (
    PairingCodeStore,
    build_pairing_uri,
    load_or_create_token,
    render_qr_ascii,
)
from bridge.config import BridgeConfig

_TAILSCALE_NET = ipaddress.ip_network("100.64.0.0/10")


def detect_host_ips() -> tuple[str, str | None]:
    """Detect the primary LAN IPv4 address and an optional Tailscale CGNAT IPv4 address."""
    candidate_ips: list[str] = []
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            addr = info[4][0]
            if isinstance(addr, str) and addr not in candidate_ips:
                candidate_ips.append(addr)
    except OSError:
        pass

    tailscale_ip: str | None = None
    lan_ip: str | None = None

    for raw_ip in candidate_ips:
        try:
            parsed = ipaddress.ip_address(raw_ip)
        except ValueError:
            continue
        if parsed in _TAILSCALE_NET:
            if tailscale_ip is None:
                tailscale_ip = raw_ip
        elif not parsed.is_loopback and not parsed.is_link_local and lan_ip is None:
            lan_ip = raw_ip

    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect(("8.8.8.8", 80))
            probed = sock.getsockname()[0]
            parsed_probed = ipaddress.ip_address(probed)
            if not parsed_probed.is_loopback and parsed_probed not in _TAILSCALE_NET:
                lan_ip = probed
    except OSError:
        pass

    return (lan_ip or "127.0.0.1", tailscale_ip)


def detect_tailscale_magicdns() -> str | None:
    """Detect this node's Tailscale MagicDNS hostname (trailing dot stripped), if available."""
    try:
        proc = subprocess.run(
            ["tailscale", "status", "--json"],
            capture_output=True,
            text=True,
            timeout=5.0,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0 or not proc.stdout:
        return None
    try:
        payload = json.loads(proc.stdout)
    except ValueError:
        return None
    if not isinstance(payload, dict):
        return None
    self_info = payload.get("Self")
    if not isinstance(self_info, dict):
        return None
    dns_name = self_info.get("DNSName")
    if not isinstance(dns_name, str):
        return None
    cleaned = dns_name.strip().rstrip(".")
    return cleaned or None


def resolve_bind_host(config: BridgeConfig, lan_ip: str, tailscale_ip: str | None) -> str:
    """Resolve the socket bind host according to ``config.bind_mode``."""
    if config.bind_mode == "loopback":
        return "127.0.0.1"
    if config.bind_mode == "tailscale":
        return tailscale_ip or "127.0.0.1"
    if config.bind_mode == "lan":
        return lan_ip or "127.0.0.1"
    return config.host


def ensure_tailscale_tls_certs(dns_name: str, cert_dir: Path) -> tuple[Path, Path] | None:
    """Generate or locate Let's Encrypt TLS certs for ``dns_name`` via ``tailscale cert``."""
    clean_dns = dns_name.strip().rstrip(".")
    if not clean_dns or "/" in clean_dns or "\\" in clean_dns or ".." in clean_dns:
        return None

    cert_dir.mkdir(parents=True, exist_ok=True)
    cert_file = cert_dir / f"{clean_dns}.crt"
    key_file = cert_dir / f"{clean_dns}.key"

    try:
        proc = subprocess.run(
            [
                "tailscale",
                "cert",
                "--cert-file",
                str(cert_file),
                "--key-file",
                str(key_file),
                clean_dns,
            ],
            capture_output=True,
            text=True,
            timeout=30.0,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        proc = None

    if (
        proc is not None
        and proc.returncode == 0
        and cert_file.is_file()
        and key_file.is_file()
        and cert_file.stat().st_size > 0
        and key_file.stat().st_size > 0
    ):
        return cert_file, key_file

    if (
        cert_file.is_file()
        and key_file.is_file()
        and cert_file.stat().st_size > 0
        and key_file.stat().st_size > 0
    ):
        return cert_file, key_file
    return None


def resolve_tls_certs(
    config: BridgeConfig,
    magicdns_host: str | None,
) -> tuple[Path, Path] | None:
    """Resolve local TLS certificate/key paths from config or automatic Tailscale certs."""
    if config.ssl_certfile is not None or config.ssl_keyfile is not None:
        if config.ssl_certfile is None or config.ssl_keyfile is None:
            raise ValueError("Both ARC_SSL_CERTFILE and ARC_SSL_KEYFILE must be configured.")
        return config.ssl_certfile, config.ssl_keyfile

    if config.tailscale_cert_auto and magicdns_host:
        cert_dir = config.token_file.parent / ".certs"
        return ensure_tailscale_tls_certs(magicdns_host, cert_dir)

    return None


def _build_uri_for_target(
    host: str,
    port: int,
    *,
    token: str | None,
    tls: bool,
    pairing_code: str | None,
    pairing_expires_at: datetime | None,
) -> str:
    if pairing_code is not None:
        exp_ts = int(pairing_expires_at.timestamp()) if pairing_expires_at is not None else None
        return build_pairing_uri(host, port, tls=tls, code=pairing_code, exp=exp_ts)
    return build_pairing_uri(host, port, token, tls=tls)


def print_pairing_banner(
    config: BridgeConfig,
    token: str | None,
    lan_ip: str,
    tailscale_ip: str | None,
    *,
    pairing_code: str | None = None,
    pairing_expires_at: datetime | None = None,
    magicdns_host: str | None = None,
    use_tls: bool | None = None,
    listen_host: str | None = None,
) -> None:
    """Print LAN, Tailscale/MagicDNS, and optional remote pairing URIs and ASCII QR codes."""
    local_tls = (
        use_tls
        if use_tls is not None
        else bool(config.ssl_certfile is not None and config.ssl_keyfile is not None)
    )
    scheme = "https" if local_tls else "http"
    bound_host = listen_host or config.host

    targets: list[tuple[str, str, int, bool]] = []
    if config.bind_mode in {"auto", "lan"}:
        targets.append(("LAN Pairing URI", lan_ip, config.port, local_tls))

    if config.bind_mode in {"auto", "tailscale"}:
        effective_magicdns = (
            magicdns_host if (config.bind_mode == "auto" or tailscale_ip is not None) else None
        )
        ts_host = effective_magicdns or (
            tailscale_ip
            if tailscale_ip and (config.bind_mode == "tailscale" or tailscale_ip != lan_ip)
            else None
        )
        if ts_host:
            targets.append(("Tailscale Pairing URI", ts_host, config.port, local_tls))
        elif config.bind_mode == "tailscale" and not config.public_host:
            targets.append(("Loopback Pairing URI", "127.0.0.1", config.port, local_tls))

    if config.bind_mode == "loopback" and not config.public_host:
        targets.append(("Loopback Pairing URI", "127.0.0.1", config.port, local_tls))

    if config.public_host and config.public_host.strip():
        targets.append(("Remote Pairing URI", config.public_host.strip(), config.public_port, True))

    print("=" * 60)
    print("Antigravity Remote Control Bridge")
    print(f"Listening on: {scheme}://{bound_host}:{config.port} (bind_mode={config.bind_mode})")
    if pairing_code is not None:
        print(f"Pairing mode: v2 single-use code (ttl={config.pairing_code_ttl_s}s)")
    else:
        print("Pairing mode: v1 static token")

    for idx, (label, host, port, tls) in enumerate(targets):
        if idx > 0:
            print("-" * 60)
        uri = _build_uri_for_target(
            host,
            port,
            token=token,
            tls=tls,
            pairing_code=pairing_code,
            pairing_expires_at=pairing_expires_at,
        )
        print(f"{label}: {uri}")
        print(render_qr_ascii(uri))

    print("=" * 60)


def _env_truthy(name: str) -> bool:
    return os.environ.get(name, "").strip().lower() in {"1", "true", "yes", "on"}


def main() -> None:
    """Load BridgeConfig, resolve bind/TLS settings, print pairing QR banner, and run Uvicorn."""
    config = BridgeConfig()
    token = load_or_create_token(config.token_file)
    lan_ip, tailscale_ip = detect_host_ips()
    magicdns_host = detect_tailscale_magicdns()
    bind_host = resolve_bind_host(config, lan_ip, tailscale_ip)
    tls_certs = resolve_tls_certs(config, magicdns_host)
    use_local_tls = tls_certs is not None

    pairing_codes = PairingCodeStore()
    if _env_truthy("ARC_QR_V1"):
        pairing_code: str | None = None
        pairing_expires_at: datetime | None = None
    else:
        pairing_code, pairing_expires_at = pairing_codes.issue(ttl_s=config.pairing_code_ttl_s)

    print_pairing_banner(
        config,
        token,
        lan_ip,
        tailscale_ip,
        pairing_code=pairing_code,
        pairing_expires_at=pairing_expires_at,
        magicdns_host=magicdns_host,
        use_tls=use_local_tls,
        listen_host=bind_host,
    )

    app = create_app(config, token=token, pairing_codes=pairing_codes)
    uvicorn_kwargs: dict[str, Any] = {
        "host": bind_host,
        "port": config.port,
    }
    if tls_certs is not None:
        cert_file, key_file = tls_certs
        uvicorn_kwargs["ssl_certfile"] = str(cert_file)
        uvicorn_kwargs["ssl_keyfile"] = str(key_file)
    uvicorn.run(app, **uvicorn_kwargs)


if __name__ == "__main__":
    main()
