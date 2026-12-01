"""_trash 回收站：容量可见性 + 简易 GC（评审 P3）。

删除会话只做「移入 _trash」，此前既看不到占用、也没有任何回收手段。这里锁定两件事：
1. ``trash_stats()`` 给出 count/bytes/是否超限，UI 能据此提示；
2. ``collect_trash()`` 默认 dry-run（只报告不删），显式 ``dry_run=False`` 才按
   「超龄优先、其次最旧优先」删到阈值内，且**只碰 _trash 一层下的 *.jsonl**。
"""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from picore.sessions import (
    TRASH_DIRNAME,
    TRASH_MAX_AGE_DAYS,
    TRASH_MAX_BYTES,
    TRASH_MAX_ENTRIES,
    SessionStore,
)


class Clock:
    def __init__(self, now: float = 1_700_000_000.0) -> None:
        self.now = now

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


@pytest.fixture()
def clock() -> Clock:
    return Clock()


@pytest.fixture()
def store(tmp_path: Path, clock: Clock) -> SessionStore:
    return SessionStore(tmp_path, clock=clock)


def _trash(store: SessionStore) -> Path:
    path = store.root / TRASH_DIRNAME
    path.mkdir(parents=True, exist_ok=True)
    return path


def _make_trashed(store: SessionStore, name: str, size: int, mtime: float) -> Path:
    path = _trash(store) / f"{name}.jsonl"
    path.write_bytes(b"x" * size)
    os.utime(path, (mtime, mtime))
    return path


# --------------------------------------------------------------------------
# 容量可见性
# --------------------------------------------------------------------------
def test_stats_on_empty_trash(store: SessionStore) -> None:
    stats = store.trash_stats()

    assert stats["count"] == 0
    assert stats["bytes"] == 0
    assert stats["oldestAt"] is None
    assert stats["overLimit"] is False
    assert stats["limits"] == {
        "maxBytes": TRASH_MAX_BYTES,
        "maxEntries": TRASH_MAX_ENTRIES,
        "maxAgeDays": TRASH_MAX_AGE_DAYS,
    }


def test_stats_reports_size_and_span(store: SessionStore, clock: Clock) -> None:
    _make_trashed(store, "old", 100, clock.now - 3600)
    _make_trashed(store, "new", 200, clock.now)

    stats = store.trash_stats()

    assert stats["count"] == 2
    assert stats["bytes"] == 300
    assert stats["overLimit"] is False
    assert stats["oldestAt"] == pytest.approx(clock.now - 3600)
    assert stats["newestAt"] == pytest.approx(clock.now)


def test_stats_flags_over_limit(store: SessionStore) -> None:
    # 条目数超限（超过默认 500 太多，改用极小的真实场景：手动构造 3 个超大文件）
    _make_trashed(store, "a", TRASH_MAX_BYTES, 1_699_999_000.0)
    _make_trashed(store, "b", 1024, 1_699_999_100.0)

    stats = store.trash_stats()
    assert stats["count"] == 2
    assert stats["bytes"] > TRASH_MAX_BYTES
    assert stats["overLimit"] is True


# --------------------------------------------------------------------------
# GC：默认 dry-run
# --------------------------------------------------------------------------
def test_collect_defaults_to_dry_run(store: SessionStore, clock: Clock) -> None:
    old = _make_trashed(store, "old", 100, clock.now - (TRASH_MAX_AGE_DAYS + 1) * 86400)

    result = store.collect_trash()

    assert result["dryRun"] is True
    assert result["removedCount"] == 1
    assert result["freedBytes"] == 100
    assert result["removed"][0]["path"] == str(old)
    assert old.exists()  # dry-run 不落任何删除


def test_collect_deletes_when_explicitly_asked(store: SessionStore, clock: Clock) -> None:
    old = _make_trashed(store, "old", 100, clock.now - (TRASH_MAX_AGE_DAYS + 1) * 86400)
    fresh = _make_trashed(store, "fresh", 100, clock.now)

    result = store.collect_trash(dry_run=False)

    assert result["dryRun"] is False
    assert result["removedCount"] == 1
    assert not old.exists()
    assert fresh.exists()  # 未超龄的保留
    assert result["keptCount"] == 1
    assert result["keptBytes"] == 100
    assert result["stats"]["count"] == 1


def test_collect_keeps_everything_when_under_limits(store: SessionStore, clock: Clock) -> None:
    for index in range(3):
        _make_trashed(store, f"s{index}", 10, clock.now - index * 60)

    result = store.collect_trash(dry_run=False)

    assert result["removedCount"] == 0
    assert result["freedBytes"] == 0
    assert result["keptCount"] == 3


# --------------------------------------------------------------------------
# GC：条目数 / 字节数 / 最旧优先
# --------------------------------------------------------------------------
def test_collect_enforces_entry_cap_oldest_first(store: SessionStore, clock: Clock) -> None:
    paths = [_make_trashed(store, f"s{index}", 10, clock.now - (10 - index) * 60) for index in range(5)]

    result = store.collect_trash(dry_run=False, max_entries=2)

    assert result["removedCount"] == 3
    # 最旧的三个被删，最新的两个留下
    assert [entry["path"] for entry in result["removed"]] == [str(path) for path in paths[:3]]
    assert not any(path.exists() for path in paths[:3])
    assert all(path.exists() for path in paths[3:])


def test_collect_enforces_byte_cap_oldest_first(store: SessionStore, clock: Clock) -> None:
    paths = [_make_trashed(store, f"s{index}", 100, clock.now - (10 - index) * 60) for index in range(4)]

    result = store.collect_trash(dry_run=False, max_bytes=250)

    assert result["keptBytes"] <= 250
    assert result["keptCount"] == 2
    assert [path.exists() for path in paths] == [False, False, True, True]


def test_expired_entries_win_over_cap_selection(store: SessionStore, clock: Clock) -> None:
    """超龄的先删，剩下的再按上限裁剪；两者叠加不重复计。"""
    expired = _make_trashed(store, "expired", 10, clock.now - (TRASH_MAX_AGE_DAYS + 5) * 86400)
    recent = [_make_trashed(store, f"r{index}", 10, clock.now - (5 - index) * 60) for index in range(3)]

    result = store.collect_trash(dry_run=False, max_age_days=TRASH_MAX_AGE_DAYS, max_entries=1)

    assert not expired.exists()
    assert result["removedCount"] == 3  # 1 条超龄 + 2 条超量
    assert result["keptCount"] == 1
    assert recent[-1].exists()
    assert result["freedBytes"] == 30


# --------------------------------------------------------------------------
# GC：边界安全
# --------------------------------------------------------------------------
def test_collect_never_touches_live_sessions(store: SessionStore, clock: Clock) -> None:
    store.ensure_root()
    live = store.root / "live.jsonl"
    live.write_text('{"type":"message"}\n', encoding="utf-8")
    os.utime(live, (clock.now - 10 * 86400, clock.now - 10 * 86400))

    result = store.collect_trash(dry_run=False, max_age_days=1)

    assert live.exists()
    assert result["removedCount"] == 0
    # 活动会话列表不受影响，仍能正常列出
    assert [summary.session_id for summary in store.list_sessions()] == ["live"]


def test_collect_ignores_non_jsonl_in_trash(store: SessionStore, clock: Clock) -> None:
    keep = _trash(store) / "notes.txt"
    keep.write_text("别删我", encoding="utf-8")
    os.utime(keep, (clock.now - 100 * 86400, clock.now - 100 * 86400))

    result = store.collect_trash(dry_run=False, max_age_days=1)

    assert keep.exists()
    assert result["removedCount"] == 0


def test_collect_is_idempotent_on_missing_files(store: SessionStore, clock: Clock) -> None:
    target = _make_trashed(store, "gone", 10, clock.now - 100 * 86400)
    target.unlink()  # 统计与删除之间被并发删掉

    result = store.collect_trash(dry_run=False, max_age_days=1)

    assert result["removedCount"] == 0  # 不抛错，按已消失处理
    assert result["scannedCount"] == 0
