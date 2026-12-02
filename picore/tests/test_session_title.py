"""会话标题：pi 的 set_session_name 是「追加 session_info」，列表必须读到它。

背景（真实联调发现）：pi 0.74 的 ``set_session_name`` 不改文件头，而是往 .jsonl
末尾 ``appendSessionInfo`` 追加 ``{"type":"session_info","name":...}``；
``getSessionName()`` 反向遍历取**最后一条**。PiCore 原先只用 ``_read_head(max_lines=20)``
取标题，真实会话长度必然超过 20 行，于是重命名永远不生效、列表一直显示 sessionId。
"""

from __future__ import annotations

import json
from pathlib import Path

from picore.sessions import SessionStore


def _session_lines(session_id: str, *, cwd: str, messages: int) -> list[str]:
    lines = [
        json.dumps(
            {
                "type": "session",
                "version": 3,
                "id": session_id,
                "timestamp": "2026-12-01T00:00:00.000Z",
                "cwd": cwd,
            },
            ensure_ascii=False,
        )
    ]
    for index in range(messages):
        lines.append(
            json.dumps(
                {
                    "type": "message",
                    "role": "user" if index % 2 == 0 else "assistant",
                    "content": f"第 {index} 条消息",
                    "timestamp": 1_700_000_000 + index,
                },
                ensure_ascii=False,
            )
        )
    return lines


def _write_session(root: Path, session_id: str, *, cwd: str, messages: int, names: list[str] | None = None) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    path = root / f"{session_id}.jsonl"
    lines = _session_lines(session_id, cwd=cwd, messages=messages)
    for offset, name in enumerate(names or []):
        lines.append(
            json.dumps(
                {
                    "type": "session_info",
                    "id": f"info{offset}",
                    "parentId": None,
                    "timestamp": f"2026-12-01T00:0{offset}:00.000Z",
                    "name": name,
                },
                ensure_ascii=False,
            )
        )
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


def test_rename_beyond_head_window_is_visible(tmp_path: Path) -> None:
    """会话 200 行、改名在末尾 —— 这正是「重命名之后列表没生效」的现场。"""
    root = tmp_path / "sessions"
    _write_session(root, "long", cwd=str(tmp_path), messages=200, names=["改好的名字"])
    store = SessionStore(root)

    listed = store.list_sessions()
    assert [item.session_id for item in listed] == ["long"]
    assert listed[0].title == "改好的名字"

    summary = store.get("long")
    assert summary is not None
    assert summary.title == "改好的名字"


def test_latest_session_info_wins(tmp_path: Path) -> None:
    """多次改名取最后一条，与 pi getSessionName 的反向遍历一致。"""
    root = tmp_path / "sessions"
    _write_session(root, "multi", cwd=str(tmp_path), messages=60, names=["第一版", "第二版", "最终版"])
    store = SessionStore(root)
    assert store.get("multi").title == "最终版"
    assert store.list_sessions()[0].title == "最终版"


def test_empty_name_clears_title_to_session_id(tmp_path: Path) -> None:
    """pi 允许用空名清空标题，此时回退 sessionId。"""
    root = tmp_path / "sessions"
    _write_session(root, "cleared", cwd=str(tmp_path), messages=40, names=["先起个名", "  "])
    store = SessionStore(root)
    assert store.get("cleared").title == "cleared"
    assert store.list_sessions()[0].title == "cleared"


def test_session_without_rename_keeps_session_id(tmp_path: Path) -> None:
    """无 session_info 时标题仍是 sessionId，且不退化为空串。"""
    root = tmp_path / "sessions"
    _write_session(root, "plain", cwd=str(tmp_path), messages=30)
    store = SessionStore(root)
    assert store.get("plain").title == "plain"
    assert store.list_sessions()[0].title == "plain"


def test_head_session_info_still_works_for_short_session(tmp_path: Path) -> None:
    """短会话（改名落在前 20 行内）也必须取到，且不被尾部逻辑覆盖坏。"""
    root = tmp_path / "sessions"
    _write_session(root, "short", cwd=str(tmp_path), messages=1, names=["短会话名"])
    store = SessionStore(root)
    assert store.get("short").title == "短会话名"


def test_trash_files_still_excluded_with_tail_reader(tmp_path: Path) -> None:
    """尾部读取不得把 _trash 里的文件带回列表。"""
    root = tmp_path / "sessions"
    _write_session(root, "alive", cwd=str(tmp_path), messages=30, names=["在用的"])
    _write_session(root / "_trash", "gone", cwd=str(tmp_path), messages=30, names=["删掉的"])
    store = SessionStore(root)
    assert [item.session_id for item in store.list_sessions()] == ["alive"]
