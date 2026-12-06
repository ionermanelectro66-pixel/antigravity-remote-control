from __future__ import annotations

import asyncio
import contextlib
import json
import shutil
import time
import uuid
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response, WebSocket, status
from pydantic import ValidationError
from starlette.websockets import WebSocketDisconnect

from bridge.acp_worker import AcpError, AcpSupervisor
from bridge.auth import (
    DeviceTokenStore,
    PairingCodeStore,
    SlidingWindowRateLimiter,
    WorkspaceForbiddenError,
    append_audit_event,
    load_or_create_token,
    validate_workspace_path,
    verify_token,
)
from bridge.config import BridgeConfig
from bridge.desktop_hub import DesktopHubClient, DesktopHubUnavailableError
from bridge.models import (
    CreateAcpSessionRequest,
    CreateAcpSessionResponse,
    DesktopSyncResponse,
    DeviceRecordView,
    DeviceRevokeResponse,
    DevicesListResponse,
    HealthResponse,
    PairExchangeRequest,
    PairExchangeResponse,
    PermissionDecisionRequest,
    PermissionDecisionResponse,
    PromptRequest,
    PromptResponse,
    SessionsSyncResponse,
    SessionState,
    SessionView,
    WorkspacesResponse,
    WsAuthMessage,
    WsAuthOkMessage,
    WsClientCommand,
    WsEnvelope,
    WsSubscribeMessage,
)
from bridge.registry import (
    PermissionAlreadyResolvedError,
    PermissionNotFoundError,
    SessionNotFoundError,
    SessionRegistry,
)
from bridge.ring_buffer import EventRingBuffer
from bridge.ws_hub import WsHub


def _map_desktop_state(raw_state: Any) -> SessionState:
    if raw_state is None:
        return "idle"
    value = str(raw_state).strip().lower()
    if value.startswith("run_state_"):
        value = value[len("run_state_") :]
    if value in {"running", "active", "in_progress", "streaming"}:
        return "running"
    if value in {"ready"}:
        return "ready"
    if value in {"awaiting_permission", "waiting_for_user", "waiting"}:
        return "awaiting_permission"
    if value in {"error", "failed"}:
        return "error"
    if value in {"closed", "archived"}:
        return "closed"
    return "idle"


def _parse_optional_timestamp(raw: Any) -> datetime | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    normalized = raw.strip()
    if normalized.endswith("Z"):
        normalized = f"{normalized[:-1]}+00:00"
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError:
        return None
    return parsed if parsed.tzinfo is not None else parsed.replace(tzinfo=UTC)


async def _sync_desktop_conversations(
    desktop_hub: DesktopHubClient | Any,
    registry: SessionRegistry,
) -> tuple[int, bool]:
    conversations = await desktop_hub.list_conversations()
    changed = False
    synced = 0

    for conv in conversations:
        if not isinstance(conv, dict):
            continue
        native_id = str(conv.get("conversationId") or conv.get("id") or "")
        if not native_id:
            continue

        synced += 1
        annotations = conv.get("annotations") if isinstance(conv.get("annotations"), dict) else {}
        state_obj = conv.get("state") if isinstance(conv.get("state"), dict) else {}
        metadata_obj = conv.get("metadata") if isinstance(conv.get("metadata"), dict) else {}

        raw_title = (
            conv.get("title")
            or annotations.get("title")
            or state_obj.get("summary")
            or conv.get("summary")
            or native_id
        )
        title = " ".join(str(raw_title).split())[:120] or native_id

        raw_cwd = (
            conv.get("cwd")
            or conv.get("workspacePath")
            or conv.get("projectPath")
            or metadata_obj.get("workspacePath")
        )
        cwd = str(raw_cwd) if isinstance(raw_cwd, str) and raw_cwd else None

        raw_run_state = (
            conv.get("status")
            or state_obj.get("runState")
            or (conv.get("state") if not isinstance(conv.get("state"), dict) else None)
        )
        state = _map_desktop_state(raw_run_state)
        updated_at = _parse_optional_timestamp(
            state_obj.get("updateTime") or metadata_obj.get("createTime")
        )

        session_id = registry.make_session_id("desktop", native_id)
        existing = registry.get_session(session_id)
        if existing is None or (existing.state, existing.title, existing.cwd) != (
            state,
            title,
            cwd,
        ):
            registry.upsert_session(
                source="desktop",
                native_id=native_id,
                state=state,
                title=title,
                cwd=cwd,
                updated_at=updated_at,
            )
            changed = True

    return synced, changed


async def _run_acp_prompt_background(worker: Any, text: str) -> None:
    with contextlib.suppress(Exception):
        await worker.send_prompt(text)


async def _resolve_permission_action(
    *,
    session_id: str,
    request_id: str,
    decision: Any,
    client_request_id: str,
    registry: SessionRegistry,
    ring_buffer: EventRingBuffer,
    supervisor: AcpSupervisor | Any,
    ws_hub: WsHub,
    audit_file: Path | None = None,
    device_id: str = "master",
) -> None:
    session = registry.get_session(session_id)
    if session is None:
        raise SessionNotFoundError(f"Unknown session: {session_id}")

    pending_perm = next(
        (perm for perm in session.pending_permissions if perm.request_id == request_id),
        None,
    )

    resolved_tool_name: str | None = None
    worker = supervisor.get_worker(session_id)
    if worker is not None:
        await worker.respond_permission(
            request_id,
            decision,
            client_request_id=client_request_id,
        )
        if pending_perm is not None:
            resolved_tool_name = pending_perm.tool_name
    else:
        changed, resolved_perm = registry.resolve_permission(
            session_id,
            request_id,
            decision,
            client_request_id,
        )
        if changed:
            resolved_tool_name = resolved_perm.tool_name
            updated_session = registry.get_session(session_id)
            source = updated_session.source if updated_session is not None else "acp"
            env = ring_buffer.append(
                session_id,
                source,
                "permission_response",
                {
                    "request_id": request_id,
                    "decision": decision,
                    "status": "resolved",
                },
            )
            await ws_hub.broadcast_session_event(env)

    if resolved_tool_name is not None and audit_file is not None:
        append_audit_event(
            audit_file,
            {
                "event": "permission_decision",
                "device_id": device_id,
                "session_id": session_id,
                "request_id": request_id,
                "tool_name": resolved_tool_name,
                "decision": decision,
            },
        )


def _client_ip_from_connection(conn: Request | WebSocket) -> str:
    if conn.client and conn.client.host:
        return conn.client.host
    return "unknown"


def create_app(
    config: BridgeConfig | None = None,
    *,
    token: str | None = None,
    registry: SessionRegistry | None = None,
    ring_buffer: EventRingBuffer | None = None,
    supervisor: AcpSupervisor | Any | None = None,
    desktop_hub: DesktopHubClient | Any | None = None,
    ws_hub: WsHub | None = None,
    pairing_codes: PairingCodeStore | None = None,
    device_store: DeviceTokenStore | None = None,
    rate_limiter: SlidingWindowRateLimiter | None = None,
    auth_timeout_s: float = 5.0,
    desktop_sync_interval_s: float = 3.0,
) -> FastAPI:
    """Build and configure the Antigravity Remote Control FastAPI gateway."""
    cfg = config if config is not None else BridgeConfig()
    expected_token = token if token is not None else load_or_create_token(cfg.token_file)
    reg = registry if registry is not None else SessionRegistry()
    buf = (
        ring_buffer
        if ring_buffer is not None
        else EventRingBuffer(max_events=cfg.ring_buffer_size)
    )
    hub = ws_hub if ws_hub is not None else WsHub()
    d_hub = desktop_hub if desktop_hub is not None else DesktopHubClient()
    codes = pairing_codes if pairing_codes is not None else PairingCodeStore()
    devices = device_store if device_store is not None else DeviceTokenStore(cfg.devices_file)
    limiter = (
        rate_limiter
        if rate_limiter is not None
        else SlidingWindowRateLimiter(max_failures=10, window_s=60.0)
    )
    sup = (
        supervisor
        if supervisor is not None
        else AcpSupervisor(
            config=cfg,
            registry=reg,
            ring_buffer=buf,
            on_event=hub.broadcast_session_event,
        )
    )
    epoch = uuid.uuid4().hex[:12]
    started_at = time.monotonic()
    background_tasks: set[asyncio.Task[None]] = set()
    active_device_sockets: dict[str, set[WebSocket]] = {}

    def _spawn_background(coro: Any) -> None:
        task = asyncio.create_task(coro)
        background_tasks.add(task)
        task.add_done_callback(background_tasks.discard)

    async def _desktop_sync_loop() -> None:
        while True:
            await asyncio.sleep(desktop_sync_interval_s)
            if hub.client_count == 0:
                continue
            with contextlib.suppress(Exception):
                _, changed = await _sync_desktop_conversations(d_hub, reg)
                if changed:
                    await hub.broadcast_sessions_sync(reg.revision, reg.list_sessions())

    @asynccontextmanager
    async def lifespan(_app: FastAPI) -> AsyncIterator[None]:
        sync_task = asyncio.create_task(_desktop_sync_loop())
        try:
            yield
        finally:
            sync_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await sync_task
            for task in list(background_tasks):
                if not task.done():
                    task.cancel()
                    with contextlib.suppress(asyncio.CancelledError):
                        await task
            background_tasks.clear()
            await sup.shutdown_all()

    app = FastAPI(title="Antigravity Remote Control Bridge", version="2.0.0", lifespan=lifespan)
    app.state.config = cfg
    app.state.registry = reg
    app.state.ring_buffer = buf
    app.state.ws_hub = hub
    app.state.desktop_hub = d_hub
    app.state.supervisor = sup
    app.state.pairing_codes = codes
    app.state.device_store = devices
    app.state.rate_limiter = limiter
    app.state.epoch = epoch
    app.state.started_at = started_at

    def verify_request_token(provided: str) -> str | None:
        candidate = provided.strip()
        if not candidate:
            return None
        if verify_token(candidate, expected_token):
            return "master"
        return devices.verify_device_token(candidate)

    def require_bearer_auth(
        request: Request,
        authorization: str | None = Header(default=None, alias="Authorization"),
    ) -> str:
        client_ip = _client_ip_from_connection(request)
        if not limiter.allow(client_ip):
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail="Too many failed authentication attempts. Try again later.",
            )
        if not authorization:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Missing Bearer token.",
                headers={"WWW-Authenticate": "Bearer"},
            )
        scheme, _, provided = authorization.partition(" ")
        subject = verify_request_token(provided) if scheme.lower() == "bearer" else None
        if subject is None:
            limiter.record_failure(client_ip)
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid Bearer token.",
                headers={"WWW-Authenticate": "Bearer"},
            )
        return subject

    @app.get("/health", response_model=HealthResponse)
    async def health() -> HealthResponse:
        return HealthResponse(
            status="ok",
            version="2.0.0",
            epoch=epoch,
            uptime_s=round(max(0.0, time.monotonic() - started_at), 3),
            acp_available=shutil.which(cfg.agy_binary) is not None,
            desktop_hub_available=bool(d_hub.is_available()),
        )

    @app.post("/v1/pair", response_model=PairExchangeResponse)
    async def pair_device(request: Request, body: PairExchangeRequest) -> PairExchangeResponse:
        client_ip = _client_ip_from_connection(request)
        if not limiter.allow(client_ip):
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail="Too many failed pairing attempts. Try again later.",
            )
        if not codes.consume(body.code):
            limiter.record_failure(client_ip)
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid or expired pairing code.",
            )
        device_id, device_token = devices.issue_device(body.device_name, body.platform)
        append_audit_event(
            cfg.audit_log_file,
            {
                "event": "pairing_exchange",
                "device_id": device_id,
                "device_name": body.device_name.strip() or "Unnamed Device",
                "platform": body.platform.strip() or "unknown",
                "client_ip": client_ip,
            },
        )
        return PairExchangeResponse(device_id=device_id, token=device_token)

    @app.get(
        "/v1/devices",
        response_model=DevicesListResponse,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def list_devices() -> DevicesListResponse:
        return DevicesListResponse(
            devices=[DeviceRecordView(**item) for item in devices.list_devices()]
        )

    @app.post("/v1/devices/{device_id}/revoke", response_model=DeviceRevokeResponse)
    async def revoke_device(
        device_id: str,
        request: Request,
        actor_id: str = Depends(require_bearer_auth),
    ) -> DeviceRevokeResponse:
        known = any(item["device_id"] == device_id for item in devices.list_devices())
        if not known:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Device not found: {device_id}",
            )
        revoked = devices.revoke_device(device_id)
        if revoked:
            append_audit_event(
                cfg.audit_log_file,
                {
                    "event": "device_revoked",
                    "device_id": device_id,
                    "revoked_by": actor_id,
                    "client_ip": _client_ip_from_connection(request),
                },
            )
        for ws in active_device_sockets.pop(device_id, set()):
            hub.unregister(ws)
            with contextlib.suppress(Exception):
                await ws.close(code=status.WS_1008_POLICY_VIOLATION)
        return DeviceRevokeResponse(device_id=device_id, revoked=True)

    @app.get(
        "/v1/workspaces",
        response_model=WorkspacesResponse,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def list_workspaces() -> WorkspacesResponse:
        return WorkspacesResponse(roots=[str(path) for path in cfg.allowed_workspaces])

    @app.get(
        "/v1/sessions",
        response_model=SessionsSyncResponse,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def list_sessions() -> SessionsSyncResponse:
        return SessionsSyncResponse(items=reg.list_sessions(), revision=reg.revision)

    @app.get(
        "/v1/sessions/{session_id}",
        response_model=SessionView,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def get_session(session_id: str) -> SessionView:
        session = reg.get_session(session_id)
        if session is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Session not found: {session_id}",
            )
        return session

    @app.post(
        "/v1/sessions/acp",
        response_model=CreateAcpSessionResponse,
        status_code=status.HTTP_201_CREATED,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def create_acp_session(body: CreateAcpSessionRequest) -> CreateAcpSessionResponse:
        try:
            resolved_cwd = validate_workspace_path(body.cwd, cfg.allowed_workspaces)
        except WorkspaceForbiddenError as exc:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail=str(exc),
            ) from exc

        try:
            session = await sup.create_session(
                cwd=resolved_cwd,
                initial_prompt=body.prompt,
                model=body.model,
                client_request_id=body.client_request_id,
            )
        except AcpError as exc:
            raise HTTPException(
                status_code=status.HTTP_502_BAD_GATEWAY,
                detail=str(exc),
            ) from exc

        await hub.broadcast_sessions_sync(reg.revision, reg.list_sessions())
        return CreateAcpSessionResponse(session=session)

    @app.post(
        "/v1/sessions/{session_id}/prompt",
        response_model=PromptResponse,
        status_code=status.HTTP_202_ACCEPTED,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def send_prompt(session_id: str, body: PromptRequest) -> PromptResponse:
        session = reg.get_session(session_id)
        if session is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Session not found: {session_id}",
            )

        if not hub.check_and_record_msg_id(body.client_msg_id):
            return PromptResponse(accepted=True)

        if session.source == "acp":
            worker = sup.get_worker(session_id)
            if worker is None:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail=f"ACP worker is not active for session {session_id}.",
                )
            _spawn_background(_run_acp_prompt_background(worker, body.text))
            return PromptResponse(accepted=True)

        try:
            await d_hub.send_prompt(session.native_id, body.text)
        except DesktopHubUnavailableError as exc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail=str(exc),
            ) from exc
        return PromptResponse(accepted=True)

    @app.post(
        "/v1/sessions/{session_id}/permissions/{request_id}",
        response_model=PermissionDecisionResponse,
    )
    async def resolve_permission(
        session_id: str,
        request_id: str,
        body: PermissionDecisionRequest,
        actor_id: str = Depends(require_bearer_auth),
    ) -> PermissionDecisionResponse:
        try:
            await _resolve_permission_action(
                session_id=session_id,
                request_id=request_id,
                decision=body.decision,
                client_request_id=body.client_request_id,
                registry=reg,
                ring_buffer=buf,
                supervisor=sup,
                ws_hub=hub,
                audit_file=cfg.audit_log_file,
                device_id=actor_id,
            )
        except (SessionNotFoundError, PermissionNotFoundError) as exc:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=str(exc),
            ) from exc
        except PermissionAlreadyResolvedError as exc:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail=str(exc),
            ) from exc

        return PermissionDecisionResponse(
            request_id=request_id,
            status="resolved",
            decision=body.decision,
        )

    @app.post(
        "/v1/sessions/{session_id}/cancel",
        status_code=status.HTTP_204_NO_CONTENT,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def cancel_session(session_id: str) -> Response:
        session = reg.get_session(session_id)
        if session is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Session not found: {session_id}",
            )
        if session.source == "acp":
            worker = sup.get_worker(session_id)
            if worker is not None:
                await worker.cancel()
        return Response(status_code=status.HTTP_204_NO_CONTENT)

    @app.post(
        "/v1/sessions/{session_id}/close",
        status_code=status.HTTP_204_NO_CONTENT,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def close_session(session_id: str) -> Response:
        session = reg.get_session(session_id)
        if session is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail=f"Session not found: {session_id}",
            )
        if session.source == "acp":
            await sup.close_session(session_id)
            updated = reg.get_session(session_id)
            if updated is not None and updated.state != "closed":
                reg.update_state(session_id, "closed")
        else:
            reg.update_state(session_id, "closed")

        await hub.broadcast_sessions_sync(reg.revision, reg.list_sessions())
        return Response(status_code=status.HTTP_204_NO_CONTENT)

    @app.post(
        "/v1/sessions/desktop/sync",
        response_model=DesktopSyncResponse,
        dependencies=[Depends(require_bearer_auth)],
    )
    async def sync_desktop_sessions() -> DesktopSyncResponse:
        synced, _ = await _sync_desktop_conversations(d_hub, reg)
        await hub.broadcast_sessions_sync(reg.revision, reg.list_sessions())
        return DesktopSyncResponse(revision=reg.revision, synced=synced)

    @app.websocket("/v1/ws")
    async def websocket_endpoint(ws: WebSocket) -> None:
        client_ip = _client_ip_from_connection(ws)
        await ws.accept()
        if not limiter.allow(client_ip):
            with contextlib.suppress(Exception):
                await ws.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        # First-frame Bearer auth only; query params are intentionally ignored.
        try:
            raw_auth = await asyncio.wait_for(ws.receive_text(), timeout=auth_timeout_s)
            auth_payload = json.loads(raw_auth)
            auth_msg = WsAuthMessage.model_validate(auth_payload)
        except (TimeoutError, ValueError, ValidationError, WebSocketDisconnect):
            with contextlib.suppress(Exception):
                await ws.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        normalized_auth_token = auth_msg.token.strip()
        auth_subject = verify_request_token(normalized_auth_token) if auth_msg.v == 1 else None
        if auth_subject is None:
            limiter.record_failure(client_ip)
            with contextlib.suppress(Exception):
                await ws.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        def _is_ws_subject_active() -> bool:
            if auth_subject == "master":
                return True
            return devices.verify_device_token(normalized_auth_token) == auth_subject

        hub.register(ws)
        active_device_sockets.setdefault(auth_subject, set()).add(ws)
        heartbeat_task: asyncio.Task[None] | None = None
        receive_task: asyncio.Task[str] | None = None
        try:
            auth_ok = WsAuthOkMessage(
                epoch=epoch,
                device_id=None if auth_subject == "master" else auth_subject,
            )
            if not await hub.send_json(ws, auth_ok.model_dump(mode="json", exclude_none=True)):
                return
            if cfg.ws_ping_interval_s > 0 or cfg.ws_pong_timeout_s > 0:
                heartbeat_task = asyncio.create_task(
                    hub.run_heartbeat(
                        ws,
                        ping_interval_s=cfg.ws_ping_interval_s,
                        pong_timeout_s=cfg.ws_pong_timeout_s,
                    )
                )

            while True:
                if not _is_ws_subject_active():
                    with contextlib.suppress(Exception):
                        await ws.close(code=status.WS_1008_POLICY_VIOLATION)
                    break
                if heartbeat_task is None:
                    raw_msg = await ws.receive_text()
                else:
                    receive_task = asyncio.create_task(ws.receive_text())
                    done, _ = await asyncio.wait(
                        {receive_task, heartbeat_task},
                        return_when=asyncio.FIRST_COMPLETED,
                    )
                    if heartbeat_task in done:
                        break
                    raw_msg = await receive_task
                    receive_task = None
                hub.mark_seen(ws)
                if not _is_ws_subject_active():
                    with contextlib.suppress(Exception):
                        await ws.close(code=status.WS_1008_POLICY_VIOLATION)
                    break
                try:
                    payload = json.loads(raw_msg)
                    if not isinstance(payload, dict):
                        raise ValueError("WebSocket message must be a JSON object.")
                    msg_type = payload.get("type")

                    if msg_type == "pong":
                        if payload.get("v") != 1:
                            raise ValueError("Unsupported protocol version in pong frame.")
                        continue
                    if msg_type == "subscribe":
                        sub_msg = WsSubscribeMessage.model_validate(payload)
                        await hub.subscribe(ws, sub_msg.session_id, sub_msg.last_seq, buf, reg)
                    elif msg_type in {"input", "permission_response", "cancel"}:
                        cmd = WsClientCommand.model_validate(payload)
                        if not hub.check_and_record_msg_id(cmd.client_msg_id):
                            continue
                        await _handle_ws_command(cmd, ws, auth_subject=auth_subject)
                    else:
                        raise ValueError(f"Unsupported message type: {msg_type!r}")
                except (ValueError, ValidationError) as exc:
                    err_env = WsEnvelope(
                        v=1,
                        seq=0,
                        session_id=None,
                        source=None,
                        type="error",
                        data={
                            "code": "invalid_ws_frame",
                            "message": str(exc),
                            "retryable": False,
                        },
                    )
                    await hub.send_json(ws, err_env.model_dump(mode="json"))
        except WebSocketDisconnect:
            pass
        finally:
            if receive_task is not None:
                if not receive_task.done():
                    receive_task.cancel()
                with contextlib.suppress(
                    asyncio.CancelledError,
                    WebSocketDisconnect,
                    Exception,
                ):
                    await receive_task
            if heartbeat_task is not None:
                if not heartbeat_task.done():
                    heartbeat_task.cancel()
                with contextlib.suppress(asyncio.CancelledError):
                    await heartbeat_task
            sockets = active_device_sockets.get(auth_subject)
            if sockets is not None:
                sockets.discard(ws)
                if not sockets:
                    active_device_sockets.pop(auth_subject, None)
            hub.unregister(ws)

    async def _handle_ws_command(
        cmd: WsClientCommand,
        ws: WebSocket,
        *,
        auth_subject: str = "master",
    ) -> None:
        session = reg.get_session(cmd.session_id)
        if session is None:
            await _send_ws_error(
                ws,
                cmd.session_id,
                "session_not_found",
                f"Session not found: {cmd.session_id}",
            )
            return

        if cmd.type == "input":
            text = cmd.data.get("text")
            if not isinstance(text, str) or not text:
                await _send_ws_error(ws, cmd.session_id, "invalid_input", "Missing prompt text.")
                return
            if session.source == "acp":
                worker = sup.get_worker(cmd.session_id)
                if worker is None:
                    await _send_ws_error(
                        ws,
                        cmd.session_id,
                        "worker_unavailable",
                        f"ACP worker is not active for {cmd.session_id}.",
                    )
                    return
                _spawn_background(_run_acp_prompt_background(worker, text))
            else:
                try:
                    await d_hub.send_prompt(session.native_id, text)
                except DesktopHubUnavailableError as exc:
                    await _send_ws_error(
                        ws,
                        cmd.session_id,
                        "desktop_hub_unavailable",
                        str(exc),
                        retryable=True,
                    )
            return

        if cmd.type == "permission_response":
            request_id = cmd.data.get("request_id")
            decision = cmd.data.get("decision")
            if not isinstance(request_id, str) or not request_id or decision not in (
                "approve",
                "deny",
            ):
                await _send_ws_error(
                    ws,
                    cmd.session_id,
                    "invalid_permission_response",
                    "Expected request_id and decision ('approve' or 'deny').",
                )
                return
            try:
                await _resolve_permission_action(
                    session_id=cmd.session_id,
                    request_id=request_id,
                    decision=decision,
                    client_request_id=cmd.client_msg_id,
                    registry=reg,
                    ring_buffer=buf,
                    supervisor=sup,
                    ws_hub=hub,
                    audit_file=cfg.audit_log_file,
                    device_id=auth_subject,
                )
            except (
                SessionNotFoundError,
                PermissionNotFoundError,
                PermissionAlreadyResolvedError,
            ) as exc:
                await _send_ws_error(
                    ws,
                    cmd.session_id,
                    "permission_resolution_error",
                    str(exc),
                )
            return

        if cmd.type == "cancel" and session.source == "acp":
            worker = sup.get_worker(cmd.session_id)
            if worker is not None:
                await worker.cancel()

    async def _send_ws_error(
        ws: WebSocket,
        session_id: str | None,
        code: str,
        message: str,
        *,
        retryable: bool = False,
    ) -> None:
        env = WsEnvelope(
            v=1,
            seq=0,
            session_id=session_id,
            source=None,
            type="error",
            data={"code": code, "message": message, "retryable": retryable},
        )
        await hub.send_json(ws, env.model_dump(mode="json"))

    return app
