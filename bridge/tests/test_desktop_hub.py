import json
import os
from pathlib import Path
from typing import Any

import httpx
import pytest

from bridge.desktop_hub import (
    DesktopHubClient,
    DesktopHubUnavailableError,
    HubEndpoint,
    is_pid_alive,
)


def _write_hub_file(
    directory: Path,
    filename: str,
    *,
    pid: int,
    http_port: int,
    https_port: int | None = None,
    ls_version: str = "2.35.2",
    csrf_token: str = "csrf-token",
) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    data: dict[str, Any] = {
        "pid": pid,
        "httpPort": http_port,
        "lsVersion": ls_version,
        "csrfToken": csrf_token,
    }
    if https_port is not None:
        data["httpsPort"] = https_port
    path = directory / filename
    path.write_text(json.dumps(data), encoding="utf-8")
    return path


def test_is_pid_alive_current_process_and_invalid_pids() -> None:
    assert is_pid_alive(os.getpid()) is True
    assert is_pid_alive(0) is False
    assert is_pid_alive(-42) is False
    assert is_pid_alive(999_999_999) is False


@pytest.mark.asyncio
async def test_discover_ignores_stale_pid_and_corrupt_files_and_picks_live(
    tmp_path: Path,
) -> None:
    (tmp_path / "hub_corrupt.json").write_text("{not-json", encoding="utf-8")
    (tmp_path / "hub_missing_fields.json").write_text(json.dumps({"pid": 4242}), encoding="utf-8")
    _write_hub_file(
        tmp_path,
        "hub_1111.json",
        pid=999999,
        http_port=1111,
        https_port=1112,
        ls_version="2.35.2",
        csrf_token="dead",
    )
    _write_hub_file(
        tmp_path,
        "hub_2222.json",
        pid=4242,
        http_port=2222,
        https_port=2223,
        ls_version="2.35.2",
        csrf_token="live-csrf",
    )

    client = DesktopHubClient(daemon_dir=tmp_path, pid_alive_fn=lambda pid: pid == 4242)
    ep = client.discover()
    assert isinstance(ep, HubEndpoint)
    assert ep.pid == 4242
    assert ep.http_port == 2222
    assert ep.https_port == 2223
    assert ep.csrf_token == "live-csrf"
    assert ep.ls_version == "2.35.2"
    assert client.is_available() is True


@pytest.mark.asyncio
async def test_discover_ttl_caching_and_force_refresh(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    now = 100.0
    monkeypatch.setattr("bridge.desktop_hub.time.monotonic", lambda: now)

    _write_hub_file(
        tmp_path,
        "hub_2222.json",
        pid=4242,
        http_port=2222,
        https_port=2223,
        csrf_token="tok-1",
    )
    probe_calls = 0

    def fake_alive(pid: int) -> bool:
        nonlocal probe_calls
        probe_calls += 1
        return pid == 4242

    client = DesktopHubClient(daemon_dir=tmp_path, pid_alive_fn=fake_alive, cache_ttl_s=5.0)

    ep1 = client.discover()
    assert ep1 is not None
    assert ep1.csrf_token == "tok-1"
    assert probe_calls == 1

    # Mutate file within TTL -> should return cached endpoint without re-probing
    _write_hub_file(
        tmp_path,
        "hub_2222.json",
        pid=4242,
        http_port=2222,
        https_port=2223,
        csrf_token="tok-2",
    )
    now += 2.0
    ep2 = client.discover()
    assert ep2 is not None
    assert ep2.csrf_token == "tok-1"
    assert probe_calls == 1

    # force=True bypasses TTL
    ep3 = client.discover(force=True)
    assert ep3 is not None
    assert ep3.csrf_token == "tok-2"
    assert probe_calls == 2

    # Advancing past TTL refreshes cache automatically
    _write_hub_file(
        tmp_path,
        "hub_2222.json",
        pid=4242,
        http_port=2222,
        https_port=2223,
        csrf_token="tok-3",
    )
    now += 5.1
    ep4 = client.discover()
    assert ep4 is not None
    assert ep4.csrf_token == "tok-3"
    assert probe_calls == 3


@pytest.mark.asyncio
async def test_list_conversations_connect_headers_and_graceful_unavailable(
    tmp_path: Path,
) -> None:
    captured: dict[str, Any] = {}

    def handler(request: httpx.Request) -> httpx.Response:
        captured["headers"] = dict(request.headers)
        captured["url"] = str(request.url)
        captured["body"] = json.loads(request.content.decode("utf-8"))
        return httpx.Response(
            200,
            json={
                "conversations": [
                    {"id": "c1", "state": {"summary": "Hello", "runState": "RUN_STATE_IDLE"}}
                ]
            },
        )

    _write_hub_file(
        tmp_path,
        "hub_5000.json",
        pid=4242,
        http_port=5000,
        https_port=5001,
        ls_version="2.35.2",
        csrf_token="tok-1",
    )
    transport = httpx.MockTransport(handler)
    client = DesktopHubClient(
        daemon_dir=tmp_path, pid_alive_fn=lambda pid: pid == 4242, transport=transport
    )
    convs = await client.list_conversations(page_size=15)
    assert len(convs) == 1
    assert convs[0]["id"] == "c1"
    assert captured["headers"]["connect-protocol-version"] == "1"
    assert captured["headers"]["x-antigravity-csrf-token"] == "tok-1"
    assert captured["headers"]["content-type"] == "application/json"
    assert captured["url"] == "http://127.0.0.1:5000/product.v1.ConversationService/ListConversations"
    assert captured["body"] == {"pageSize": 15}

    # Missing daemon dir returns [] cleanly and reports unavailable
    empty_client = DesktopHubClient(daemon_dir=tmp_path / "missing")
    assert await empty_client.list_conversations() == []
    assert empty_client.is_available() is False


@pytest.mark.asyncio
async def test_get_create_and_send_prompt_rpcs(tmp_path: Path) -> None:
    requests: list[tuple[str, dict[str, Any], dict[str, str]]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content.decode("utf-8"))
        requests.append((str(request.url), body, dict(request.headers)))
        if request.url.path.endswith("/GetConversation"):
            return httpx.Response(200, json={"conversation": {"id": "conv-1", "title": "T"}})
        if request.url.path.endswith("/CreateConversation"):
            return httpx.Response(200, json={"conversation": {"id": "conv-2"}})
        if request.url.path.endswith("/UpdateConversation"):
            return httpx.Response(200, json={"conversation": {"id": "conv-1", "accepted": True}})
        return httpx.Response(404)

    _write_hub_file(
        tmp_path,
        "hub_49475.json",
        pid=16660,
        http_port=49475,
        https_port=49474,
        ls_version="2.35.2",
        csrf_token="csrf-abc",
    )
    client = DesktopHubClient(
        daemon_dir=tmp_path,
        pid_alive_fn=lambda pid: pid == 16660,
        transport=httpx.MockTransport(handler),
    )

    got = await client.get_conversation("conv-1")
    assert got["conversation"]["id"] == "conv-1"

    created = await client.create_conversation("Fix tests", title="CI fix", project_id="proj-1")
    assert created["conversation"]["id"] == "conv-2"

    sent = await client.send_prompt("conv-1", "Run pytest")
    assert sent["conversation"]["accepted"] is True

    assert requests[0][0] == "http://127.0.0.1:49475/product.v1.ConversationService/GetConversation"
    assert requests[0][1] == {"conversationId": "conv-1"}
    assert requests[1][0] == (
        "http://127.0.0.1:49475/product.v1.ConversationService/CreateConversation"
    )
    assert requests[1][1] == {"prompt": "Fix tests", "title": "CI fix", "projectId": "proj-1"}
    assert requests[2][0] == (
        "http://127.0.0.1:49475/product.v1.ConversationService/UpdateConversation"
    )
    assert requests[2][1] == {"conversationId": "conv-1", "prompt": "Run pytest"}
    for _, _, headers in requests:
        assert headers["connect-protocol-version"] == "1"
        assert headers["x-antigravity-csrf-token"] == "csrf-abc"


@pytest.mark.asyncio
async def test_http_transport_and_status_errors_handled_gracefully(tmp_path: Path) -> None:
    _write_hub_file(
        tmp_path,
        "hub_49475.json",
        pid=16660,
        http_port=49475,
        https_port=49474,
        csrf_token="csrf-abc",
    )

    def failing_transport(request: httpx.Request) -> httpx.Response:
        raise httpx.ConnectError("connection refused", request=request)

    client = DesktopHubClient(
        daemon_dir=tmp_path,
        pid_alive_fn=lambda pid: pid == 16660,
        transport=httpx.MockTransport(failing_transport),
    )
    assert await client.list_conversations() == []
    with pytest.raises(DesktopHubUnavailableError):
        await client.get_conversation("c1")
    with pytest.raises(DesktopHubUnavailableError):
        await client.create_conversation("hello")
    with pytest.raises(DesktopHubUnavailableError):
        await client.send_prompt("c1", "hello")

    def http_500_transport(request: httpx.Request) -> httpx.Response:
        return httpx.Response(500, json={"error": "internal"})

    client_500 = DesktopHubClient(
        daemon_dir=tmp_path,
        pid_alive_fn=lambda pid: pid == 16660,
        transport=httpx.MockTransport(http_500_transport),
    )
    assert await client_500.list_conversations() == []
    with pytest.raises(DesktopHubUnavailableError):
        await client_500.get_conversation("c1")

    missing_client = DesktopHubClient(daemon_dir=tmp_path / "missing")
    with pytest.raises(DesktopHubUnavailableError):
        await missing_client.get_conversation("c1")
    with pytest.raises(DesktopHubUnavailableError):
        await missing_client.create_conversation("hello")
    with pytest.raises(DesktopHubUnavailableError):
        await missing_client.send_prompt("c1", "hello")
