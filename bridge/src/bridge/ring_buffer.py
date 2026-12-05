from collections import deque
from typing import Any

from bridge.models import SessionSource, WsEnvelope


class EventRingBuffer:
    """In-memory per-session bounded event buffer with monotonic sequence numbers."""

    def __init__(self, max_events: int = 500) -> None:
        if max_events < 1:
            raise ValueError(f"max_events must be >= 1, got {max_events}.")
        self._max_events = max_events
        self._buffers: dict[str, deque[WsEnvelope]] = {}
        self._seqs: dict[str, int] = {}

    @property
    def max_events(self) -> int:
        """Maximum number of retained events per session."""
        return self._max_events

    def append(
        self,
        session_id: str,
        source: SessionSource,
        event_type: str,
        data: dict[str, Any] | None = None,
    ) -> WsEnvelope:
        """Assign the next per-session sequence number, buffer the event, and return it."""
        next_seq = self._seqs.get(session_id, 0) + 1
        self._seqs[session_id] = next_seq

        envelope = WsEnvelope(
            v=1,
            seq=next_seq,
            session_id=session_id,
            source=source,
            type=event_type,
            data=dict(data) if data is not None else {},
        )
        buf = self._buffers.get(session_id)
        if buf is None:
            buf = deque(maxlen=self._max_events)
            self._buffers[session_id] = buf
        buf.append(envelope)
        return envelope

    def replay_since(
        self, session_id: str, last_seq: int
    ) -> tuple[bool, int, list[WsEnvelope]]:
        """Replay events with seq > last_seq.

        Returns `(evicted, oldest_seq, events)`. When events needed after `last_seq`
        have already been evicted (`last_seq < oldest_retained - 1`), returns
        `(True, oldest_retained, [])` so the client performs a full reload.
        """
        buf = self._buffers.get(session_id)
        if not buf:
            return (False, 0, [])

        oldest_retained = buf[0].seq
        if last_seq < oldest_retained - 1:
            return (True, oldest_retained, [])

        events = [event for event in buf if event.seq > last_seq]
        return (False, oldest_retained, events)

    def latest_seq(self, session_id: str) -> int:
        """Return the latest assigned sequence number for a session (0 if none)."""
        return self._seqs.get(session_id, 0)

    def clear_session(self, session_id: str) -> None:
        """Drop retained events and sequence state for a session."""
        self._buffers.pop(session_id, None)
        self._seqs.pop(session_id, None)
