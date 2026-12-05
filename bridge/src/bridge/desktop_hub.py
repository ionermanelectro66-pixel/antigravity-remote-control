from __future__ import annotations

import ctypes
import json
import os
import sys
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

import httpx
from pydantic import BaseModel

_PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
_STILL_ACTIVE = 259
_CONNECT_SERVICE = "product.v1.ConversationService"


class DesktopHubUnavailableError(Exception):
    """Raised when no live Antigravity Desktop hub is reachable."""


class HubEndpoint(BaseModel):
    """Connection metadata parsed from an active Desktop ``hub_*.json`` lockfile."""

    pid: int
    http_port: int
    https_port: int | None = None
    csrf_token: str
    ls_version: str = ""


def _default_daemon_dir() -> Path:
    return Path.home() / ".gemini" / "antigravity" / "daemon"


def is_pid_alive(pid: int) -> bool:
    """Return True if ``pid`` refers to a currently running OS process."""
    if pid <= 0:
        return False

    if sys.platform == "win32":
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel32.OpenProcess.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_uint32]
        kernel32.OpenProcess.restype = ctypes.c_void_p
        kernel32.GetExitCodeProcess.argtypes = [
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_uint32),
        ]
        kernel32.GetExitCodeProcess.restype = ctypes.c_int
        kernel32.CloseHandle.argtypes = [ctypes.c_void_p]
        kernel32.CloseHandle.restype = ctypes.c_int

        handle = kernel32.OpenProcess(_PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
        if not handle:
            return False
        try:
            exit_code = ctypes.c_uint32()
            ok = kernel32.GetExitCodeProcess(handle, ctypes.byref(exit_code))
            return bool(ok and exit_code.value == _STILL_ACTIVE)
        finally:
            kernel32.CloseHandle(handle)

    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def _parse_hub_file(path: Path) -> HubEndpoint | None:
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None

    if not isinstance(raw, dict):
        return None

    pid = raw.get("pid")
    http_port = raw.get("httpPort")
    https_port = raw.get("httpsPort")
    csrf_token = raw.get("csrfToken")
    ls_version = raw.get("lsVersion", "")

    if isinstance(pid, bool) or not isinstance(pid, int) or pid <= 0:
        return None
    if isinstance(http_port, bool) or not isinstance(http_port, int) or http_port <= 0:
        return None
    if https_port is not None and (
        isinstance(https_port, bool) or not isinstance(https_port, int) or https_port <= 0
    ):
        return None
    if not isinstance(csrf_token, str) or not csrf_token:
        return None
    if not isinstance(ls_version, str):
        ls_version = str(ls_version)

    return HubEndpoint(
        pid=pid,
        http_port=http_port,
        https_port=https_port,
        csrf_token=csrf_token,
        ls_version=ls_version,
    )


class DesktopHubClient:
    """Discovers the local Antigravity Desktop hub and calls ``ConversationService`` RPCs."""

    def __init__(
        self,
        daemon_dir: Path | None = None,
        pid_alive_fn: Callable[[int], bool] = is_pid_alive,
        transport: httpx.AsyncBaseTransport | None = None,
        cache_ttl_s: float = 5.0,
        timeout_s: float = 5.0,
    ) -> None:
        self._daemon_dir = daemon_dir if daemon_dir is not None else _default_daemon_dir()
        self._pid_alive_fn = pid_alive_fn
        self._transport = transport
        self._cache_ttl_s = cache_ttl_s
        self._timeout_s = timeout_s
        self._cached_endpoint: HubEndpoint | None = None
        self._cache_expires_at: float = 0.0

    def _invalidate_cache(self) -> None:
        self._cached_endpoint = None
        self._cache_expires_at = 0.0

    def discover(self, force: bool = False) -> HubEndpoint | None:
        """Find a live ``hub_*.json`` endpoint, using a short TTL cache unless ``force=True``."""
        now = time.monotonic()
        if not force and self._cached_endpoint is not None and now < self._cache_expires_at:
            return self._cached_endpoint

        self._invalidate_cache()
        if not self._daemon_dir.is_dir():
            return None

        candidates: list[tuple[float, str, Path]] = []
        for path in self._daemon_dir.glob("hub_*.json"):
            try:
                mtime = path.stat().st_mtime
            except OSError:
                continue
            candidates.append((mtime, path.name, path))

        candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)

        for _, _, path in candidates:
            endpoint = _parse_hub_file(path)
            if endpoint is None:
                continue
            if self._pid_alive_fn(endpoint.pid):
                self._cached_endpoint = endpoint
                self._cache_expires_at = time.monotonic() + self._cache_ttl_s
                return endpoint

        return None

    def is_available(self) -> bool:
        """Return True if a live Antigravity Desktop hub endpoint is currently discovered."""
        return self.discover() is not None

    async def _call_rpc(self, method: str, payload: dict[str, Any]) -> dict[str, Any]:
        endpoint = self.discover()
        if endpoint is None:
            raise DesktopHubUnavailableError("No live Antigravity Desktop hub found.")

        url = f"http://127.0.0.1:{endpoint.http_port}/{_CONNECT_SERVICE}/{method}"
        headers = {
            "Content-Type": "application/json",
            "Connect-Protocol-Version": "1",
            "x-antigravity-csrf-token": endpoint.csrf_token,
        }

        try:
            async with httpx.AsyncClient(
                transport=self._transport,
                timeout=self._timeout_s,
            ) as client:
                response = await client.post(url, json=payload, headers=headers)
                response.raise_for_status()
                data = response.json()
        except (httpx.HTTPError, ValueError) as exc:
            self._invalidate_cache()
            raise DesktopHubUnavailableError(f"Desktop hub RPC {method} failed: {exc}") from exc

        if not isinstance(data, dict):
            self._invalidate_cache()
            raise DesktopHubUnavailableError(
                f"Desktop hub RPC {method} returned non-object JSON payload."
            )

        return data

    async def list_conversations(self, page_size: int = 20) -> list[dict[str, Any]]:
        """List Desktop conversations, returning ``[]`` if the hub is unavailable or errors."""
        if self.discover() is None:
            return []

        try:
            data = await self._call_rpc("ListConversations", {"pageSize": page_size})
        except DesktopHubUnavailableError:
            return []

        conversations = data.get("conversations", [])
        if not isinstance(conversations, list):
            return []
        return [item for item in conversations if isinstance(item, dict)]

    async def get_conversation(self, conversation_id: str) -> dict[str, Any]:
        """Fetch a single Desktop conversation by ID."""
        return await self._call_rpc("GetConversation", {"conversationId": conversation_id})

    async def create_conversation(
        self,
        prompt: str,
        title: str | None = None,
        project_id: str | None = None,
    ) -> dict[str, Any]:
        """Create a new Desktop conversation with an initial prompt."""
        payload: dict[str, Any] = {"prompt": prompt}
        if title is not None:
            payload["title"] = title
        if project_id is not None:
            payload["projectId"] = project_id
        return await self._call_rpc("CreateConversation", payload)

    async def send_prompt(self, conversation_id: str, text: str) -> dict[str, Any]:
        """Send a follow-up prompt to an existing Desktop conversation."""
        return await self._call_rpc(
            "UpdateConversation",
            {"conversationId": conversation_id, "prompt": text},
        )
