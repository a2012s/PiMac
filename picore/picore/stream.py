"""增量流式合批与 seq 编号 / 断点续发。

PRD §7.3.3：16–33ms 或累积 ≥20 字符触发一次 ``stream.delta``；
客户端按 ``seq`` 排序去重，支持乱序与断点续传（重连带 ``lastSeq``）。
"""

from __future__ import annotations

import threading
import time
import uuid
from collections import deque
from dataclasses import dataclass, field
from typing import Any, Callable, Iterable


@dataclass(slots=True)
class _MessageState:
    seq: int = 0
    pending: list[str] = field(default_factory=list)
    pending_kind: str = "text"
    pending_started: float | None = None
    ring: deque = field(default_factory=lambda: deque(maxlen=4096))

    def pending_chars(self) -> int:
        return sum(len(item) for item in self.pending)


class StreamAggregator:
    """按 (projectId, turnId, messageId) 维度聚合增量文本。"""

    def __init__(
        self,
        *,
        interval_ms: int = 24,
        max_chars: int = 20,
        ring_size: int = 8192,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._interval = max(interval_ms, 0) / 1000.0
        self._max_chars = max(max_chars, 1)
        self._ring_size = max(ring_size, 1)
        self._clock = clock
        self._lock = threading.RLock()
        self._states: dict[tuple[str, str, str], _MessageState] = {}

    # ---- 内部 -----------------------------------------------------------
    def _state(self, project_id: str, turn_id: str, message_id: str) -> _MessageState:
        key = (project_id, turn_id, message_id)
        state = self._states.get(key)
        if state is None:
            state = _MessageState()
            state.ring = deque(maxlen=self._ring_size)
            self._states[key] = state
        return state

    def _emit(self, project_id: str, turn_id: str, message_id: str, state: _MessageState) -> dict[str, Any] | None:
        if not state.pending:
            return None
        text = "".join(state.pending)
        state.pending.clear()
        state.pending_started = None
        state.seq += 1
        message = {
            "type": "stream.delta",
            "id": uuid.uuid4().hex,
            "projectId": project_id,
            "turnId": turn_id,
            "messageId": message_id,
            "seq": state.seq,
            "text": text,
            "kind": state.pending_kind,
        }
        state.ring.append(message)
        return message

    # ---- 对外 -----------------------------------------------------------
    def feed(
        self,
        project_id: str,
        turn_id: str,
        message_id: str,
        text: str,
        kind: str = "text",
        *,
        force: bool = False,
    ) -> list[dict[str, Any]]:
        """喂入一段增量；达到阈值则产出 batch，否则返回空列表。"""
        if not text:
            return []
        now = self._clock()
        emitted: list[dict[str, Any]] = []
        with self._lock:
            state = self._state(project_id, turn_id, message_id)
            if state.pending and state.pending_kind != kind:
                batch = self._emit(project_id, turn_id, message_id, state)
                if batch:
                    emitted.append(batch)
            state.pending_kind = kind
            if state.pending_started is None:
                state.pending_started = now
            state.pending.append(text)
            elapsed = now - state.pending_started
            if force or state.pending_chars() >= self._max_chars or elapsed >= self._interval:
                batch = self._emit(project_id, turn_id, message_id, state)
                if batch:
                    emitted.append(batch)
        return emitted

    def tick(self) -> list[dict[str, Any]]:
        """按时间推进：把超过 16–33ms 未发出的 pending 冲刷出去。"""
        now = self._clock()
        emitted: list[dict[str, Any]] = []
        with self._lock:
            for (project_id, turn_id, message_id), state in self._states.items():
                if not state.pending or state.pending_started is None:
                    continue
                if now - state.pending_started >= self._interval:
                    batch = self._emit(project_id, turn_id, message_id, state)
                    if batch:
                        emitted.append(batch)
        return emitted

    def flush(
        self,
        *,
        project_id: str | None = None,
        turn_id: str | None = None,
        message_id: str | None = None,
    ) -> list[dict[str, Any]]:
        """强制冲刷（agent_settled / 流结束时调用，保证不漏尾巴）。"""
        emitted: list[dict[str, Any]] = []
        with self._lock:
            for key, state in self._states.items():
                pid, tid, mid = key
                if project_id is not None and pid != project_id:
                    continue
                if turn_id is not None and tid != turn_id:
                    continue
                if message_id is not None and mid != message_id:
                    continue
                batch = self._emit(pid, tid, mid, state)
                if batch:
                    emitted.append(batch)
        return emitted

    def last_seq(self, project_id: str, turn_id: str, message_id: str) -> int:
        with self._lock:
            state = self._states.get((project_id, turn_id, message_id))
            return state.seq if state else 0

    def resend(
        self,
        project_id: str,
        turn_id: str,
        message_id: str,
        last_seq: int,
        *,
        limit: int = 1000,
    ) -> dict[str, Any]:
        """断点续传：只补 `lastSeq` 之后的缺口，同 seq 由客户端幂等覆盖。

        语义三条（客户端与 PiCore 共同遵守）：
        1. `lastSeq` 是客户端**连续到手**的最大 seq（不是最大值），因此 `lastSeq < n`
           表示 `lastSeq+1..n` 全部缺失，服务端只需从 `lastSeq+1` 起按 seq 升序给；
        2. 客户端对同 seq 覆盖写、不追加，故即使补发与已到片段重叠也不会重复；
        3. ring 若已淘汰早于缺口的片段（`ring[0].seq > lastSeq+1`），`truncated=True`
           明示"开头缺失、无法补齐"，避免客户端以为拿到了完整正文。
        """
        next_seq = last_seq + 1
        truncated = False
        with self._lock:
            state = self._states.get((project_id, turn_id, message_id))
            if state is None:
                deltas: list[dict[str, Any]] = []
            else:
                deltas = [
                    {"seq": item["seq"], "text": item["text"], "kind": item["kind"]}
                    for item in state.ring
                    if item["seq"] >= next_seq
                ][:limit]
                if state.ring and state.ring[0]["seq"] > next_seq:
                    truncated = True
        return {
            "type": "stream.resend",
            "id": uuid.uuid4().hex,
            "projectId": project_id,
            "turnId": turn_id,
            "messageId": message_id,
            "fromSeq": last_seq,
            "truncated": truncated,
            "deltas": deltas,
        }

    def resend_for_last_seqs(
        self,
        project_id: str,
        turn_id: str,
        last_seqs: dict[str, int],
    ) -> list[dict[str, Any]]:
        """重连时按 hello.lastSeq 批量补发当前 turn 内所有 message 的缺口。"""
        results: list[dict[str, Any]] = []
        with self._lock:
            keys = [key for key in self._states if key[0] == project_id and key[1] == turn_id]
        for pid, tid, mid in keys:
            wanted = int(last_seqs.get(mid, 0))
            if self.last_seq(pid, tid, mid) > wanted:
                results.append(self.resend(pid, tid, mid, wanted))
        return results

    def reset(self, project_id: str | None = None) -> None:
        with self._lock:
            for key in list(self._states.keys()):
                if project_id is None or key[0] == project_id:
                    del self._states[key]

    def pending_messages(self) -> Iterable[tuple[str, str, str]]:
        with self._lock:
            return [key for key, state in self._states.items() if state.pending]
