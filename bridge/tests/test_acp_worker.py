import asyncio
import sys
from pathlib import Path

import pytest

from bridge.acp_worker import AcpSupervisor, AcpWorker
from bridge.config import BridgeConfig
from bridge.models import WsEnvelope
from bridge.registry import PermissionAlreadyResolvedError, SessionRegistry
from bridge.ring_buffer import EventRingBuffer

FAKE_ACP_SCRIPT = """\
import json
import sys

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\\n")
    sys.stdout.flush()

mode = sys.argv[1] if len(sys.argv) > 1 else "stream"

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    rpc_id = msg.get("id")

    if method == "initialize":
        params = msg.get("params", {})
        assert params.get("protocolVersion") == 1
        send({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "fake-acp", "version": "0.1.0"},
                "agentCapabilities": {},
            },
        })
    elif method == "session/new":
        send({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {"sessionId": f"native-{mode}"},
        })
    elif method == "session/prompt":
        if mode == "stream":
            large_text = "A" * (140 * 1024)
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": f"native-{mode}",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": large_text},
                    },
                },
            })
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": f"native-{mode}",
                    "update": {
                        "sessionUpdate": "agent_thought_chunk",
                        "content": {"type": "text", "text": "thinking step"},
                    },
                },
            })
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": f"native-{mode}",
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "tc-1",
                        "title": "read_file",
                        "status": "completed",
                        "rawInput": {"path": "README.md"},
                        "rawOutput": "ok",
                    },
                },
            })
            send({
                "jsonrpc": "2.0",
                "id": rpc_id,
                "result": {"stopReason": "end_turn"},
            })
        elif mode == "permission":
            send({
                "jsonrpc": "2.0",
                "id": 101,
                "method": "session/request_permission",
                "params": {
                    "requestId": "perm-1",
                    "toolCall": {
                        "toolCallId": "call-1",
                        "title": "Run git status",
                        "kind": "run_command",
                        "rawInput": {"cmd": "git status"},
                    },
                    "options": [
                        {"optionId": "allow-once", "name": "Allow once", "kind": "allow_once"},
                        {"optionId": "reject-once", "name": "Reject", "kind": "reject_once"},
                    ],
                },
            })
            resp1 = json.loads(sys.stdin.readline())
            assert resp1["id"] == 101
            outcome1 = resp1["result"]["outcome"]
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": f"native-{mode}",
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": f"approved:{outcome1['optionId']}"},
                    },
                },
            })
            send({
                "jsonrpc": "2.0",
                "id": 102,
                "method": "session/request_permission",
                "params": {
                    "requestId": "perm-2",
                    "toolCall": {
                        "toolCallId": "call-2",
                        "title": "Delete file",
                        "kind": "delete_file",
                        "rawInput": {"path": "secret.txt"},
                    },
                    "options": [
                        {"optionId": "allow-once", "name": "Allow once", "kind": "allow_once"},
                        {"optionId": "reject-once", "name": "Reject", "kind": "reject_once"},
                    ],
                },
            })
            resp2_line = sys.stdin.readline()
            if resp2_line:
                resp2 = json.loads(resp2_line)
                if "result" in resp2:
                    outcome = resp2["result"].get("outcome", {})
                    assert outcome.get("optionId") != "allow-once"
                    assert resp2["result"].get("approved") is not True
            send({
                "jsonrpc": "2.0",
                "id": rpc_id,
                "result": {"stopReason": "end_turn"},
            })
        elif mode == "cancel":
            # Wait for cancel notification
            cancel_line = sys.stdin.readline()
            if cancel_line:
                cancel_msg = json.loads(cancel_line)
                if cancel_msg.get("method") == "session/cancel":
                    send({
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": f"native-{mode}",
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": {"type": "text", "text": "cancelled_ack"},
                            },
                        },
                    })
                    send({
                        "jsonrpc": "2.0",
                        "id": rpc_id,
                        "result": {"stopReason": "cancelled"},
                    })
        elif mode == "direct":
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "type": "stream_delta",
                    "text": "direct-chunk",
                },
            })
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "type": "thought",
                    "text": "direct-thought",
                },
            })
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc-2",
                    "name": "write_file",
                    "status": "in_progress",
                    "args": {"path": "x.py"},
                },
            })
            send({
                "jsonrpc": "2.0",
                "id": 201,
                "method": "permission/request",
                "params": {
                    "requestId": "perm-no-opts",
                    "callId": "tc-2",
                    "toolName": "write_file",
                    "description": "Write x.py",
                    "args": {"path": "x.py"},
                },
            })
            resp = json.loads(sys.stdin.readline())
            assert resp["id"] == 201
            assert resp["result"] == {"approved": False, "decision": "deny"}
            send({
                "jsonrpc": "2.0",
                "id": rpc_id,
                "result": {"stopReason": "end_turn"},
            })
    elif method == "session/cancel":
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": f"native-{mode}",
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "cancelled_ack"},
                },
            },
        })
"""


def _write_fake_acp(tmp_path: Path) -> Path:
    script_path = tmp_path / "fake_acp.py"
    script_path.write_text(FAKE_ACP_SCRIPT, encoding="utf-8")
    return script_path


async def _wait_until(predicate, timeout: float = 3.0) -> None:
    deadline = asyncio.get_running_loop().time() + timeout
    while not predicate():
        if asyncio.get_running_loop().time() >= deadline:
            raise TimeoutError("Timed out waiting for condition")
        await asyncio.sleep(0.01)


async def test_acp_initialize_prompt_stream_and_large_frame(tmp_path: Path) -> None:
    script = _write_fake_acp(tmp_path)
    registry = SessionRegistry()
    ring_buffer = EventRingBuffer(max_events=100)
    received: list[WsEnvelope] = []

    async def on_event(env: WsEnvelope) -> None:
        received.append(env)

    worker = AcpWorker(
        command=[sys.executable, str(script), "stream"],
        cwd=tmp_path,
        registry=registry,
        ring_buffer=ring_buffer,
        on_event=on_event,
        acp_request_timeout_s=5.0,
    )

    try:
        await worker.start()
        assert worker.session_id == "acp:native-stream"
        session = registry.get_session("acp:native-stream")
        assert session is not None
        assert session.state == "ready"

        await worker.send_prompt("hello world")

        _, _, events = ring_buffer.replay_since("acp:native-stream", 0)
        assert [e.type for e in events] == [
            "session_state",
            "stream_delta",
            "thought",
            "tool_call",
            "session_state",
        ]
        assert events[0].data == {"state": "running"}
        assert len(events[1].data["text"]) == 140 * 1024
        assert events[2].data == {"text": "thinking step"}
        assert events[3].data["call_id"] == "tc-1"
        assert events[3].data["name"] == "read_file"
        assert events[3].data["status"] == "completed"
        assert events[4].data == {"state": "idle"}
        assert [e.seq for e in received] == [e.seq for e in events]
    finally:
        await worker.close()


async def test_acp_permission_gate_approve_and_timeout(tmp_path: Path) -> None:
    script = _write_fake_acp(tmp_path)
    registry = SessionRegistry()
    ring_buffer = EventRingBuffer(max_events=100)

    worker = AcpWorker(
        command=[sys.executable, str(script), "permission"],
        cwd=tmp_path,
        registry=registry,
        ring_buffer=ring_buffer,
        acp_request_timeout_s=5.0,
        permission_timeout_s=0.15,
    )

    try:
        await worker.start()
        prompt_task = asyncio.create_task(worker.send_prompt("run sensitive tools"))

        await _wait_until(
            lambda: (
                (s := registry.get_session("acp:native-permission")) is not None
                and len(s.pending_permissions) == 1
                and s.pending_permissions[0].request_id == "perm-1"
            )
        )
        session = registry.get_session("acp:native-permission")
        assert session is not None
        assert session.state == "awaiting_permission"
        assert session.pending_permissions[0].tool_name == "run_command"

        await worker.respond_permission("perm-1", "approve")

        await _wait_until(
            lambda: any(
                e.type == "stream_delta" and e.data.get("text") == "approved:allow-once"
                for e in ring_buffer.replay_since("acp:native-permission", 0)[2]
            )
        )

        await _wait_until(
            lambda: (
                (s := registry.get_session("acp:native-permission")) is not None
                and len(s.pending_permissions) == 1
                and s.pending_permissions[0].request_id == "perm-2"
            )
        )

        # Leave perm-2 unanswered past permission_timeout_s=0.15
        await _wait_until(
            lambda: any(
                e.type == "error" and e.data.get("code") == "permission_prompt_timeout"
                for e in ring_buffer.replay_since("acp:native-permission", 0)[2]
            ),
            timeout=2.0,
        )

        await prompt_task

        _, _, events = ring_buffer.replay_since("acp:native-permission", 0)
        timeout_errors = [
            e
            for e in events
            if e.type == "error" and e.data.get("code") == "permission_prompt_timeout"
        ]
        assert len(timeout_errors) == 1
        assert timeout_errors[0].data["retryable"] is False

        final_session = registry.get_session("acp:native-permission")
        assert final_session is not None
        assert final_session.pending_permissions == []

        with pytest.raises(PermissionAlreadyResolvedError):
            await worker.respond_permission("perm-2", "approve")
    finally:
        await worker.close()


async def test_acp_worker_clean_shutdown(tmp_path: Path) -> None:
    script = _write_fake_acp(tmp_path)
    registry = SessionRegistry()
    ring_buffer = EventRingBuffer(max_events=100)
    config = BridgeConfig(
        allowed_workspaces=[tmp_path],
        token_file=tmp_path / "token.txt",
        agy_binary=sys.executable,
    )

    def worker_factory(**kwargs):
        return AcpWorker(
            command=[sys.executable, str(script), "cancel"],
            **kwargs,
        )

    supervisor = AcpSupervisor(
        config=config,
        registry=registry,
        ring_buffer=ring_buffer,
        worker_factory=worker_factory,
    )

    view1 = await supervisor.create_session(
        cwd=tmp_path,
        initial_prompt=None,
        model=None,
        client_request_id="req-create-1",
    )
    view2 = await supervisor.create_session(
        cwd=tmp_path,
        initial_prompt=None,
        model=None,
        client_request_id="req-create-1",
    )
    assert view1.session_id == "acp:native-cancel"
    assert view2.session_id == view1.session_id

    worker = supervisor.get_worker(view1.session_id)
    assert worker is not None
    proc = worker.process
    assert proc is not None
    assert proc.returncode is None

    prompt_task = asyncio.create_task(worker.send_prompt("hang until cancel"))
    await asyncio.sleep(0.05)
    await worker.cancel()
    await prompt_task

    _, _, events = ring_buffer.replay_since(view1.session_id, 0)
    assert any(
        e.type == "stream_delta" and e.data.get("text") == "cancelled_ack"
        for e in events
    )

    await supervisor.shutdown_all()
    assert proc.returncode is not None
    assert supervisor.get_worker(view1.session_id) is None
    closed_view = registry.get_session(view1.session_id)
    assert closed_view is not None
    assert closed_view.state == "closed"


async def test_acp_direct_updates_deny_fallback_and_initial_prompt(tmp_path: Path) -> None:
    script = _write_fake_acp(tmp_path)
    registry = SessionRegistry()
    ring_buffer = EventRingBuffer(max_events=100)
    config = BridgeConfig(
        allowed_workspaces=[tmp_path],
        token_file=tmp_path / "token.txt",
        agy_binary=sys.executable,
    )

    def worker_factory(**kwargs):
        return AcpWorker(
            command=[sys.executable, str(script), "direct"],
            **kwargs,
        )

    supervisor = AcpSupervisor(
        config=config,
        registry=registry,
        ring_buffer=ring_buffer,
        worker_factory=worker_factory,
    )

    try:
        view = await supervisor.create_session(
            cwd=tmp_path,
            initial_prompt="do work",
            model="gemini-2.5-pro",
            client_request_id="req-direct-1",
        )
        worker = supervisor.get_worker(view.session_id)
        assert worker is not None

        await _wait_until(
            lambda: (
                (s := registry.get_session(view.session_id)) is not None
                and len(s.pending_permissions) == 1
                and s.pending_permissions[0].request_id == "perm-no-opts"
            )
        )
        await worker.respond_permission("perm-no-opts", "deny")

        await _wait_until(
            lambda: (
                (s := registry.get_session(view.session_id)) is not None
                and s.state == "idle"
            )
        )

        _, _, events = ring_buffer.replay_since(view.session_id, 0)
        assert [e.type for e in events] == [
            "session_state",
            "stream_delta",
            "thought",
            "tool_call",
            "permission_request",
            "permission_response",
            "session_state",
        ]
        assert events[1].data == {"text": "direct-chunk"}
        assert events[2].data == {"text": "direct-thought"}
        assert events[3].data["status"] == "running"
        assert events[5].data == {
            "request_id": "perm-no-opts",
            "decision": "deny",
            "status": "resolved",
        }
        assert events[6].data == {"state": "idle"}
    finally:
        await supervisor.shutdown_all()
