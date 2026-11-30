"""会话 .jsonl 扫描与 _trash 删除（PRD §7.2 / §7.6）。

会话文件统一位于 ``~/.pi/agent/sessions/*.jsonl``（不使用 ``~/.pi/agent/*.jsonl``）。
删除 = 移动到同目录 ``_trash`` 子目录，**不做物理删除**；当前打开的会话拒绝此操作。
"""

from __future__ import annotations

import json
import os
import re
import shutil
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable

from .errors import ErrorCode, PimacError
from .security import ensure_within

SESSION_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
DEFAULT_ROOT = Path.home() / ".pi" / "agent" / "sessions"
TRASH_DIRNAME = "_trash"


@dataclass(slots=True)
class SessionSummary:
    session_id: str
    path: str
    title: str
    created_at: float | None
    updated_at: float
    size: int
    message_count: int
    cwd: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "sessionId": self.session_id,
            "path": self.path,
            "title": self.title,
            "createdAt": self.created_at,
            "updatedAt": self.updated_at,
            "size": self.size,
            "messageCount": self.message_count,
            "cwd": self.cwd,
        }


def _read_head(path: Path, max_lines: int = 20) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for _ in range(max_lines):
                line = handle.readline()
                if not line:
                    break
                line = line.strip()
                if not line:
                    continue
                try:
                    payload = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(payload, dict):
                    items.append(payload)
    except OSError:
        return []
    return items


def _count_lines(path: Path) -> int:
    count = 0
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.strip():
                    count += 1
    except OSError:
        return 0
    return count


def _extract_meta(head: Iterable[dict[str, Any]]) -> dict[str, Any]:
    meta: dict[str, Any] = {}
    for item in head:
        for key in ("sessionId", "session_id", "id"):
            if key in item and "sessionId" not in meta and item.get(key):
                meta["sessionId"] = str(item[key])
        for key in ("title", "name", "summary"):
            if key in item and "title" not in meta and item.get(key):
                meta["title"] = str(item[key])
        for key in ("cwd", "projectPath", "workdir"):
            if key in item and "cwd" not in meta and item.get(key):
                meta["cwd"] = str(item[key])
        for key in ("createdAt", "created_at", "timestamp"):
            if key in item and "createdAt" not in meta and isinstance(item.get(key), (int, float)):
                meta["createdAt"] = float(item[key])
    return meta


class SessionStore:
    def __init__(
        self,
        root: Path | None = None,
        *,
        clock: Callable[[], float] = time.time,
        open_session_getter: Callable[[], Iterable[str]] | None = None,
    ) -> None:
        self.root = Path(root or DEFAULT_ROOT).expanduser()
        self._clock = clock
        self._open_getter = open_session_getter or (lambda: ())

    # ---- 工具 -----------------------------------------------------------
    def ensure_root(self) -> Path:
        self.root.mkdir(parents=True, exist_ok=True)
        return self.root

    def _validate_id(self, session_id: str) -> str:
        if not session_id or not SESSION_ID_RE.match(session_id):
            raise PimacError(ErrorCode.PATH_ESCAPE, "非法的会话 ID。")
        return session_id

    def session_path(self, session_id: str) -> Path:
        self._validate_id(session_id)
        candidate = (self.root / f"{session_id}.jsonl").resolve()
        ensure_within(self.root.resolve(), candidate)
        return candidate

    def is_open(self, session_id: str) -> bool:
        return session_id in set(self._open_getter())

    # ---- 列表 -----------------------------------------------------------
    def list_sessions(self, keyword: str | None = None, limit: int = 200) -> list[SessionSummary]:
        if not self.root.exists():
            return []
        keyword_lower = (keyword or "").strip().lower()
        summaries: list[SessionSummary] = []
        for path in sorted(self.root.glob("*.jsonl")):
            if not path.is_file():
                continue
            session_id = path.stem
            try:
                resolved = path.resolve()
                ensure_within(self.root.resolve(), resolved)
            except PimacError:
                continue
            head = _read_head(resolved)
            meta = _extract_meta(head)
            title = meta.get("title") or session_id
            if keyword_lower and keyword_lower not in title.lower() and keyword_lower not in session_id.lower():
                continue
            stat = resolved.stat()
            summaries.append(
                SessionSummary(
                    session_id=session_id,
                    path=str(resolved),
                    title=title,
                    created_at=meta.get("createdAt") or stat.st_ctime,
                    updated_at=stat.st_mtime,
                    size=stat.st_size,
                    message_count=_count_lines(resolved),
                    cwd=meta.get("cwd"),
                )
            )
        summaries.sort(key=lambda item: item.updated_at, reverse=True)
        return summaries[:limit]

    def get(self, session_id: str) -> SessionSummary | None:
        path = self.session_path(session_id)
        if not path.exists():
            return None
        head = _read_head(path)
        meta = _extract_meta(head)
        stat = path.stat()
        return SessionSummary(
            session_id=session_id,
            path=str(path),
            title=meta.get("title") or session_id,
            created_at=meta.get("createdAt") or stat.st_ctime,
            updated_at=stat.st_mtime,
            size=stat.st_size,
            message_count=_count_lines(path),
            cwd=meta.get("cwd"),
        )

    # ---- 删除（移动到 _trash）------------------------------------------
    def delete(self, session_id: str, *, allow_open: bool = False) -> dict[str, Any]:
        if self.is_open(session_id) and not allow_open:
            raise PimacError(ErrorCode.SESSION_FILE_LOCKED, "当前打开的会话不能删除，请先切换到其他会话。")
        path = self.session_path(session_id)
        if not path.exists():
            raise PimacError(ErrorCode.SESSION_NOT_FOUND, "会话文件不存在。")
        trash = self.root / TRASH_DIRNAME
        trash.mkdir(parents=True, exist_ok=True)
        target = trash / f"{session_id}.{int(self._clock())}.jsonl"
        shutil.move(str(path), str(target))
        return {
            "sessionId": session_id,
            "trashed": True,
            "trashPath": str(target.resolve()),
            "originalPath": str(path),
        }

    def trash_entries(self) -> list[dict[str, Any]]:
        trash = self.root / TRASH_DIRNAME
        if not trash.exists():
            return []
        entries: list[dict[str, Any]] = []
        for path in sorted(trash.glob("*.jsonl")):
            stat = path.stat()
            entries.append({"path": str(path), "size": stat.st_size, "updatedAt": stat.st_mtime})
        return entries

    # ---- 转录读取 -------------------------------------------------------
    def read_transcript(self, session_id: str, limit: int = 500) -> dict[str, Any]:
        path = self.session_path(session_id)
        if not path.exists():
            raise PimacError(ErrorCode.SESSION_NOT_FOUND, "会话文件不存在。")
        messages: list[dict[str, Any]] = []
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    messages.append(json.loads(line))
                except json.JSONDecodeError:
                    messages.append({"type": "unparsed", "raw": line[:400]})
        return {
            "sessionId": session_id,
            "path": str(path),
            "count": len(messages),
            "messages": messages[-limit:],
        }
