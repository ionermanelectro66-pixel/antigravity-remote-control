from datetime import UTC, datetime
from typing import Any, Literal

from pydantic import BaseModel, Field

SessionSource = Literal["acp", "desktop"]
SessionState = Literal[
    "connecting",
    "ready",
    "running",
    "awaiting_permission",
    "idle",
    "error",
    "closed",
]
PermissionDecision = Literal["approve", "deny"]
PermissionStatus = Literal["pending", "resolved", "expired"]


class PendingPermission(BaseModel):
    """Represents an interactive tool-execution permission gate for a session."""

    request_id: str
    call_id: str
    tool_name: str
    description: str
    args: dict[str, Any] = Field(default_factory=dict)
    expires_at: datetime | None = None
    decision: PermissionDecision | None = None
    status: PermissionStatus = "pending"


class SessionView(BaseModel):
    """Unified snapshot of an ACP or Antigravity Desktop session."""

    session_id: str
    source: SessionSource
    native_id: str
    state: SessionState
    title: str = ""
    cwd: str | None = None
    updated_at: datetime = Field(default_factory=lambda: datetime.now(UTC))
    pending_permissions: list[PendingPermission] = Field(default_factory=list)


class WsEnvelope(BaseModel):
    """Server-to-client WebSocket event envelope (protocol v1)."""

    v: int = 1
    seq: int
    session_id: str | None = None
    source: SessionSource | None = None
    type: str
    data: dict[str, Any] = Field(default_factory=dict)


class CreateAcpSessionRequest(BaseModel):
    """Request body for POST /v1/sessions/acp."""

    client_request_id: str = Field(min_length=1)
    cwd: str = Field(min_length=1)
    prompt: str | None = None
    model: str | None = None


class CreateAcpSessionResponse(BaseModel):
    """Response body for POST /v1/sessions/acp."""

    session: SessionView


class PromptRequest(BaseModel):
    """Request body for POST /v1/sessions/{session_id}/prompt."""

    client_msg_id: str = Field(min_length=1)
    text: str = Field(min_length=1)


class PromptResponse(BaseModel):
    """Response body for POST /v1/sessions/{session_id}/prompt."""

    accepted: bool = True


class PermissionDecisionRequest(BaseModel):
    """Request body for POST /v1/sessions/{session_id}/permissions/{request_id}."""

    decision: PermissionDecision
    client_request_id: str = Field(min_length=1)


class PermissionDecisionResponse(BaseModel):
    """Response body for POST /v1/sessions/{session_id}/permissions/{request_id}."""

    request_id: str
    status: Literal["resolved"] = "resolved"
    decision: PermissionDecision


class SessionsSyncResponse(BaseModel):
    """Response body for GET /v1/sessions."""

    items: list[SessionView]
    revision: int


class DesktopSyncResponse(BaseModel):
    """Response body for POST /v1/sessions/desktop/sync."""

    revision: int
    synced: int


class WorkspacesResponse(BaseModel):
    """Response body for GET /v1/workspaces."""

    roots: list[str]


class HealthResponse(BaseModel):
    """Response body for GET /health."""

    status: Literal["ok"] = "ok"
    version: str = "2.0.0"
    epoch: str = ""
    uptime_s: float = 0.0
    acp_available: bool
    desktop_hub_available: bool


class PairExchangeRequest(BaseModel):
    """Request body for POST /v1/pair."""

    code: str
    device_name: str = "Unnamed Device"
    platform: str = "unknown"


class PairExchangeResponse(BaseModel):
    """Response body for POST /v1/pair."""

    device_id: str
    token: str
    expires_at: datetime | None = None
    scopes: list[str] = Field(default_factory=lambda: ["read", "exec", "approve"])


class DeviceRecordView(BaseModel):
    """Public metadata view of a paired client device (excludes token hashes)."""

    device_id: str
    device_name: str
    platform: str
    created_at: datetime
    revoked: bool = False
    revoked_at: datetime | None = None


class DevicesListResponse(BaseModel):
    """Response body for GET /v1/devices."""

    devices: list[DeviceRecordView]


class DeviceRevokeResponse(BaseModel):
    """Response body for POST /v1/devices/{device_id}/revoke."""

    device_id: str
    revoked: bool


class WsAuthMessage(BaseModel):
    """Client first-frame WebSocket authentication message."""

    v: int = 1
    type: Literal["auth"] = "auth"
    token: str


class WsAuthOkMessage(BaseModel):
    """Server WebSocket authentication acknowledgement."""

    v: int = 1
    type: Literal["auth_ok"] = "auth_ok"
    epoch: str = ""
    device_id: str | None = None


class WsSubscribeMessage(BaseModel):
    """Client WebSocket session subscription request."""

    v: int = 1
    type: Literal["subscribe"] = "subscribe"
    session_id: str | None = None
    last_seq: int = 0


class WsReplayResetMessage(BaseModel):
    """Server notification that requested last_seq was evicted from the ring buffer."""

    v: int = 1
    type: Literal["replay_reset"] = "replay_reset"
    session_id: str
    oldest_seq: int
    pending_permissions: list[PendingPermission] = Field(default_factory=list)


class WsReplayCompleteMessage(BaseModel):
    """Server marker sent after replaying buffered session events."""

    v: int = 1
    type: Literal["replay_complete"] = "replay_complete"
    session_id: str
    pending_permissions: list[PendingPermission] = Field(default_factory=list)


class WsClientCommand(BaseModel):
    """Client-to-server interactive command over WebSocket."""

    v: int = 1
    type: Literal["input", "permission_response", "cancel"]
    client_msg_id: str = Field(min_length=1)
    session_id: str = Field(min_length=1)
    data: dict[str, Any] = Field(default_factory=dict)
