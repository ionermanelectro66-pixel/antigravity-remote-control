from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Literal

from bridge.models import (
    PendingPermission,
    PermissionDecision,
    SessionSource,
    SessionState,
    SessionView,
)


class SessionNotFoundError(Exception):
    """Raised when a session_id does not exist in the registry."""


class PermissionNotFoundError(Exception):
    """Raised when a permission request_id does not exist for a session."""


class PermissionAlreadyResolvedError(Exception):
    """Raised when resolving an already resolved or expired permission incompatibly."""


@dataclass(slots=True)
class _ResolvedPermissionRecord:
    permission: PendingPermission
    client_request_id: str | None


class SessionRegistry:
    """Authoritative in-memory registry of ACP and Desktop sessions and permission gates."""

    def __init__(self) -> None:
        self._sessions: dict[tuple[SessionSource, str], SessionView] = {}
        self._id_index: dict[str, tuple[SessionSource, str]] = {}
        self._pending_permissions: dict[str, dict[str, PendingPermission]] = {}
        self._resolved_permissions: dict[tuple[str, str], _ResolvedPermissionRecord] = {}
        self._create_requests: dict[str, SessionView | None] = {}
        self._revision: int = 0

    @property
    def revision(self) -> int:
        """Monotonic snapshot revision incremented on registry mutations."""
        return self._revision

    @staticmethod
    def make_session_id(source: SessionSource, native_id: str) -> str:
        """Build the deterministic unified session ID for `(source, native_id)`."""
        return f"{source}:{native_id}"

    def _build_view(self, session_id: str, base: SessionView) -> SessionView:
        active = [
            perm.model_copy(deep=True)
            for perm in self._pending_permissions.get(session_id, {}).values()
        ]
        return base.model_copy(update={"pending_permissions": active}, deep=True)

    def _require_session(self, session_id: str) -> SessionView:
        key = self._id_index.get(session_id)
        if key is None or key not in self._sessions:
            raise SessionNotFoundError(f"Unknown session: {session_id}")
        return self._sessions[key]

    def upsert_session(
        self,
        source: SessionSource,
        native_id: str,
        state: SessionState,
        title: str | None = None,
        cwd: str | None = None,
        updated_at: datetime | None = None,
    ) -> SessionView:
        """Insert or update a session keyed by `(source, native_id)`."""
        key = (source, native_id)
        session_id = self.make_session_id(source, native_id)
        now = updated_at or datetime.now(UTC)

        existing = self._sessions.get(key)
        if existing is None:
            record = SessionView(
                session_id=session_id,
                source=source,
                native_id=native_id,
                state=state,
                title=title if title is not None else "",
                cwd=cwd,
                updated_at=now,
                pending_permissions=[],
            )
            self._sessions[key] = record
            self._id_index[session_id] = key
            self._pending_permissions.setdefault(session_id, {})
        else:
            existing.state = state
            if title is not None:
                existing.title = title
            if cwd is not None:
                existing.cwd = cwd
            existing.updated_at = now
            record = existing

        self._revision += 1
        return self._build_view(session_id, record)

    def update_state(
        self,
        session_id: str,
        state: SessionState,
        title: str | None = None,
        cwd: str | None = None,
    ) -> SessionView:
        """Update the state (and optionally title/cwd) of an existing session."""
        record = self._require_session(session_id)
        record.state = state
        if title is not None:
            record.title = title
        if cwd is not None:
            record.cwd = cwd
        record.updated_at = datetime.now(UTC)
        self._revision += 1
        return self._build_view(session_id, record)

    def list_sessions(self) -> list[SessionView]:
        """Return snapshots of all registered sessions."""
        return [
            self._build_view(record.session_id, record)
            for record in self._sessions.values()
        ]

    def get_session(self, session_id: str) -> SessionView | None:
        """Return a snapshot for `session_id`, or `None` if absent."""
        key = self._id_index.get(session_id)
        if key is None:
            return None
        record = self._sessions.get(key)
        if record is None:
            return None
        return self._build_view(session_id, record)

    def register_permission(self, session_id: str, perm: PendingPermission) -> None:
        """Register an active permission gate for `session_id`."""
        record = self._require_session(session_id)
        pending = perm.model_copy(
            update={"decision": None, "status": "pending"},
            deep=True,
        )
        self._pending_permissions.setdefault(session_id, {})[pending.request_id] = pending
        record.state = "awaiting_permission"
        record.updated_at = datetime.now(UTC)
        self._revision += 1

    def resolve_permission(
        self,
        session_id: str,
        request_id: str,
        decision: PermissionDecision,
        client_request_id: str,
    ) -> tuple[bool, PendingPermission]:
        """Atomically resolve a pending permission with `client_request_id` idempotency."""
        record = self._require_session(session_id)
        active_map = self._pending_permissions.setdefault(session_id, {})
        active = active_map.get(request_id)

        if active is not None:
            del active_map[request_id]
            active.decision = decision
            active.status = "resolved"
            self._resolved_permissions[(session_id, request_id)] = _ResolvedPermissionRecord(
                permission=active.model_copy(deep=True),
                client_request_id=client_request_id,
            )
            if not active_map and record.state == "awaiting_permission":
                record.state = "running"
            record.updated_at = datetime.now(UTC)
            self._revision += 1
            return (True, active.model_copy(deep=True))

        resolved = self._resolved_permissions.get((session_id, request_id))
        if resolved is None:
            raise PermissionNotFoundError(
                f"Unknown permission {request_id!r} for session {session_id!r}"
            )

        if resolved.permission.status == "expired":
            raise PermissionAlreadyResolvedError(
                f"Permission {request_id!r} for session {session_id!r} already expired."
            )

        if (
            resolved.client_request_id == client_request_id
            and resolved.permission.decision == decision
        ):
            return (False, resolved.permission.model_copy(deep=True))

        raise PermissionAlreadyResolvedError(
            f"Permission {request_id!r} for session {session_id!r} was already resolved."
        )

    def expire_permission(self, session_id: str, request_id: str) -> PendingPermission | None:
        """Expire an active permission gate without approving it.

        Returns the expired `PendingPermission`, or `None` if it was already
        resolved/expired. Raises `SessionNotFoundError` or `PermissionNotFoundError`
        for unknown IDs.
        """
        record = self._require_session(session_id)
        active_map = self._pending_permissions.setdefault(session_id, {})
        active = active_map.get(request_id)

        if active is not None:
            del active_map[request_id]
            active.decision = None
            active.status = "expired"
            self._resolved_permissions[(session_id, request_id)] = _ResolvedPermissionRecord(
                permission=active.model_copy(deep=True),
                client_request_id=None,
            )
            if not active_map and record.state == "awaiting_permission":
                record.state = "running"
            record.updated_at = datetime.now(UTC)
            self._revision += 1
            return active.model_copy(deep=True)

        if (session_id, request_id) in self._resolved_permissions:
            return None

        raise PermissionNotFoundError(
            f"Unknown permission {request_id!r} for session {session_id!r}"
        )

    def get_or_reserve_create_request(
        self, client_request_id: str
    ) -> tuple[Literal["reserved", "in_flight", "completed"], SessionView | None]:
        """Reserve or fetch an idempotent `POST /v1/sessions/acp` request record."""
        if client_request_id not in self._create_requests:
            self._create_requests[client_request_id] = None
            return ("reserved", None)

        cached = self._create_requests[client_request_id]
        if cached is None:
            return ("in_flight", None)
        return ("completed", cached.model_copy(deep=True))

    def store_create_result(self, client_request_id: str, session: SessionView) -> SessionView:
        """Record the completed `SessionView` for an idempotent create request."""
        stored = session.model_copy(deep=True)
        self._create_requests[client_request_id] = stored
        return stored.model_copy(deep=True)

    def release_create_request(self, client_request_id: str) -> None:
        """Release an in-flight create reservation after a failed session start."""
        if (
            client_request_id in self._create_requests
            and self._create_requests[client_request_id] is None
        ):
            del self._create_requests[client_request_id]
