from __future__ import annotations

import asyncio
import contextlib
from collections import OrderedDict
from dataclasses import dataclass, field

from fastapi import WebSocket

from bridge.models import (
    SessionView,
    WsEnvelope,
    WsReplayCompleteMessage,
    WsReplayResetMessage,
)
from bridge.registry import SessionRegistry
from bridge.ring_buffer import EventRingBuffer


@dataclass(slots=True)
class _ClientState:
    ws: WebSocket
    session_id: str | None = None
    min_live_seq: int = 0
    send_lock: asyncio.Lock = field(default_factory=asyncio.Lock)


class WsHub:
    """Manages authenticated WebSocket connections, session subscriptions, and dedup."""

    def __init__(self, max_dedup_ids: int = 2048) -> None:
        if max_dedup_ids < 1:
            raise ValueError(f"max_dedup_ids must be >= 1, got {max_dedup_ids}.")
        self._clients: dict[WebSocket, _ClientState] = {}
        self._seen_msg_ids: OrderedDict[str, None] = OrderedDict()
        self._max_dedup_ids = max_dedup_ids

    @property
    def client_count(self) -> int:
        """Number of currently authenticated WebSocket clients."""
        return len(self._clients)

    def register(self, ws: WebSocket) -> None:
        """Register an authenticated WebSocket client (initially global-sync only)."""
        self._clients[ws] = _ClientState(ws=ws)

    def unregister(self, ws: WebSocket) -> None:
        """Remove a WebSocket client from active subscriptions."""
        self._clients.pop(ws, None)

    def check_and_record_msg_id(self, client_msg_id: str) -> bool:
        """Record `client_msg_id` if unseen; return False if it is a duplicate."""
        if client_msg_id in self._seen_msg_ids:
            return False
        self._seen_msg_ids[client_msg_id] = None
        while len(self._seen_msg_ids) > self._max_dedup_ids:
            self._seen_msg_ids.popitem(last=False)
        return True

    async def subscribe(
        self,
        ws: WebSocket,
        session_id: str | None,
        last_seq: int,
        ring_buffer: EventRingBuffer,
        registry: SessionRegistry,
    ) -> None:
        """Subscribe `ws` to a session (or `None` for global sync) and replay events."""
        client = self._clients.get(ws)
        if client is None:
            return

        async with client.send_lock:
            if ws not in self._clients:
                return

            if session_id is None:
                client.session_id = None
                client.min_live_seq = 0
                return

            client.session_id = session_id
            evicted, oldest_seq, events = ring_buffer.replay_since(session_id, last_seq)
            session = registry.get_session(session_id)
            pending = session.pending_permissions if session is not None else []

            if evicted:
                client.min_live_seq = ring_buffer.latest_seq(session_id)
                reset_msg = WsReplayResetMessage(
                    session_id=session_id,
                    oldest_seq=oldest_seq,
                    pending_permissions=pending,
                ).model_dump(mode="json")
                await ws.send_json(reset_msg)
                return

            client.min_live_seq = events[-1].seq if events else last_seq
            for env in events:
                await ws.send_json(env.model_dump(mode="json"))

            complete_msg = WsReplayCompleteMessage(
                session_id=session_id,
                pending_permissions=pending,
            ).model_dump(mode="json")
            await ws.send_json(complete_msg)

    async def broadcast_session_event(self, env: WsEnvelope) -> None:
        """Send a session event to authenticated clients subscribed to `env.session_id`."""
        if env.session_id is None:
            return

        payload = env.model_dump(mode="json")
        targets = [
            client
            for client in list(self._clients.values())
            if client.session_id == env.session_id
        ]
        for client in targets:
            async with client.send_lock:
                if client.ws not in self._clients or client.session_id != env.session_id:
                    continue
                if env.seq <= client.min_live_seq:
                    continue
                client.min_live_seq = env.seq
                with contextlib.suppress(Exception):
                    await client.ws.send_json(payload)
                    continue
                self.unregister(client.ws)

    async def broadcast_sessions_sync(self, revision: int, items: list[SessionView]) -> None:
        """Broadcast a non-buffered `sessions_sync` snapshot to all authenticated clients."""
        envelope = WsEnvelope(
            v=1,
            seq=0,
            session_id=None,
            source=None,
            type="sessions_sync",
            data={
                "revision": revision,
                "items": [item.model_dump(mode="json") for item in items],
            },
        )
        payload = envelope.model_dump(mode="json")
        targets = list(self._clients.values())
        for client in targets:
            async with client.send_lock:
                if client.ws not in self._clients:
                    continue
                with contextlib.suppress(Exception):
                    await client.ws.send_json(payload)
                    continue
                self.unregister(client.ws)
