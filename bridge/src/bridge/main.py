from __future__ import annotations

import ipaddress
import socket

import uvicorn

from bridge.app import create_app
from bridge.auth import build_pairing_uri, load_or_create_token, render_qr_ascii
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


def print_pairing_banner(
    config: BridgeConfig,
    token: str,
    lan_ip: str,
    tailscale_ip: str | None,
) -> None:
    """Print LAN and optional Tailscale pairing URIs and ASCII QR codes to stdout."""
    lan_uri = build_pairing_uri(lan_ip, config.port, token)
    print("=" * 60)
    print("Antigravity Remote Control Bridge")
    print(f"Listening on: http://{config.host}:{config.port}")
    print(f"LAN Pairing URI: {lan_uri}")
    print(render_qr_ascii(lan_uri))

    if tailscale_ip and tailscale_ip != lan_ip:
        ts_uri = build_pairing_uri(tailscale_ip, config.port, token)
        print("-" * 60)
        print(f"Tailscale Pairing URI: {ts_uri}")
        print(render_qr_ascii(ts_uri))

    print("=" * 60)


def main() -> None:
    """Load BridgeConfig, print pairing QR banner, and run the Uvicorn gateway."""
    config = BridgeConfig()
    token = load_or_create_token(config.token_file)
    lan_ip, tailscale_ip = detect_host_ips()
    print_pairing_banner(config, token, lan_ip, tailscale_ip)

    app = create_app(config, token=token)
    uvicorn.run(app, host=config.host, port=config.port)


if __name__ == "__main__":
    main()
