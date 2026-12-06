from __future__ import annotations

import asyncio
import contextlib
import json
import shutil
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from datetime import UTC, datetime
from typing import Any

from fastapi import Depends, FastAPI, Header, HTTPException, Response, WebSocket, status
from pydantic import ValidationError
from starlette.websockets import WebSocketDisconnect

from bridge.acp_worker import AcpError, AcpSupervisor
from bridge.auth import (
    WorkspaceForbiddenError,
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
    HealthResponse,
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
) -> None:
    if registry.get_session(session_id) is None:
        raise SessionNotFoundError(f"Unknown session: {session_id}")

    worker = supervisor.get_worker(session_id)
    if worker is not None:
        await worker.respond_permission(
            request_id,
            decision,
            client_request_id=client_request_id,
        )
        return

    changed, _ = registry.resolve_permission(
        session_id,
        request_id,
        decision,
        client_request_id,
    )
    if changed:
        session = registry.get_session(session_id)
        source = session.source if session is not None else "acp"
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


def create_app(
    config: BridgeConfig | None = None,
    *,
    token: str | None = None,
    registry: SessionRegistry | None = None,
    ring_buffer: EventRingBuffer | None = None,
    supervisor: AcpSupervisor | Any | None = None,
    desktop_hub: DesktopHubClient | Any | None = None,
    ws_hub: WsHub | None = None,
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
    background_tasks: set[asyncio.Task[None]] = set()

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

    app = FastAPI(title="Antigravity Remote Control Bridge", version="0.1.0", lifespan=lifespan)
    app.state.config = cfg
    app.state.registry = reg
    app.state.ring_buffer = buf
    app.state.ws_hub = hub
    app.state.desktop_hub = d_hub
    app.state.supervisor = sup

    def require_bearer_auth(
        authorization: str | None = Header(default=None, alias="Authorization"),
    ) -> None:
        if not authorization:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Missing Bearer token.",
                headers={"WWW-Authenticate": "Bearer"},
            )
        scheme, _, provided = authorization.partition(" ")
        if scheme.lower() != "bearer" or not verify_token(provided.strip(), expected_token):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid Bearer token.",
                headers={"WWW-Authenticate": "Bearer"},
            )

    @app.get("/health", response_model=HealthResponse)
    async def health() -> HealthResponse:
        return HealthResponse(
            status="ok",
            acp_available=shutil.which(cfg.agy_binary) is not None,
            desktop_hub_available=bool(d_hub.is_available()),
        )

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
        dependencies=[Depends(require_bearer_auth)],
    )
    async def resolve_permission(
        session_id: str,
        request_id: str,
        body: PermissionDecisionRequest,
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
        await ws.accept()

        # First-frame Bearer auth only; query params are intentionally ignored.
        try:
            raw_auth = await asyncio.wait_for(ws.receive_text(), timeout=auth_timeout_s)
            auth_payload = json.loads(raw_auth)
            auth_msg = WsAuthMessage.model_validate(auth_payload)
        except (TimeoutError, ValueError, ValidationError, WebSocketDisconnect):
            with contextlib.suppress(Exception):
                await ws.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        if auth_msg.v != 1 or not verify_token(auth_msg.token, expected_token):
            with contextlib.suppress(Exception):
                await ws.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        hub.register(ws)
        try:
            await ws.send_json(WsAuthOkMessage().model_dump(mode="json"))

            while True:
                raw_msg = await ws.receive_text()
                try:
                    payload = json.loads(raw_msg)
                    if not isinstance(payload, dict):
                        raise ValueError("WebSocket message must be a JSON object.")
                    msg_type = payload.get("type")

                    if msg_type == "subscribe":
                        sub_msg = WsSubscribeMessage.model_validate(payload)
                        await hub.subscribe(ws, sub_msg.session_id, sub_msg.last_seq, buf, reg)
                    elif msg_type in {"input", "permission_response", "cancel"}:
                        cmd = WsClientCommand.model_validate(payload)
                        if not hub.check_and_record_msg_id(cmd.client_msg_id):
                            continue
                        await _handle_ws_command(cmd, ws)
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
                    await ws.send_json(err_env.model_dump(mode="json"))
        except WebSocketDisconnect:
            pass
        finally:
            hub.unregister(ws)

    async def _handle_ws_command(cmd: WsClientCommand, ws: WebSocket) -> None:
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
        await ws.send_json(env.model_dump(mode="json"))

    return app
