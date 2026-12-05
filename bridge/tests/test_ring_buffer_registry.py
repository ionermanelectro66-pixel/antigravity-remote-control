import pytest

from bridge.models import (
    CreateAcpSessionRequest,
    HealthResponse,
    PendingPermission,
    PermissionDecisionRequest,
    PromptRequest,
    SessionsSyncResponse,
    SessionView,
    WorkspacesResponse,
    WsEnvelope,
)
from bridge.registry import (
    PermissionAlreadyResolvedError,
    PermissionNotFoundError,
    SessionNotFoundError,
    SessionRegistry,
)
from bridge.ring_buffer import EventRingBuffer


def test_ring_buffer_replay_and_eviction() -> None:
    buf = EventRingBuffer(max_events=3)
    e1 = buf.append("acp:1", "acp", "stream_delta", {"text": "a"})
    e2 = buf.append("acp:1", "acp", "stream_delta", {"text": "b"})
    e3 = buf.append("acp:1", "acp", "stream_delta", {"text": "c"})
    e4 = buf.append("acp:1", "acp", "stream_delta", {"text": "d"})

    assert [e.seq for e in (e1, e2, e3, e4)] == [1, 2, 3, 4]
    evicted, oldest, items = buf.replay_since("acp:1", last_seq=2)
    assert evicted is False
    assert oldest == 2
    assert [i.seq for i in items] == [3, 4]

    evicted, oldest, items = buf.replay_since("acp:1", last_seq=0)
    assert evicted is True
    assert oldest == 2
    assert items == []


def test_ring_buffer_boundary_and_unknown_session() -> None:
    with pytest.raises(ValueError):
        EventRingBuffer(max_events=0)

    buf = EventRingBuffer(max_events=3)

    # Unknown session
    evicted, oldest, items = buf.replay_since("acp:unknown", last_seq=0)
    assert (evicted, oldest, items) == (False, 0, [])
    evicted, oldest, items = buf.replay_since("acp:unknown", last_seq=5)
    assert (evicted, oldest, items) == (False, 0, [])

    # Non-evicted buffer with last_seq=0 replays from seq 1
    buf.append("acp:1", "acp", "stream_delta", {"text": "a"})
    buf.append("acp:1", "acp", "stream_delta", {"text": "b"})
    evicted, oldest, items = buf.replay_since("acp:1", last_seq=0)
    assert evicted is False
    assert oldest == 1
    assert [i.seq for i in items] == [1, 2]

    # Evict seq 1 -> oldest_retained == 2
    buf.append("acp:1", "acp", "stream_delta", {"text": "c"})
    buf.append("acp:1", "acp", "stream_delta", {"text": "d"})

    # last_seq=1 when oldest=2 is NOT evicted (client already saw seq 1)
    evicted, oldest, items = buf.replay_since("acp:1", last_seq=1)
    assert evicted is False
    assert oldest == 2
    assert [i.seq for i in items] == [2, 3, 4]

    # Caught-up cursor
    evicted, oldest, items = buf.replay_since("acp:1", last_seq=4)
    assert evicted is False
    assert oldest == 2
    assert items == []


def test_registry_upsert_and_atomic_permission() -> None:
    reg = SessionRegistry()
    s1 = reg.upsert_session(source="desktop", native_id="conv-1", state="idle", title="One")
    s2 = reg.upsert_session(
        source="desktop", native_id="conv-1", state="running", title="One updated"
    )
    assert s1.session_id == s2.session_id == "desktop:conv-1"
    assert len(reg.list_sessions()) == 1
    assert reg.revision == 2

    acp_s = reg.upsert_session(
        source="acp", native_id="conv-1", state="awaiting_permission", title="ACP"
    )
    assert acp_s.session_id != s1.session_id
    assert acp_s.session_id == "acp:conv-1"

    perm = PendingPermission(
        request_id="r1",
        call_id="c1",
        tool_name="run_command",
        description="ls",
        args={"cmd": "ls"},
    )
    reg.register_permission(acp_s.session_id, perm)
    session_with_perm = reg.get_session(acp_s.session_id)
    assert session_with_perm is not None
    assert [p.request_id for p in session_with_perm.pending_permissions] == ["r1"]

    changed, resolved = reg.resolve_permission(acp_s.session_id, "r1", "approve", "creq-1")
    assert changed is True
    assert resolved.decision == "approve"
    assert resolved.status == "resolved"

    session_after_resolve = reg.get_session(acp_s.session_id)
    assert session_after_resolve is not None
    assert session_after_resolve.pending_permissions == []

    # Idempotent replay with same client_request_id and same decision
    changed_again, replayed = reg.resolve_permission(
        acp_s.session_id, "r1", "approve", "creq-1"
    )
    assert changed_again is False
    assert replayed.decision == "approve"

    # Conflicting decision raises PermissionAlreadyResolvedError
    with pytest.raises(PermissionAlreadyResolvedError):
        reg.resolve_permission(acp_s.session_id, "r1", "deny", "creq-2")

    # Different client_request_id on already resolved permission also raises
    with pytest.raises(PermissionAlreadyResolvedError):
        reg.resolve_permission(acp_s.session_id, "r1", "approve", "creq-2")

    # Conflicting decision even with same client_request_id raises
    with pytest.raises(PermissionAlreadyResolvedError):
        reg.resolve_permission(acp_s.session_id, "r1", "deny", "creq-1")


def test_registry_errors_and_expire_permission() -> None:
    reg = SessionRegistry()
    perm = PendingPermission(
        request_id="r-exp",
        call_id="c-exp",
        tool_name="write_file",
        description="write",
        args={},
    )

    with pytest.raises(SessionNotFoundError):
        reg.update_state("acp:missing", "idle")
    with pytest.raises(SessionNotFoundError):
        reg.register_permission("acp:missing", perm)
    with pytest.raises(SessionNotFoundError):
        reg.resolve_permission("acp:missing", "r-exp", "approve", "creq-1")
    with pytest.raises(SessionNotFoundError):
        reg.expire_permission("acp:missing", "r-exp")

    s = reg.upsert_session(source="acp", native_id="s-1", state="running", title="Test")
    with pytest.raises(PermissionNotFoundError):
        reg.resolve_permission(s.session_id, "unknown", "approve", "creq-1")
    with pytest.raises(PermissionNotFoundError):
        reg.expire_permission(s.session_id, "unknown")

    reg.register_permission(s.session_id, perm)
    rev_before_expire = reg.revision
    expired = reg.expire_permission(s.session_id, "r-exp")
    assert expired is not None
    assert expired.status == "expired"
    assert expired.decision is None
    assert reg.revision == rev_before_expire + 1

    session_view = reg.get_session(s.session_id)
    assert session_view is not None
    assert session_view.pending_permissions == []

    # Second expire is a safe no-op returning None without bumping revision
    assert reg.expire_permission(s.session_id, "r-exp") is None
    assert reg.revision == rev_before_expire + 1

    # Resolving an expired permission raises PermissionAlreadyResolvedError
    with pytest.raises(PermissionAlreadyResolvedError):
        reg.resolve_permission(s.session_id, "r-exp", "approve", "creq-late")


def test_registry_idempotent_create_request_tracking() -> None:
    reg = SessionRegistry()

    status, cached = reg.get_or_reserve_create_request("req-1")
    assert status == "reserved"
    assert cached is None

    # Concurrent duplicate sees in_flight
    status2, cached2 = reg.get_or_reserve_create_request("req-1")
    assert status2 == "in_flight"
    assert cached2 is None

    # Release on failure allows retry
    reg.release_create_request("req-1")
    status3, cached3 = reg.get_or_reserve_create_request("req-1")
    assert status3 == "reserved"
    assert cached3 is None

    session = reg.upsert_session(source="acp", native_id="n1", state="ready", title="New")
    stored = reg.store_create_result("req-1", session)
    assert stored.session_id == "acp:n1"

    status4, cached4 = reg.get_or_reserve_create_request("req-1")
    assert status4 == "completed"
    assert cached4 is not None
    assert cached4.session_id == "acp:n1"


def test_protocol_models_validation_and_json_roundtrip() -> None:
    req = CreateAcpSessionRequest(
        client_request_id="cr-1",
        cwd=r"D:\Projects\demo",
        prompt="hello",
        model=None,
    )
    assert req.client_request_id == "cr-1"

    prompt = PromptRequest(client_msg_id="m-1", text="run tests")
    assert prompt.text == "run tests"

    decision = PermissionDecisionRequest(decision="approve", client_request_id="cr-2")
    assert decision.decision == "approve"

    session = SessionView(
        session_id="acp:123",
        source="acp",
        native_id="123",
        state="ready",
        title="Demo",
        cwd=r"D:\Projects\demo",
    )
    sync_resp = SessionsSyncResponse(items=[session], revision=3)
    dumped = sync_resp.model_dump(mode="json")
    assert dumped["revision"] == 3
    assert dumped["items"][0]["session_id"] == "acp:123"

    env = WsEnvelope(
        seq=1,
        session_id="acp:123",
        source="acp",
        type="stream_delta",
        data={"text": "hi"},
    )
    assert env.v == 1

    ws_resp = WorkspacesResponse(roots=[r"D:\Projects"])
    assert ws_resp.roots == [r"D:\Projects"]

    health = HealthResponse(acp_available=True, desktop_hub_available=False)
    assert health.status == "ok"
