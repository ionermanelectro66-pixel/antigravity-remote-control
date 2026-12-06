import hashlib
import io
import json
import os
import secrets
import threading
import time
from collections import deque
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlencode

import qrcode

_AUDIT_LOCK = threading.Lock()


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


def _hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


class PairingCodeStore:
    """In-memory single-use, time-limited pairing code registry."""

    def __init__(self, now_fn: Callable[[], datetime] | None = None) -> None:
        self._now_fn = now_fn or (lambda: datetime.now(UTC))
        self._codes: dict[str, datetime] = {}
        self._lock = threading.Lock()

    def issue(self, ttl_s: int) -> tuple[str, datetime]:
        """Issue a new single-use pairing code valid for ``ttl_s`` seconds."""
        if ttl_s < 0:
            raise ValueError("ttl_s must be non-negative.")
        now = self._now_fn()
        expires_at = now + timedelta(seconds=ttl_s)
        code = secrets.token_urlsafe(24)
        with self._lock:
            self._purge_expired_locked(now)
            self._codes[code] = expires_at
        return code, expires_at

    def consume(self, code: str) -> bool:
        """Consume a pairing code once; returns True only if valid and unexpired."""
        if not isinstance(code, str) or not code:
            return False
        now = self._now_fn()
        with self._lock:
            self._purge_expired_locked(now)
            matched_key: str | None = None
            for candidate in self._codes:
                if secrets.compare_digest(candidate.encode("utf-8"), code.encode("utf-8")):
                    matched_key = candidate
            if matched_key is None:
                return False
            expires_at = self._codes.pop(matched_key)
            return now < expires_at

    def _purge_expired_locked(self, now: datetime) -> None:
        expired = [key for key, exp in self._codes.items() if now >= exp]
        for key in expired:
            del self._codes[key]


class DeviceTokenStore:
    """Persistent registry of paired devices storing only SHA-256 token digests."""

    def __init__(self, devices_file: Path) -> None:
        self._devices_file = devices_file
        self._lock = threading.Lock()
        self._records: list[dict[str, Any]] = []
        self._load()

    def issue_device(self, device_name: str, platform: str) -> tuple[str, str]:
        """Issue a new per-device bearer token and persist its SHA-256 hash."""
        clean_name = device_name.strip() or "Unnamed Device"
        clean_platform = platform.strip() or "unknown"
        device_id = f"dev_{secrets.token_hex(8)}"
        raw_token = secrets.token_urlsafe(32)
        record = {
            "device_id": device_id,
            "device_name": clean_name,
            "platform": clean_platform,
            "token_hash": _hash_token(raw_token),
            "created_at": datetime.now(UTC).isoformat(),
            "revoked": False,
            "revoked_at": None,
        }
        with self._lock:
            self._records.append(record)
            self._save_locked()
        return device_id, raw_token

    def verify_device_token(self, token: str) -> str | None:
        """Verify a device token against non-revoked records and return its device_id."""
        if not isinstance(token, str) or not token:
            return None
        candidate_hash = _hash_token(token)
        with self._lock:
            matched_id: str | None = None
            for record in self._records:
                if record.get("revoked"):
                    continue
                stored_hash = record.get("token_hash", "")
                if isinstance(stored_hash, str) and secrets.compare_digest(
                    candidate_hash, stored_hash
                ):
                    matched_id = record["device_id"]
            return matched_id

    def revoke_device(self, device_id: str) -> bool:
        """Immediately revoke a device token by device_id."""
        if not device_id:
            return False
        with self._lock:
            for record in self._records:
                if record.get("device_id") == device_id and not record.get("revoked"):
                    record["revoked"] = True
                    record["revoked_at"] = datetime.now(UTC).isoformat()
                    self._save_locked()
                    return True
            return False

    def list_devices(self, *, include_revoked: bool = True) -> list[dict[str, Any]]:
        """Return device metadata without exposing token hashes."""
        with self._lock:
            result: list[dict[str, Any]] = []
            for record in self._records:
                if not include_revoked and record.get("revoked"):
                    continue
                result.append(
                    {
                        "device_id": record["device_id"],
                        "device_name": record["device_name"],
                        "platform": record["platform"],
                        "created_at": record["created_at"],
                        "revoked": bool(record.get("revoked", False)),
                        "revoked_at": record.get("revoked_at"),
                    }
                )
            return result

    def _load(self) -> None:
        if not self._devices_file.exists():
            self._records = []
            return
        raw = self._devices_file.read_text(encoding="utf-8").strip()
        if not raw:
            self._records = []
            return
        payload = json.loads(raw)
        if isinstance(payload, dict) and isinstance(payload.get("devices"), list):
            self._records = list(payload["devices"])
        elif isinstance(payload, list):
            self._records = list(payload)
        else:
            self._records = []

    def _save_locked(self) -> None:
        self._devices_file.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = self._devices_file.with_name(
            f".{self._devices_file.name}.{secrets.token_hex(4)}.tmp"
        )
        payload = json.dumps({"devices": self._records}, indent=2)
        tmp_path.write_text(payload, encoding="utf-8")
        os.replace(tmp_path, self._devices_file)


class SlidingWindowRateLimiter:
    """In-memory sliding-window failure rate limiter keyed by client identifier."""

    def __init__(
        self,
        max_failures: int = 10,
        window_s: float = 60.0,
        clock: Callable[[], float] | None = None,
    ) -> None:
        if max_failures < 1:
            raise ValueError("max_failures must be at least 1.")
        if window_s <= 0:
            raise ValueError("window_s must be positive.")
        self._max_failures = max_failures
        self._window_s = window_s
        self._clock = clock or time.monotonic
        self._failures: dict[str, deque[float]] = {}
        self._lock = threading.Lock()

    def allow(self, key: str) -> bool:
        """Return True if ``key`` has fewer than ``max_failures`` within the current window."""
        now = self._clock()
        with self._lock:
            self._prune_locked(key, now)
            entries = self._failures.get(key)
            if not entries:
                return True
            return len(entries) < self._max_failures

    def record_failure(self, key: str) -> None:
        """Record an authentication failure for ``key`` at the current timestamp."""
        now = self._clock()
        with self._lock:
            self._prune_locked(key, now)
            entries = self._failures.setdefault(key, deque())
            entries.append(now)

    def _prune_locked(self, key: str, now: float) -> None:
        entries = self._failures.get(key)
        if not entries:
            return
        cutoff = now - self._window_s
        while entries and entries[0] <= cutoff:
            entries.popleft()
        if not entries:
            del self._failures[key]


def append_audit_event(audit_file: Path, event: dict[str, Any]) -> None:
    """Append a structured JSON-lines security/permission event to ``audit_file``."""
    payload = {"ts": datetime.now(UTC).isoformat(), **event}
    line = json.dumps(payload, separators=(",", ":"), default=str) + "\n"
    with _AUDIT_LOCK:
        audit_file.parent.mkdir(parents=True, exist_ok=True)
        with audit_file.open("a", encoding="utf-8") as handle:
            handle.write(line)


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


def build_pairing_uri(
    host: str,
    port: int,
    token: str | None = None,
    *,
    tls: bool = False,
    code: str | None = None,
    exp: int | None = None,
) -> str:
    """Build a v1 (static token) or v2 (single-use code + TLS) antigravity-rc:// pairing URI."""
    if not host or not host.strip():
        raise ValueError("Host must not be empty.")
    if not (1 <= port <= 65535):
        raise ValueError(f"Port must be between 1 and 65535, got {port}.")
    if token is not None and code is not None:
        raise ValueError("Specify either token or code, not both.")

    if code is not None:
        if not code.strip():
            raise ValueError("Pairing code must not be empty.")
        params: dict[str, Any] = {
            "v": 2,
            "host": host,
            "port": port,
            "tls": 1 if tls else 0,
            "code": code,
        }
        if exp is not None:
            params["exp"] = exp
        return f"antigravity-rc://pair?{urlencode(params)}"

    if not token:
        raise ValueError("Token must not be empty.")

    v1_params: dict[str, Any] = {"host": host, "port": port}
    if tls:
        v1_params["tls"] = 1
    v1_params["token"] = token
    return f"antigravity-rc://pair?{urlencode(v1_params)}"


def render_qr_ascii(uri: str) -> str:
    """Render a pairing URI as an ASCII/UTF-8 QR code suitable for terminal output."""
    qr = qrcode.QRCode(border=1)
    qr.add_data(uri)
    qr.make(fit=True)
    buf = io.StringIO()
    qr.print_ascii(out=buf, invert=True)
    return buf.getvalue().rstrip("\n")
