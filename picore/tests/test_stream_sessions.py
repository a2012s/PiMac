"""流式合批与 seq 补发（PRD §7.3.3）+ 会话 .jsonl 扫描与 _trash（§7.2）。"""

from __future__ import annotations

import json
import threading
import time
from pathlib import Path

import pytest

from picore.audit import AuditLog
from picore.config import Settings
from picore.errors import ErrorCode, PimacError
from picore.permissions import PermissionCenter
from picore.rpc.supervisor import STATE_BUSY, ProjectRuntime, TurnState
from picore.sessions import SessionStore
from picore.stream import StreamAggregator
from picore.workspace import Project


# --------------------------------------------------------------------------
# 流式合批
# --------------------------------------------------------------------------
def _deltas(
    aggregator: StreamAggregator,
    text: str,
    *,
    project: str = "p1",
    turn: str = "t1",
    message: str = "m1",
    use_tick: bool = False,
) -> list[dict]:
    """逐字符喂入，返回产出的全部 stream.delta 消息（按 seq 顺序）。"""
    emitted: list[dict] = []
    for char in text:
        if use_tick:
            aggregator.feed(project, turn, message, char)
            emitted.extend(aggregator.tick())
        else:
            emitted.extend(aggregator.feed(project, turn, message, char))
    emitted.extend(aggregator.flush(project_id=project, turn_id=turn))
    return emitted


def test_aggregator_batches_by_char_threshold() -> None:
    aggregator = StreamAggregator(interval_ms=10_000, max_chars=20)
    deltas = _deltas(aggregator, "x" * 55)
    sizes = [len(item["text"]) for item in deltas]
    assert sizes[:2] == [20, 20]
    assert sum(sizes) == 55
    assert all(item["type"] == "stream.delta" for item in deltas)


def test_aggregator_seq_is_monotonic_per_message() -> None:
    aggregator = StreamAggregator(interval_ms=0, max_chars=5)
    deltas = _deltas(aggregator, "abcdefghijkl")
    seqs = [item["seq"] for item in deltas]
    assert seqs == sorted(seqs)
    assert len(set(seqs)) == len(seqs)
    assert aggregator.last_seq("p1", "t1", "m1") == seqs[-1]


def test_aggregator_time_threshold() -> None:
    aggregator = StreamAggregator(interval_ms=10, max_chars=9999)
    assert aggregator.feed("p1", "t1", "m1", "hello") == []  # 时间未到、字数未到
    time.sleep(0.02)
    emitted = aggregator.tick()
    assert emitted and emitted[0]["text"] == "hello"


def test_aggregator_flush_forces_tail() -> None:
    aggregator = StreamAggregator(interval_ms=10_000, max_chars=9999)
    aggregator.feed("p1", "t1", "m1", "tail")
    assert aggregator.pending_messages()
    flushed = aggregator.flush(project_id="p1")
    assert len(flushed) == 1
    assert flushed[0]["text"] == "tail"
    assert not aggregator.pending_messages()


def test_aggregator_resend_from_last_seq() -> None:
    aggregator = StreamAggregator(interval_ms=0, max_chars=4)
    deltas = _deltas(aggregator, "abcdefghijkl")
    assert len(deltas) >= 2
    first_seq = deltas[0]["seq"]
    resent = aggregator.resend("p1", "t1", "m1", first_seq)
    assert resent["type"] == "stream.resend"
    assert resent["fromSeq"] == first_seq
    texts = [item["text"] for item in resent["deltas"]]
    assert all(item["seq"] > first_seq for item in resent["deltas"])
    assert "".join(texts) == "".join(item["text"] for item in deltas[1:])


def test_aggregator_resend_unknown_turn_is_empty() -> None:
    aggregator = StreamAggregator()
    resent = aggregator.resend("nope", "nope", "nope", 0)
    assert resent["deltas"] == []


def test_aggregator_resend_for_last_seqs() -> None:
    aggregator = StreamAggregator(interval_ms=0, max_chars=4)
    _deltas(aggregator, "abcdefgh", message="m1")
    _deltas(aggregator, "12345678", message="m2")
    results = aggregator.resend_for_last_seqs("p1", "t1", {"m1": 0, "m2": 2})
    assert len(results) == 2
    mapping = {item["messageId"]: item for item in results}
    assert "".join(part["text"] for part in mapping["m1"]["deltas"]) == "abcdefgh"
    assert all(part["seq"] > 2 for part in mapping["m2"]["deltas"])


def test_aggregator_resend_only_fills_gap() -> None:
    """补发语义：只补 lastSeq 之后的缺口，不从 lastSeq 重放；同 seq 由客户端幂等覆盖。"""
    aggregator = StreamAggregator(interval_ms=0, max_chars=4)
    deltas = _deltas(aggregator, "abcdefghijkl")
    assert len(deltas) >= 3
    last_seq = deltas[1]["seq"]
    resent = aggregator.resend("p1", "t1", "m1", last_seq)
    seqs = [item["seq"] for item in resent["deltas"]]
    # 缺陷回归：修复前从 lastSeq 开始重放（seq >= lastSeq），客户端拼接后出现重复文本
    assert last_seq not in seqs
    assert seqs == list(range(last_seq + 1, deltas[-1]["seq"] + 1))
    # fromSeq 回显客户端已连续到手的最大 seq，补发内容一律严格大于它
    assert resent["fromSeq"] == last_seq
    assert resent["truncated"] is False


def test_aggregator_resend_marks_truncated_when_ring_lost_prefix() -> None:
    """ring 淘汰过缺口之前的片段时必须置 truncated，让客户端知道开头补不回来。"""
    aggregator = StreamAggregator(interval_ms=0, max_chars=4, ring_size=2)
    _deltas(aggregator, "abcdefghijkl")
    resent = aggregator.resend("p1", "t1", "m1", 0)
    assert resent["truncated"] is True
    assert resent["deltas"]


def test_aggregator_reset() -> None:
    aggregator = StreamAggregator(interval_ms=10_000)
    aggregator.feed("p1", "t1", "m1", "abc")
    aggregator.reset("p1")
    assert not aggregator.pending_messages()
    assert aggregator.last_seq("p1", "t1", "m1") == 0


# --------------------------------------------------------------------------
# 会话
# --------------------------------------------------------------------------
def _write_session(root: Path, name: str, *, cwd: str, messages: int = 2) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    path = root / name
    lines = []
    for index in range(messages):
        lines.append(
            json.dumps(
                {
                    "type": "message",
                    "role": "user" if index % 2 == 0 else "assistant",
                    "content": f"第 {index} 条消息",
                    "cwd": cwd,
                    "timestamp": 1_700_000_000 + index,
                },
                ensure_ascii=False,
            )
        )
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return path


def test_session_list_and_get(tmp_path: Path) -> None:
    root = tmp_path / "sessions"
    _write_session(root, "alpha.jsonl", cwd=str(tmp_path))
    _write_session(root, "beta.jsonl", cwd=str(tmp_path), messages=4)
    (root / "_trash").mkdir()
    _write_session(root / "_trash", "gone.jsonl", cwd=str(tmp_path))

    store = SessionStore(root)
    sessions = store.list_sessions()
    names = {item.session_id for item in sessions}
    assert names == {"alpha", "beta"}  # _trash 内不出现
    summary = store.get("alpha")
    assert summary is not None
    assert summary.message_count == 2
    assert summary.path.endswith("alpha.jsonl")
    payload = summary.to_dict()
    assert payload["sessionId"] == "alpha"


def test_session_list_nested_project_layout(tmp_path: Path) -> None:
    """真实 pi 0.7x 的布局：sessions/<cwd-slug>/<session>.jsonl。

    列表、按 id 读取转录、删除都必须能穿透项目子目录；_trash 仍然不可见。
    """
    root = tmp_path / "sessions"
    project = root / "--Users-gugu-demo--"
    _write_session(project, "alpha.jsonl", cwd="/Users/gugu/demo", messages=4)
    _write_session(root, "beta.jsonl", cwd=str(tmp_path))
    _write_session(project / "_trash", "gone.jsonl", cwd="/Users/gugu/demo")

    store = SessionStore(root)
    sessions = store.list_sessions()
    assert {item.session_id for item in sessions} == {"alpha", "beta"}

    summary = store.get("alpha")
    assert summary is not None
    assert summary.message_count == 4
    assert summary.path.startswith(str(project.resolve()))

    transcript = store.read_transcript("alpha")
    assert transcript["count"] == 4
    assert transcript["messages"][0]["content"].startswith("第 0 条")

    result = store.delete("alpha")
    assert result["trashed"] is True
    assert not (project / "alpha.jsonl").exists()
    assert list((root / "_trash").glob("alpha*.jsonl"))
    assert [item["path"] for item in store.trash_entries()]


def test_session_list_keyword(tmp_path: Path) -> None:
    root = tmp_path / "sessions"
    _write_session(root, "alpha.jsonl", cwd=str(tmp_path))
    _write_session(root, "beta.jsonl", cwd=str(tmp_path))
    store = SessionStore(root)
    assert [item.session_id for item in store.list_sessions(keyword="alp")] == ["alpha"]


def test_session_delete_moves_to_trash(tmp_path: Path) -> None:
    root = tmp_path / "sessions"
    _write_session(root, "alpha.jsonl", cwd=str(tmp_path))
    store = SessionStore(root)
    result = store.delete("alpha")
    assert result["trashed"] is True
    assert not (root / "alpha.jsonl").exists()
    trashed = list((root / "_trash").glob("alpha*.jsonl"))
    assert len(trashed) == 1
    assert store.get("alpha") is None
    assert store.trash_entries()


def test_session_delete_refuses_open_session(tmp_path: Path) -> None:
    root = tmp_path / "sessions"
    _write_session(root, "alpha.jsonl", cwd=str(tmp_path))
    store = SessionStore(root, open_session_getter=lambda: {"alpha"})
    with pytest.raises(PimacError) as excinfo:
        store.delete("alpha")
    assert excinfo.value.code is ErrorCode.SESSION_FILE_LOCKED
    assert (root / "alpha.jsonl").exists()


def test_session_missing(tmp_path: Path) -> None:
    store = SessionStore(tmp_path / "sessions")
    assert store.get("nope") is None
    with pytest.raises(PimacError) as excinfo:
        store.delete("nope")
    assert excinfo.value.code is ErrorCode.SESSION_NOT_FOUND


def test_session_path_escape_blocked(tmp_path: Path) -> None:
    root = tmp_path / "sessions"
    root.mkdir(parents=True)
    store = SessionStore(root)
    for bad in ("../escape", "../../etc/passwd", "sub/dir", ""):
        with pytest.raises(PimacError) as excinfo:
            store.session_path(bad)
        assert excinfo.value.code is ErrorCode.PATH_ESCAPE


def test_session_path_rejects_symlink_escape(tmp_path: Path) -> None:
    """合法 ID 也能逃出 root：root 内若有指向外部文件的软链，路径校验必须拦住。

    只校验 ID 字符集是不够的——``<root>/evil.jsonl`` 若是软链，resolve 之后就
    落到 root 外面，后续读写/搬家都会作用在项目根之外的真实文件上。
    """
    root = tmp_path / "sessions"
    root.mkdir(parents=True)
    outside = tmp_path / "outside-secret.jsonl"
    outside.write_text('{"type":"summary"}\n', encoding="utf-8")
    (root / "evil.jsonl").symlink_to(outside)

    store = SessionStore(root)
    with pytest.raises(PimacError) as excinfo:
        store.session_path("evil")
    assert excinfo.value.code is ErrorCode.PATH_ESCAPE


def test_session_delete_rejects_symlink_escape(tmp_path: Path) -> None:
    """软链逃逸的会话既不能被读到，也不能被"删"（搬进 _trash）。

    缺了 root 归属校验时，``delete("evil")`` 会把 root 外的真实文件搬进
    ``_trash``，等于用一次删除操作破坏项目目录之外的数据。
    """
    root = tmp_path / "sessions"
    root.mkdir(parents=True)
    outside = tmp_path / "outside-secret.jsonl"
    outside.write_text('{"type":"summary"}\n', encoding="utf-8")
    (root / "evil.jsonl").symlink_to(outside)

    store = SessionStore(root)
    with pytest.raises(PimacError) as excinfo:
        store.delete("evil")
    assert excinfo.value.code is ErrorCode.PATH_ESCAPE
    # 外部文件必须原地未动
    assert outside.exists()
    assert outside.read_text(encoding="utf-8") == '{"type":"summary"}\n'
    trash = root / "_trash"
    assert not trash.exists() or not list(trash.glob("evil*"))


def test_transcript_read(tmp_path: Path) -> None:
    root = tmp_path / "sessions"
    _write_session(root, "alpha.jsonl", cwd=str(tmp_path), messages=3)
    store = SessionStore(root)
    transcript = store.read_transcript("alpha")
    assert transcript["count"] == 3
    assert transcript["messages"][0]["role"] == "user"
    assert transcript["sessionId"] == "alpha"


def test_turn_ended_never_published_before_inflight_delta(tmp_path: Path) -> None:
    """回归：ticker 取走尾巴 delta 后，turn.ended 不能抢在它前面广播。

    修复前 ``tick()`` 在 StreamAggregator 锁外调用 ``_publish``：ticker 线程已经
    emit 但还没广播时，pi 读线程可以先 flush + 广播 ``turn.ended``，随后才轮到
    那条 delta。客户端收到「已结束」后又收到流式增量，``isStreaming`` 被重新
    置真，界面永久停在「正在处理」，而服务端状态其实已是 ready。
    """
    now = [0.0]
    aggregator = StreamAggregator(interval_ms=10, max_chars=9999, clock=lambda: now[0])
    published: list[dict] = []
    published_lock = threading.Lock()
    delta_publishing = threading.Event()
    release_delta = threading.Event()

    def publish(message: dict) -> None:
        with published_lock:
            published.append(message)
        if message.get("type") == "stream.delta":
            delta_publishing.set()
            # 模拟广播队列被卡住：若 tick 的「取增量 + 广播」不是原子段，
            # 另一线程就会在这段时间里把 turn.ended 先广播出去。
            release_delta.wait(2.0)

    project = Project(project_id="p1", name="demo", path=tmp_path)
    runtime = ProjectRuntime(
        project,
        settings=Settings(base_dir=tmp_path),
        audit=AuditLog(None),
        stream=aggregator,
        permissions=PermissionCenter(),
        publish=publish,
    )
    runtime.turn = TurnState(turn_id="t1", message_id="m1", started_at=0.0)
    runtime.state = STATE_BUSY

    # 留一段 pending（时钟未推进，feed 不会立即产出），再推进时钟让 tick 冲出去
    aggregator.feed("p1", "t1", "m1", "tail")
    now[0] = 1.0

    ticker = threading.Thread(target=runtime.tick)
    ticker.start()
    assert delta_publishing.wait(2.0), "tick 应当产出一条 stream.delta"

    finisher = threading.Thread(target=lambda: runtime._finish_turn(reason="settled"))
    finisher.start()
    time.sleep(0.15)
    with published_lock:
        types_while_delta_blocked = [item.get("type") for item in published]
    assert "turn.ended" not in types_while_delta_blocked, (
        "turn.ended 不得早于仍在广播中的 stream.delta"
        "（客户端会因此永久停在「正在处理」）"
    )

    release_delta.set()
    ticker.join(2.0)
    finisher.join(2.0)
    with published_lock:
        types = [item.get("type") for item in published]
    assert types == ["stream.delta", "turn.ended"]
