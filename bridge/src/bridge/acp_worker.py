import asyncio
import contextlib
import inspect
import json
import subprocess
import sys
import uuid
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any

from bridge.config import BridgeConfig
from bridge.models import (
    PendingPermission,
    PermissionDecision,
    SessionView,
    WsEnvelope,
)
from bridge.registry import SessionNotFoundError, SessionRegistry
from bridge.ring_buffer import EventRingBuffer

STREAM_READER_LIMIT = 10 * 1024 * 1024  # 10 MB
PROTOCOL_VERSION = 1
CLIENT_INFO = {"name": "antigravity-remote-bridge", "version": "0.1.0"}


class AcpError(Exception):
    """Base error for ACP worker and supervisor operations."""


class AcpRpcError(AcpError):
    """Raised when the ACP server returns a JSON-RPC error object."""

    def __init__(self, code: int, message: str, data: Any = None) -> None:
        super().__init__(f"ACP JSON-RPC error {code}: {message}")
        self.code = code
        self.message = message
        self.data = data


class AcpTimeoutError(AcpError):
    """Raised when an ACP JSON-RPC request exceeds its timeout."""


class AcpProcessError(AcpError):
    """Raised when the ACP subprocess fails or exits unexpectedly."""


@dataclass(slots=True)
class _PendingRpcPermission:
    request_id: str
    rpc_id: int | str
    options: list[dict[str, Any]]
    watchdog_task: asyncio.Task[None]


def _extract_text(payload: dict[str, Any]) -> str:
    content = payload.get("content")
    if isinstance(content, dict):
        return str(content.get("text", ""))
    if isinstance(content, list):
        parts = [
            str(item.get("text", ""))
            for item in content
            if isinstance(item, dict) and "text" in item
        ]
        return "".join(parts)
    if isinstance(content, str):
        return content
    return str(payload.get("text", ""))


def _normalize_tool_status(raw_status: Any) -> str:
    if raw_status is None:
        return "running"
    status = str(raw_status).lower()
    if status in {"pending", "in_progress", "running"}:
        return "running"
    if status in {"completed", "done", "success"}:
        return "completed"
    if status in {"failed", "error", "cancelled"}:
        return "failed"
    return str(raw_status)


def _extract_output_preview(payload: dict[str, Any]) -> str:
    if "output_preview" in payload and payload["output_preview"] is not None:
        return str(payload["output_preview"])
    raw_output = payload.get("rawOutput")
    if raw_output is not None:
        if isinstance(raw_output, str):
            return raw_output
        return json.dumps(raw_output)
    content = payload.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, dict):
                if "text" in item:
                    parts.append(str(item["text"]))
                elif isinstance(item.get("content"), dict) and "text" in item["content"]:
                    parts.append(str(item["content"]["text"]))
        return "\n".join(parts)
    return ""


def _extract_tool_call(payload: dict[str, Any]) -> dict[str, Any]:
    raw_args = payload.get("args") or payload.get("rawInput") or payload.get("input") or {}
    if isinstance(raw_args, dict):
        args: dict[str, Any] = raw_args
    else:
        args = {"value": raw_args}

    return {
        "call_id": str(
            payload.get("call_id") or payload.get("toolCallId") or payload.get("id") or ""
        ),
        "name": str(
            payload.get("name")
            or payload.get("title")
            or payload.get("toolName")
            or payload.get("kind")
            or "tool"
        ),
        "args": args,
        "status": _normalize_tool_status(payload.get("status")),
        "output_preview": _extract_output_preview(payload),
    }


def _select_permission_option_id(
    options: list[dict[str, Any]],
    decision: PermissionDecision,
) -> str | None:
    if not options:
        return None

    if decision == "approve":
        preferred_kinds = ("allow_once", "allow_always", "allow", "approve")
        token_prefixes = ("allow", "approve", "yes")
    else:
        preferred_kinds = ("reject_once", "reject_always", "reject", "deny")
        token_prefixes = ("reject", "deny", "cancel", "no")

    for kind in preferred_kinds:
        for opt in options:
            if str(opt.get("kind", "")).lower() == kind and "optionId" in opt:
                return str(opt["optionId"])

    for opt in options:
        opt_id = opt.get("optionId")
        if opt_id is None:
            continue
        kind_val = str(opt.get("kind", "")).lower()
        id_val = str(opt_id).lower()
        name_val = str(opt.get("name", "")).lower()
        if (any(
            val.startswith(prefix)
            for val in (kind_val, id_val, name_val)
            for prefix in token_prefixes
        )):
            return str(opt_id)

    return None


class AcpWorker:
    """Supervises a single `agy acp --stdio` subprocess over newline-delimited JSON-RPC 2.0."""

    def __init__(
        self,
        *,
        cwd: Path,
        registry: SessionRegistry,
        ring_buffer: EventRingBuffer,
        command: Sequence[str] | None = None,
        model: str | None = None,
        on_event: Callable[[WsEnvelope], Any] | None = None,
        acp_request_timeout_s: float = 60.0,
        permission_timeout_s: float = 300.0,
    ) -> None:
        self._command = list(command) if command is not None else ["agy", "acp", "--stdio"]
        self._cwd = cwd
        self._model = model
        self._registry = registry
        self._ring_buffer = ring_buffer
        self._on_event = on_event
        self._acp_request_timeout_s = acp_request_timeout_s
        self._permission_timeout_s = permission_timeout_s

        self._proc: asyncio.subprocess.Process | None = None
        self._reader_task: asyncio.Task[None] | None = None
        self._stderr_task: asyncio.Task[None] | None = None
        self._write_lock = asyncio.Lock()
        self._next_rpc_id = 1
        self._pending_requests: dict[int | str, asyncio.Future[Any]] = {}
        self._pending_permissions: dict[str, _PendingRpcPermission] = {}
        self._native_id: str | None = None
        self._session_id: str | None = None
        self._closed = False

    @property
    def session_id(self) -> str | None:
        """Unified session identifier (`acp:<native_id>`) once initialized."""
        return self._session_id

    @property
    def native_id(self) -> str | None:
        """Native ACP session ID returned by `session/new`."""
        return self._native_id

    @property
    def process(self) -> asyncio.subprocess.Process | None:
        """Underlying subprocess handle, if spawned."""
        return self._proc

    async def start(self) -> None:
        """Spawn the ACP subprocess and complete `initialize` + `session/new`."""
        if self._proc is not None:
            return
        if self._closed:
            raise AcpProcessError("Cannot start a closed AcpWorker.")

        spawn_kwargs: dict[str, Any] = {}
        if sys.platform == "win32":
            spawn_kwargs["creationflags"] = subprocess.CREATE_NO_WINDOW

        self._proc = await asyncio.create_subprocess_exec(
            *self._command,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            cwd=str(self._cwd),
            limit=STREAM_READER_LIMIT,
            **spawn_kwargs,
        )
        self._reader_task = asyncio.create_task(self._reader_loop())
        self._stderr_task = asyncio.create_task(self._drain_stderr())

        try:
            await self._rpc_request(
                "initialize",
                {
                    "protocolVersion": PROTOCOL_VERSION,
                    "clientInfo": CLIENT_INFO,
                },
            )
            session_params: dict[str, Any] = {
                "cwd": str(self._cwd),
                "mcpServers": [],
            }
            if self._model is not None:
                session_params["model"] = self._model

            session_res = await self._rpc_request("session/new", session_params)
            native_id = (
                str(session_res.get("sessionId"))
                if isinstance(session_res, dict) and session_res.get("sessionId")
                else uuid.uuid4().hex
            )
            self._native_id = native_id
            self._session_id = self._registry.make_session_id("acp", native_id)
            self._registry.upsert_session(
                source="acp",
                native_id=native_id,
                state="ready",
                title=self._cwd.name or str(self._cwd),
                cwd=str(self._cwd),
            )
        except BaseException:
            await self.close()
            raise

    async def send_prompt(self, text: str) -> None:
        """Send a `session/prompt` turn and wait for its completion response."""
        if self._closed or self._session_id is None or self._native_id is None:
            raise AcpProcessError("AcpWorker is not started or is closed.")

        self._registry.update_state(self._session_id, "running")
        await self._emit_event("session_state", {"state": "running"})

        try:
            await self._rpc_request(
                "session/prompt",
                {
                    "sessionId": self._native_id,
                    "prompt": [{"type": "text", "text": text}],
                },
            )
        except Exception as exc:
            if not self._closed:
                with contextlib.suppress(SessionNotFoundError):
                    self._registry.update_state(self._session_id, "error")
                await self._emit_event(
                    "error",
                    {
                        "code": "acp_prompt_error",
                        "message": str(exc),
                        "retryable": isinstance(exc, AcpTimeoutError),
                    },
                )
            raise

        if not self._closed:
            self._registry.update_state(self._session_id, "idle")
            await self._emit_event("session_state", {"state": "idle"})

    async def respond_permission(
        self,
        request_id: str,
        decision: PermissionDecision,
        client_request_id: str | None = None,
    ) -> None:
        """Resolve a pending permission gate and write the JSON-RPC response to ACP."""
        if self._session_id is None:
            raise AcpProcessError("AcpWorker is not started.")

        if client_request_id is not None:
            changed, _ = self._registry.resolve_permission(
                self._session_id,
                request_id,
                decision,
                client_request_id,
            )
            if not changed:
                return
        else:
            session = self._registry.get_session(self._session_id)
            is_active_in_registry = session is not None and any(
                p.request_id == request_id for p in session.pending_permissions
            )
            if is_active_in_registry or request_id not in self._pending_permissions:
                self._registry.resolve_permission(
                    self._session_id,
                    request_id,
                    decision,
                    f"worker:{request_id}",
                )

        pending = self._pending_permissions.pop(request_id, None)
        if pending is None:
            return

        current = asyncio.current_task()
        if pending.watchdog_task is not current and not pending.watchdog_task.done():
            pending.watchdog_task.cancel()

        option_id = _select_permission_option_id(pending.options, decision)
        if option_id is not None:
            result: dict[str, Any] = {
                "outcome": {
                    "outcome": "selected",
                    "optionId": option_id,
                }
            }
        else:
            result = {
                "approved": decision == "approve",
                "decision": decision,
            }

        await self._send_json(
            {
                "jsonrpc": "2.0",
                "id": pending.rpc_id,
                "result": result,
            }
        )
        await self._emit_event(
            "permission_response",
            {
                "request_id": request_id,
                "decision": decision,
                "status": "resolved",
            },
        )

    async def cancel(self) -> None:
        """Send `session/cancel` notification to abort the active turn."""
        if self._closed or self._native_id is None or self._proc is None:
            return
        if self._proc.returncode is not None:
            return
        await self._send_json(
            {
                "jsonrpc": "2.0",
                "method": "session/cancel",
                "params": {"sessionId": self._native_id},
            }
        )

    async def close(self) -> None:
        """Terminate the ACP subprocess tree and cancel background tasks."""
        if self._closed:
            return
        self._closed = True

        for pending in list(self._pending_permissions.values()):
            if not pending.watchdog_task.done():
                pending.watchdog_task.cancel()
        self._pending_permissions.clear()

        for fut in list(self._pending_requests.values()):
            if not fut.done():
                fut.set_exception(AcpProcessError("ACP worker closed."))
        self._pending_requests.clear()

        await self._terminate_process_tree()

        for task in (self._reader_task, self._stderr_task):
            if task is not None and not task.done():
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await task
        self._reader_task = None
        self._stderr_task = None

        if self._session_id is not None:
            with contextlib.suppress(SessionNotFoundError):
                self._registry.update_state(self._session_id, "closed")

    async def _terminate_process_tree(self) -> None:
        proc = self._proc
        if proc is None:
            return

        if proc.stdin is not None:
            with contextlib.suppress(Exception):
                proc.stdin.close()

        if proc.returncode is None:
            if sys.platform == "win32":
                killer = await asyncio.create_subprocess_exec(
                    "taskkill",
                    "/T",
                    "/F",
                    "/PID",
                    str(proc.pid),
                    stdout=asyncio.subprocess.DEVNULL,
                    stderr=asyncio.subprocess.DEVNULL,
                    creationflags=subprocess.CREATE_NO_WINDOW,
                )
                await killer.wait()
            else:
                with contextlib.suppress(ProcessLookupError):
                    proc.terminate()
                try:
                    await asyncio.wait_for(proc.wait(), timeout=2.0)
                except TimeoutError:
                    with contextlib.suppress(ProcessLookupError):
                        proc.kill()
            with contextlib.suppress(Exception):
                await asyncio.wait_for(proc.wait(), timeout=2.0)

    async def _rpc_request(self, method: str, params: dict[str, Any]) -> Any:
        rpc_id = self._next_rpc_id
        self._next_rpc_id += 1
        loop = asyncio.get_running_loop()
        future: asyncio.Future[Any] = loop.create_future()
        self._pending_requests[rpc_id] = future

        try:
            await self._send_json(
                {
                    "jsonrpc": "2.0",
                    "id": rpc_id,
                    "method": method,
                    "params": params,
                }
            )
            return await asyncio.wait_for(future, timeout=self._acp_request_timeout_s)
        except TimeoutError as exc:
            raise AcpTimeoutError(
                f"ACP request {method!r} timed out after {self._acp_request_timeout_s}s"
            ) from exc
        finally:
            self._pending_requests.pop(rpc_id, None)

    async def _send_json(self, payload: dict[str, Any]) -> None:
        proc = self._proc
        if proc is None or proc.stdin is None or proc.returncode is not None:
            raise AcpProcessError("ACP subprocess stdin is not available.")
        line = (json.dumps(payload) + "\n").encode("utf-8")
        async with self._write_lock:
            proc.stdin.write(line)
            await proc.stdin.drain()

    async def _emit_event(self, event_type: str, data: dict[str, Any]) -> None:
        if self._session_id is None:
            return
        envelope = self._ring_buffer.append(self._session_id, "acp", event_type, data)
        if self._on_event is not None:
            outcome = self._on_event(envelope)
            if inspect.isawaitable(outcome):
                await outcome

    async def _drain_stderr(self) -> None:
        if self._proc is None or self._proc.stderr is None:
            return
        try:
            while True:
                line = await self._proc.stderr.readline()
                if not line:
                    break
        except asyncio.CancelledError:
            raise
        except Exception:
            pass

    async def _reader_loop(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        try:
            while True:
                try:
                    raw = await self._proc.stdout.readline()
                except ValueError as exc:
                    await self._emit_event(
                        "error",
                        {
                            "code": "acp_frame_too_large",
                            "message": str(exc),
                            "retryable": False,
                        },
                    )
                    break

                if not raw:
                    break

                text = raw.decode("utf-8", errors="replace").strip()
                if not text:
                    continue

                try:
                    msg = json.loads(text)
                except json.JSONDecodeError as exc:
                    await self._emit_event(
                        "error",
                        {
                            "code": "acp_malformed_json",
                            "message": str(exc),
                            "retryable": False,
                        },
                    )
                    continue

                if isinstance(msg, dict):
                    await self._dispatch_message(msg)
        except asyncio.CancelledError:
            raise
        finally:
            if not self._closed:
                for fut in list(self._pending_requests.values()):
                    if not fut.done():
                        fut.set_exception(AcpProcessError("ACP subprocess exited unexpectedly."))
                self._pending_requests.clear()

    async def _dispatch_message(self, msg: dict[str, Any]) -> None:
        has_id = "id" in msg and msg["id"] is not None
        method = msg.get("method")

        if has_id and method is None:
            rpc_id = msg["id"]
            fut = self._pending_requests.pop(rpc_id, None)
            if fut is not None and not fut.done():
                if "error" in msg and msg["error"] is not None:
                    err = msg["error"]
                    fut.set_exception(
                        AcpRpcError(
                            code=int(err.get("code", -32000)),
                            message=str(err.get("message", "Unknown ACP error")),
                            data=err.get("data"),
                        )
                    )
                else:
                    fut.set_result(msg.get("result"))
            return

        if has_id and isinstance(method, str):
            await self._handle_server_request(msg["id"], method, msg.get("params") or {})
            return

        if isinstance(method, str):
            await self._handle_notification(method, msg.get("params") or {})

    async def _handle_notification(self, method: str, params: dict[str, Any]) -> None:
        if method == "session/update":
            payload = params.get("update") if isinstance(params.get("update"), dict) else params
            kind = str(
                payload.get("sessionUpdate")
                or payload.get("type")
                or params.get("type")
                or ""
            )
        else:
            payload = params
            kind = method

        if kind in {"agent_message_chunk", "stream_delta"}:
            await self._emit_event("stream_delta", {"text": _extract_text(payload)})
        elif kind in {"agent_thought_chunk", "thought"}:
            await self._emit_event("thought", {"text": _extract_text(payload)})
        elif kind in {"tool_call", "tool_call_update"}:
            await self._emit_event("tool_call", _extract_tool_call(payload))
        elif kind == "session_state" and "state" in payload:
            state = payload["state"]
            if self._session_id is not None:
                with contextlib.suppress(SessionNotFoundError):
                    self._registry.update_state(self._session_id, state)
            await self._emit_event("session_state", {"state": state})

    async def _handle_server_request(
        self,
        rpc_id: int | str,
        method: str,
        params: dict[str, Any],
    ) -> None:
        if method not in {"session/request_permission", "permission/request"}:
            await self._send_json(
                {
                    "jsonrpc": "2.0",
                    "id": rpc_id,
                    "error": {"code": -32601, "message": f"Unsupported method: {method}"},
                }
            )
            return

        if self._session_id is None:
            await self._send_json(
                {
                    "jsonrpc": "2.0",
                    "id": rpc_id,
                    "error": {"code": -32002, "message": "Session not initialized"},
                }
            )
            return

        request_id = str(params.get("requestId") or params.get("request_id") or rpc_id)
        tool_call = params.get("toolCall") if isinstance(params.get("toolCall"), dict) else {}
        call_id = str(
            params.get("callId")
            or params.get("call_id")
            or tool_call.get("toolCallId")
            or tool_call.get("id")
            or request_id
        )
        tool_name = str(
            params.get("toolName")
            or params.get("tool_name")
            or tool_call.get("name")
            or tool_call.get("kind")
            or tool_call.get("title")
            or "tool"
        )
        description = str(params.get("description") or tool_call.get("title") or tool_name)
        raw_args = params.get("args") or tool_call.get("rawInput") or tool_call.get("args") or {}
        args = raw_args if isinstance(raw_args, dict) else {"value": raw_args}
        options = [opt for opt in (params.get("options") or []) if isinstance(opt, dict)]
        expires_at = datetime.now(UTC) + timedelta(seconds=self._permission_timeout_s)

        perm = PendingPermission(
            request_id=request_id,
            call_id=call_id,
            tool_name=tool_name,
            description=description,
            args=args,
            expires_at=expires_at,
        )
        self._registry.register_permission(self._session_id, perm)

        watchdog_task = asyncio.create_task(self._permission_watchdog(request_id))
        self._pending_permissions[request_id] = _PendingRpcPermission(
            request_id=request_id,
            rpc_id=rpc_id,
            options=options,
            watchdog_task=watchdog_task,
        )

        await self._emit_event(
            "permission_request",
            perm.model_dump(mode="json", exclude={"decision", "status"}),
        )

    async def _permission_watchdog(self, request_id: str) -> None:
        try:
            await asyncio.sleep(self._permission_timeout_s)
        except asyncio.CancelledError:
            return

        pending = self._pending_permissions.pop(request_id, None)
        if pending is None or self._closed or self._session_id is None:
            return

        expired = self._registry.expire_permission(self._session_id, request_id)
        if expired is None:
            return

        # Unblock ACP subprocess without ever auto-approving.
        cancel_result: dict[str, Any] = (
            {"outcome": {"outcome": "cancelled"}}
            if pending.options
            else {"approved": False, "decision": "deny", "timed_out": True}
        )
        with contextlib.suppress(Exception):
            await self._send_json(
                {
                    "jsonrpc": "2.0",
                    "id": pending.rpc_id,
                    "result": cancel_result,
                }
            )

        await self._emit_event(
            "permission_response",
            {
                "request_id": request_id,
                "decision": "deny",
                "status": "expired",
            },
        )
        await self._emit_event(
            "error",
            {
                "code": "permission_prompt_timeout",
                "message": (
                    f"Permission request {request_id!r} expired after "
                    f"{self._permission_timeout_s}s without a decision."
                ),
                "retryable": False,
            },
        )


class AcpSupervisor:
    """Manages active `AcpWorker` instances and idempotent session creation."""

    def __init__(
        self,
        *,
        config: BridgeConfig,
        registry: SessionRegistry,
        ring_buffer: EventRingBuffer,
        on_event: Callable[[WsEnvelope], Any] | None = None,
        worker_factory: Callable[..., AcpWorker] | None = None,
    ) -> None:
        self._config = config
        self._registry = registry
        self._ring_buffer = ring_buffer
        self._on_event = on_event
        self._worker_factory = worker_factory
        self._workers: dict[str, AcpWorker] = {}
        self._in_flight_creates: dict[str, asyncio.Future[SessionView]] = {}
        self._background_tasks: set[asyncio.Task[None]] = set()

    async def create_session(
        self,
        cwd: Path,
        initial_prompt: str | None,
        model: str | None,
        client_request_id: str,
    ) -> SessionView:
        """Idempotently spawn an ACP worker, initialize its session, and optionally prompt."""
        status, existing = self._registry.get_or_reserve_create_request(client_request_id)
        if status == "completed" and existing is not None:
            return existing

        if status == "in_flight":
            inflight = self._in_flight_creates.get(client_request_id)
            if inflight is not None:
                return await asyncio.shield(inflight)
            raise AcpProcessError(f"Create request {client_request_id!r} is already in flight.")

        loop = asyncio.get_running_loop()
        inflight_future: asyncio.Future[SessionView] = loop.create_future()
        self._in_flight_creates[client_request_id] = inflight_future

        worker: AcpWorker | None = None
        try:
            if self._worker_factory is not None:
                worker = self._worker_factory(
                    cwd=cwd,
                    model=model,
                    registry=self._registry,
                    ring_buffer=self._ring_buffer,
                    on_event=self._on_event,
                    acp_request_timeout_s=self._config.acp_request_timeout_s,
                    permission_timeout_s=self._config.permission_timeout_s,
                )
            else:
                worker = AcpWorker(
                    command=[self._config.agy_binary, "acp", "--stdio"],
                    cwd=cwd,
                    model=model,
                    registry=self._registry,
                    ring_buffer=self._ring_buffer,
                    on_event=self._on_event,
                    acp_request_timeout_s=self._config.acp_request_timeout_s,
                    permission_timeout_s=self._config.permission_timeout_s,
                )

            await worker.start()
            assert worker.session_id is not None
            self._workers[worker.session_id] = worker

            view = self._registry.get_session(worker.session_id)
            if view is None:
                raise AcpProcessError(f"Session {worker.session_id} missing from registry.")

            stored = self._registry.store_create_result(client_request_id, view)

            if initial_prompt:
                task = asyncio.create_task(self._run_initial_prompt(worker, initial_prompt))
                self._background_tasks.add(task)
                task.add_done_callback(self._background_tasks.discard)

            if not inflight_future.done():
                inflight_future.set_result(stored)
            return stored
        except BaseException as exc:
            self._registry.release_create_request(client_request_id)
            if worker is not None:
                await worker.close()
            if not inflight_future.done():
                if isinstance(exc, asyncio.CancelledError):
                    inflight_future.cancel()
                else:
                    inflight_future.set_exception(exc)
            raise
        finally:
            self._in_flight_creates.pop(client_request_id, None)

    async def _run_initial_prompt(self, worker: AcpWorker, prompt: str) -> None:
        with contextlib.suppress(Exception):
            await worker.send_prompt(prompt)

    def get_worker(self, session_id: str) -> AcpWorker | None:
        """Return the active `AcpWorker` for `session_id`, if any."""
        return self._workers.get(session_id)

    async def close_session(self, session_id: str) -> None:
        """Close and unregister the `AcpWorker` for `session_id`."""
        worker = self._workers.pop(session_id, None)
        if worker is not None:
            await worker.close()

    async def shutdown_all(self) -> None:
        """Terminate all active ACP workers and background prompt tasks."""
        for task in list(self._background_tasks):
            if not task.done():
                task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await task
        self._background_tasks.clear()

        workers = list(self._workers.values())
        self._workers.clear()
        if workers:
            await asyncio.gather(*(w.close() for w in workers), return_exceptions=True)
