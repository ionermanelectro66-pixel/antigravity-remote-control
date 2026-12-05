import io
import os
import secrets
from pathlib import Path
from urllib.parse import unquote, urlencode

import qrcode


class WorkspaceForbiddenError(Exception):
    """Raised when a workspace path is invalid or outside allowed roots."""


def load_or_create_token(token_file: Path) -> str:
    """Load an existing bearer token from disk, or generate and persist a new 256-bit token."""
    if token_file.exists():
        existing = token_file.read_text(encoding="utf-8").strip()
        if existing:
            return existing

    token = secrets.token_urlsafe(32)
    token_file.parent.mkdir(parents=True, exist_ok=True)
    token_file.write_text(token, encoding="utf-8")
    return token


def verify_token(provided: str, expected: str) -> bool:
    """Constant-time bearer token verification on UTF-8 bytes."""
    if not provided or not expected:
        return False
    return secrets.compare_digest(provided.encode("utf-8"), expected.encode("utf-8"))


def validate_workspace_path(candidate: str, allowed_roots: list[Path]) -> Path:
    """Validate and resolve a workspace directory against configured allowlisted roots."""
    if not isinstance(candidate, str) or not candidate or candidate != candidate.strip():
        raise WorkspaceForbiddenError("Workspace path must be a non-empty trimmed string.")
    if "\x00" in candidate:
        raise WorkspaceForbiddenError("Workspace path contains a null byte.")
    if unquote(candidate) != candidate:
        raise WorkspaceForbiddenError("URL-encoded workspace paths are forbidden.")

    raw_path = Path(candidate)
    if not raw_path.is_absolute():
        raise WorkspaceForbiddenError("Workspace path must be absolute.")
    if ".." in raw_path.parts:
        raise WorkspaceForbiddenError("Path traversal segments ('..') are forbidden.")

    try:
        resolved_candidate = raw_path.resolve(strict=True)
    except (OSError, RuntimeError) as exc:
        raise WorkspaceForbiddenError(f"Workspace path does not exist: {candidate}") from exc

    if not resolved_candidate.is_dir():
        raise WorkspaceForbiddenError(f"Workspace path is not a directory: {candidate}")

    norm_candidate = os.path.normcase(str(resolved_candidate))
    for root in allowed_roots:
        try:
            resolved_root = root.resolve(strict=False)
            norm_root = os.path.normcase(str(resolved_root))
            common = os.path.commonpath([norm_candidate, norm_root])
        except ValueError:
            continue
        if common == norm_root:
            return resolved_candidate

    raise WorkspaceForbiddenError(f"Workspace path is outside allowed roots: {candidate}")


def build_pairing_uri(host: str, port: int, token: str) -> str:
    """Build the antigravity-rc:// pairing URI with URL-encoded query parameters."""
    if not host or not host.strip():
        raise ValueError("Host must not be empty.")
    if not (1 <= port <= 65535):
        raise ValueError(f"Port must be between 1 and 65535, got {port}.")
    if not token:
        raise ValueError("Token must not be empty.")

    query = urlencode({"host": host, "port": port, "token": token})
    return f"antigravity-rc://pair?{query}"


def render_qr_ascii(uri: str) -> str:
    """Render a pairing URI as an ASCII/UTF-8 QR code suitable for terminal output."""
    qr = qrcode.QRCode(border=1)
    qr.add_data(uri)
    qr.make(fit=True)
    buf = io.StringIO()
    qr.print_ascii(out=buf, invert=True)
    return buf.getvalue().rstrip("\n")
