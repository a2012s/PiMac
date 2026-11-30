"""审计日志（评审修正 B9）。

所有由 PiCore 直接执行的本地命令（git status / git worktree remove / pi install /
kill 等）必须记录：时间、命令 argv、发起端、结果。日志落 ``logs/audit.log``（JSONL），
并对 token 做脱敏。
"""

from __future__ import annotations

import json
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

from .security import redact


@dataclass(slots=True)
class AuditEntry:
    ts: float
    action: str
    argv: list[str]
    actor: str
    result: str
    project: str | None = None
    error: str | None = None
    detail: dict[str, Any] = field(default_factory=dict)
    seq: int = 0

    def to_state(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "ts": self.ts,
            "action": self.action,
            "argv": self.argv,
            "actor": self.actor,
            "result": self.result,
        }
        if self.project:
            payload["project"] = self.project
        if self.error:
            payload["error"] = self.error
        if self.detail:
            payload["detail"] = self.detail
        return payload


class AuditLog:
    """线程安全 JSONL 审计日志；``path=None`` 时仅保留在内存（测试用）。"""

    def __init__(
        self,
        path: Path | None,
        *,
        clock: Callable[[], float] = time.time,
        secrets: Iterable[str | None] = (),
        memory_limit: int = 1000,
    ) -> None:
        self.path = Path(path) if path is not None else None
        self._clock = clock
        self._secrets = list(secrets)
        self._memory: list[dict[str, Any]] = []
        self._memory_limit = memory_limit
        self._lock = threading.RLock()
        self._seq = 0
        if self.path is not None:
            self.path.parent.mkdir(parents=True, exist_ok=True)

    def add_secret(self, secret: str | None) -> None:
        if secret:
            self._secrets.append(secret)

    def record(
        self,
        *,
        actor: str,
        action: str,
        argv: Iterable[str] | str,
        result: str = "ok",
        project: str | None = None,
        error: str | None = None,
        detail: dict[str, Any] | None = None,
    ) -> AuditEntry:
        argv_list = [argv] if isinstance(argv, str) else list(argv)
        with self._lock:
            self._seq += 1
            entry = AuditEntry(
                ts=self._clock(),
                action=action,
                argv=argv_list,
                actor=actor,
                result=result,
                project=project,
                error=error,
                detail=dict(detail or {}),
                seq=self._seq,
            )
            record = entry.to_state()
            text = redact(json.dumps(record, ensure_ascii=False), self._secrets)
            self._memory.append(json.loads(text))
            if len(self._memory) > self._memory_limit:
                del self._memory[: len(self._memory) - self._memory_limit]
            if self.path is not None:
                with self.path.open("a", encoding="utf-8") as handle:
                    handle.write(text + "\n")
            return entry

    def tail(self, limit: int = 100) -> list[dict[str, Any]]:
        with self._lock:
            return list(self._memory[-limit:])

    def count(self) -> int:
        with self._lock:
            return len(self._memory)
