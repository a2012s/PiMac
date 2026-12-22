"""第一批/第二批工作流能力回归：崩溃收尾、模型/思考选择、steer、变更操作、
检查点回退、Plan 模式、收件箱、worktree 并行工作区。"""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from conftest import TOKEN, messages_of, run_git
from picore.api.http import create_app
from picore.app import Engine
from picore.config import Settings


def _git(cwd: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout


def _init_repo(path: Path) -> None:
    run_git(path, "init", "-q")
    run_git(path, "config", "user.name", "PiMac Test")
    run_git(path, "config", "user.email", "test@example.com")
    (path / "README.md").write_text("hello\n", encoding="utf-8")
    run_git(path, "add", "README.md")
    run_git(path, "commit", "-q", "-m", "init")


def _register(engine: Engine, path: Path):
    project = engine.workspace.register(path)
    runtime = engine.supervisor.register(project.path)
    return project, runtime


# ---------------------------------------------------------------------------
# 崩溃自恢复
# ---------------------------------------------------------------------------
def test_crash_mid_turn_emits_turn_ended_and_clears_busy(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("FAKE_PI_MODE", "exit_mid_turn")
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    _project, runtime = _register(engine, env["project"])

    turn_id = runtime.prompt("第一轮会崩")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))
    ended = next(e for e in events if e.get("type") == "turn.ended" and e.get("turnId") == turn_id)
    assert ended["status"] == "error"
    assert ended["reason"] == "pi-crashed"
    assert ended["error"]["code"] == "PI_CRASHED"
    assert runtime.turn is None
    assert runtime.state == "crashed"
    assert any(e.get("type") == "event" and e.get("event") == "pi.exit" for e in events)

    # 崩溃后下一轮必须能重新拉起 pi 并正常结束（不再 AGENT_BUSY 死锁）
    monkeypatch.setenv("FAKE_PI_MODE", "normal")
    turn2 = runtime.prompt("第二轮恢复")
    assert turn2 != turn_id
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn2 for e in events))
    ended2 = next(e for e in events if e.get("type") == "turn.ended" and e.get("turnId") == turn2)
    assert ended2["status"] == "done"
    assert runtime.turn is None


# ---------------------------------------------------------------------------
# 模型 / 思考选择 / steer / plan mode（fake_pi 已实现对应 RPC）
# ---------------------------------------------------------------------------
def test_model_thinking_and_steer_roundtrip(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.02")
    _project, runtime = _register(engine, env["project"])

    models = runtime.list_models()
    assert [item["id"] for item in models["models"]] == ["fake-model", "fake-model-2"]
    runtime.set_model("fake", "fake-model-2")
    assert runtime.state_snapshot()["modelId"] == "fake-model-2"
    runtime.set_thinking_level("high")
    state = runtime.state_snapshot()
    assert state["thinkingLevel"] == "high"
    assert state["planMode"] is False

    turn_id = runtime.prompt("先跑起来")
    # 等 turn 真正进入 busy 后再 steer
    assert wait_until(lambda: runtime.turn is not None)
    request_id = runtime.steer("顺便看下 README")
    assert request_id
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))
    steers = [e for e in messages_of(events, "message.user") if e.get("steer")]
    assert steers and steers[0]["text"] == "顺便看下 README"


def test_plan_mode_prefixes_prompt_but_not_broadcast(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    _project, runtime = _register(engine, env["project"])
    assert runtime.set_plan_mode(True) == {"planMode": True}
    assert runtime.state_snapshot()["planMode"] is True

    turn_id = runtime.prompt("重构登录模块")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))
    user_messages = messages_of(events, "message.user")
    assert user_messages[-1]["text"] == "重构登录模块"
    raw = json.dumps(runtime.get_messages(), ensure_ascii=False)
    assert "[计划模式]" in raw
    assert runtime.set_plan_mode(False) == {"planMode": False}


def test_plan_mode_survives_restart(
    engine: Engine,
    env: dict[str, Path],
) -> None:
    """Plan 模式开关落盘：重启（新建 Engine）后仍生效。

    回归背景：plan_mode 原来只是 Runtime 实例字段，重启 PiCore 或切项目再切回来就
    静默复位成可写状态——用户以为还在计划模式，下一句 prompt 直接改了工作树。
    """
    project, runtime = _register(engine, env["project"])
    assert runtime.set_plan_mode(True) == {"planMode": True}

    stored = json.loads((env["base"] / "state.json").read_text(encoding="utf-8"))
    assert stored["settings"]["planMode"] == {project.project_id: True}

    # 模拟重启：同一 base_dir 新建一个 Engine，重新登记同一路径
    from picore.config import Settings

    restarted = Engine(Settings.from_env())
    try:
        _project, fresh = _register(restarted, env["project"])
        assert fresh.plan_mode is True
        assert fresh.state_snapshot()["planMode"] is True
        # 项目之间互不串味
        assert restarted.stored_plan_mode("some-other-project") is False
    finally:
        restarted.stop()


def test_plan_mode_violation_reported_when_turn_touches_files(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """计划模式只是个 prompt 前缀，模型想改照样改——所以轮次结束要对一遍工作树。

    回归背景：Plan 模式原先全靠 ``PLAN_MODE_PREFIX`` 这段文本约束，pi 侧没有原生
    只读模式；模型「嘴上答应只出计划、手上照改」时，客户端什么都看不到，用户以为
    工作树没被动过。
    """
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("FAKE_PI_DELTA_COUNT", "200")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.01")
    project_path = env["project"]
    _init_repo(project_path)
    _project, runtime = _register(engine, project_path)
    runtime.set_plan_mode(True)

    turn_id = runtime.prompt("只出计划，别动文件")
    assert wait_until(lambda: runtime.turn is not None)
    # turn 进行中工作树冒出新文件，模拟模型没守住计划模式
    (project_path / "sneaky.py").write_text("print(1)\n", encoding="utf-8")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))

    # 校验跑在锁外（要执行 git），turn.ended 广播之后才落地，等它一下。
    assert wait_until(lambda: any(e.get("event") == "plan.violation" for e in messages_of(events, "event")))
    violated = [e for e in messages_of(events, "event") if e.get("event") == "plan.violation"]
    assert len(violated) == 1, messages_of(events, "event")
    assert violated[0]["turnId"] == turn_id
    payload = violated[0]["payload"]
    assert payload["count"] == 1
    assert payload["paths"] == ["sneaky.py"]


def test_plan_mode_violation_ignores_preexisting_changes(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """基线里已有的脏文件不算本轮违规，否则用户开着计划模式天天被误报。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("FAKE_PI_DELTA_COUNT", "200")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.01")
    project_path = env["project"]
    _init_repo(project_path)
    _project, runtime = _register(engine, project_path)
    (project_path / "leftover.md").write_text("上一轮留下的\n", encoding="utf-8")
    runtime.set_plan_mode(True)

    turn_id = runtime.prompt("只出计划")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))
    # 校验确实跑过（基线被消费），只是没算出增量
    assert wait_until(lambda: runtime._plan_baseline is None)

    assert not [e for e in messages_of(events, "event") if e.get("event") == "plan.violation"]


def test_plan_mode_off_reports_no_violation(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """没开计划模式时改文件是正常行为，不该报违规。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("FAKE_PI_DELTA_COUNT", "200")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.01")
    project_path = env["project"]
    _init_repo(project_path)
    _project, runtime = _register(engine, project_path)

    turn_id = runtime.prompt("把这个模块重写一下")
    assert wait_until(lambda: runtime.turn is not None)
    (project_path / "rewritten.py").write_text("print(2)\n", encoding="utf-8")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))

    assert not [e for e in messages_of(events, "event") if e.get("event") == "plan.violation"]


def test_plan_mode_steer_carries_prefix(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """steer 也必须带 Plan 模式前缀，否则 turn 中途追加的指令会绕过「只出计划」。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    # 拉长 turn，保证 steer 一定落在 busy 期间
    monkeypatch.setenv("FAKE_PI_DELTA_COUNT", "200")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.01")
    _project, runtime = _register(engine, env["project"])
    runtime.set_plan_mode(True)

    turn_id = runtime.prompt("重构登录模块")
    assert wait_until(lambda: runtime.turn is not None)

    sent: list[dict] = []
    original_fire = runtime.rpc.fire

    def spy(payload):
        sent.append(payload)
        return original_fire(payload)

    monkeypatch.setattr(runtime.rpc, "fire", spy)

    runtime.steer("顺便把 README 也改了")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))

    steers = [payload for payload in sent if payload.get("type") == "steer"]
    assert steers, sent
    assert steers[-1]["message"].startswith("[计划模式]")
    assert "顺便把 README 也改了" in steers[-1]["message"]
    # 广播给各端的仍是用户原话，前缀只出现在发给 pi 的载荷里
    assert messages_of(events, "message.user")[-1]["text"] == "顺便把 README 也改了"


def test_plan_mode_off_steer_has_no_prefix(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("FAKE_PI_DELTA_COUNT", "200")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.01")
    _project, runtime = _register(engine, env["project"])

    turn_id = runtime.prompt("随便看看")
    assert wait_until(lambda: runtime.turn is not None)

    sent: list[dict] = []
    original_fire = runtime.rpc.fire

    def spy(payload):
        sent.append(payload)
        return original_fire(payload)

    monkeypatch.setattr(runtime.rpc, "fire", spy)

    runtime.steer("再加一行日志")
    assert wait_until(lambda: any(e.get("type") == "turn.ended" and e.get("turnId") == turn_id for e in events))
    steers = [payload for payload in sent if payload.get("type") == "steer"]
    assert steers and steers[-1]["message"] == "再加一行日志"


# ---------------------------------------------------------------------------
# 变更操作：暂存 / 提交 / 还原
# ---------------------------------------------------------------------------
def test_git_stage_commit_revert(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id

    (project_path / "new.txt").write_text("new\n", encoding="utf-8")
    staged = client.post("/api/git/stage", json={"projectId": project_id}, headers=auth_headers)
    assert staged.status_code == 200, staged.text
    files = {item["path"]: item["status"] for item in staged.json()["files"]}
    assert files.get("new.txt") == "A"

    committed = client.post(
        "/api/git/commit",
        json={"projectId": project_id, "message": "add new.txt"},
        headers=auth_headers,
    )
    assert committed.status_code == 200, committed.text
    assert committed.json()["changes"]["count"] == 0
    assert "add new.txt" in _git(project_path, "log", "--oneline", "-1")

    # 修改已跟踪文件后还原
    (project_path / "README.md").write_text("changed\n", encoding="utf-8")
    reverted = client.post(
        "/api/git/revert",
        json={"projectId": project_id, "path": "README.md"},
        headers=auth_headers,
    )
    assert reverted.status_code == 200, reverted.text
    assert reverted.json()["action"] == "restored"
    assert (project_path / "README.md").read_text(encoding="utf-8") == "hello\n"

    # 未跟踪文件还原 = 删除
    (project_path / "scratch.txt").write_text("tmp\n", encoding="utf-8")
    deleted = client.post(
        "/api/git/revert",
        json={"projectId": project_id, "path": "scratch.txt"},
        headers=auth_headers,
    )
    assert deleted.status_code == 200, deleted.text
    assert deleted.json()["action"] == "deleted-untracked"
    assert not (project_path / "scratch.txt").exists()


def test_git_commit_rejects_empty_message(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    response = client.post(
        "/api/git/commit",
        json={"projectId": project.project_id, "message": "   "},
        headers=auth_headers,
    )
    assert response.status_code == 422 or response.status_code == 400


def test_fs_reveal_rejects_path_escape(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    project, _runtime = _register(engine, env["project"])
    response = client.post(
        "/api/fs/reveal",
        json={"projectId": project.project_id, "path": "../../etc/passwd"},
        headers=auth_headers,
    )
    assert response.status_code in {400, 403, 404}


# ---------------------------------------------------------------------------
# 检查点回退
# ---------------------------------------------------------------------------
def test_checkpoint_create_list_restore(
    engine: Engine,
    events: list[dict],
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id

    (project_path / "README.md").write_text("v1\n", encoding="utf-8")
    (project_path / "extra.txt").write_text("extra\n", encoding="utf-8")
    result = engine.workspace.checkpoint_create(project_id, "cp-1", "第一轮")
    assert result is not None and result["commit"]
    # 检查点不改动真实索引
    assert "extra.txt" in _git(project_path, "status", "--porcelain")

    (project_path / "README.md").write_text("v2\n", encoding="utf-8")
    (project_path / "extra.txt").unlink()
    (project_path / "added.txt").write_text("added\n", encoding="utf-8")
    run_git(project_path, "add", "added.txt")

    listing = client.get("/api/checkpoints", params={"projectId": project_id}, headers=auth_headers)
    assert listing.status_code == 200
    ids = [item["checkpointId"] for item in listing.json()["checkpoints"]]
    assert "cp-1" in ids

    # 工作区不干净时回退会覆盖未提交改动：不带 force 必须被拒，且不动文件
    refused = client.post(
        "/api/checkpoints/restore",
        json={"projectId": project_id, "checkpointId": "cp-1"},
        headers=auth_headers,
    )
    assert refused.status_code == 409, refused.text
    assert refused.json()["error"]["code"] == "GIT_WORKTREE_DIRTY"
    assert (project_path / "README.md").read_text(encoding="utf-8") == "v2\n"

    restored = client.post(
        "/api/checkpoints/restore",
        json={"projectId": project_id, "checkpointId": "cp-1", "force": True},
        headers=auth_headers,
    )
    assert restored.status_code == 200, restored.text
    assert (project_path / "README.md").read_text(encoding="utf-8") == "v1\n"
    assert (project_path / "extra.txt").read_text(encoding="utf-8") == "extra\n"
    assert not (project_path / "added.txt").exists()

    # 钩子广播 checkpoint.created
    engine._checkpoint_for_turn(project_id, "turn-auto", "自动快照")  # noqa: SLF001
    assert any(e.get("event") == "checkpoint.created" for e in messages_of(events, "event"))


def test_checkpoint_restore_unknown_id_returns_404(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    response = client.post(
        "/api/checkpoints/restore",
        json={"projectId": project.project_id, "checkpointId": "missing"},
        headers=auth_headers,
    )
    assert response.status_code == 404


# ---------------------------------------------------------------------------
# worktree 并行工作区 / 收件箱
# ---------------------------------------------------------------------------
def test_worktree_add_registers_project(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)

    response = client.post(
        "/api/git/worktrees",
        json={"projectId": project.project_id, "branch": "feat-parallel"},
        headers=auth_headers,
    )
    assert response.status_code == 200, response.text
    payload = response.json()
    assert payload["branch"] == "feat-parallel"
    assert Path(payload["path"]).is_dir()
    assert payload["project"]["projectId"] != project.project_id
    assert payload["runtime"]["path"] == payload["path"]
    assert len(engine.workspace.list()) == 2


def test_git_commit_paths_excludes_other_staged_files(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """``paths`` 只提交选中路径：暂存区里别的文件不能被一起带走。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id

    (project_path / "README.md").write_text("v2\n", encoding="utf-8")
    (project_path / "other.txt").write_text("other\n", encoding="utf-8")
    # 先把两个文件都暂存（模拟用户点过「暂存全部」）
    staged = client.post("/api/git/stage", json={"projectId": project_id}, headers=auth_headers)
    assert staged.status_code == 200, staged.text

    committed = client.post(
        "/api/git/commit",
        json={"projectId": project_id, "message": "只提交 README", "paths": ["README.md"]},
        headers=auth_headers,
    )
    assert committed.status_code == 200, committed.text
    touched = [line for line in _git(project_path, "show", "--name-only", "--pretty=format:", "HEAD").splitlines() if line]
    assert touched == ["README.md"]
    status = _git(project_path, "status", "--porcelain")
    assert "other.txt" in status
    assert "README.md" not in status


def test_git_commit_paths_without_changes_is_rejected(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """别的文件有改动、``paths`` 指向的路径没改动时必须报错，不能空跑一次提交。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id
    head_before = _git(project_path, "rev-parse", "HEAD").strip()

    (project_path / "dirty.txt").write_text("dirty\n", encoding="utf-8")
    response = client.post(
        "/api/git/commit",
        json={"projectId": project_id, "message": "空提交", "paths": ["README.md"]},
        headers=auth_headers,
    )
    assert response.status_code == 400, response.text
    assert _git(project_path, "rev-parse", "HEAD").strip() == head_before


def test_git_commit_requires_staged_changes(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """不传 ``paths`` 时只提交暂存区：工作区有改动但没暂存也必须报错。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    (project_path / "README.md").write_text("unstaged\n", encoding="utf-8")
    response = client.post(
        "/api/git/commit",
        json={"projectId": project.project_id, "message": "没暂存"},
        headers=auth_headers,
    )
    assert response.status_code == 400, response.text


def test_worktree_add_rejects_path_outside_parent(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """自定义 worktree 路径必须位于项目父目录之下，越界直接拒。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    outside = project_path.parent.parent / "pi-escape-worktree"

    response = client.post(
        "/api/git/worktrees",
        json={"projectId": project.project_id, "branch": "feat-escape", "path": str(outside)},
        headers=auth_headers,
    )
    assert response.status_code in {400, 403}, response.text
    assert not outside.exists()
    assert len(engine.workspace.list()) == 1


def test_worktree_add_accepts_path_under_parent(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """父目录之下的自定义路径必须照常可用（不要把限制做成误伤）。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    inside = project_path.parent / "parallel-inside"

    response = client.post(
        "/api/git/worktrees",
        json={"projectId": project.project_id, "branch": "feat-inside", "path": str(inside)},
        headers=auth_headers,
    )
    assert response.status_code == 200, response.text
    assert Path(response.json()["path"]) == inside.resolve()


def test_inbox_lists_pending_items(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    _project, _runtime = _register(engine, env["project"])
    response = client.get("/api/inbox", headers=auth_headers)
    assert response.status_code == 200
    payload = response.json()
    assert {"permissions", "crashed", "busy", "counts", "count"} <= set(payload)
    # count 只统计需要人动手的项，busy 不计入（分项在 counts 里单独给出）
    assert payload["count"] == payload["counts"]["permissions"] + payload["counts"]["crashed"]
    assert payload["counts"]["busy"] == len(payload["busy"])


def test_restart_runtime_recovers_from_crashed_state(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    events: list[dict],
    env: dict[str, Path],
    wait_until,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """崩溃后要有显式重启入口：把 crashed 收敛回 ready，并从收件箱里清掉。"""
    monkeypatch.setenv("FAKE_PI_MODE", "exit_mid_turn")
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    project, runtime = _register(engine, env["project"])

    runtime.prompt("这一轮会崩")
    assert wait_until(lambda: runtime.state == "crashed")
    inbox = client.get("/api/inbox", headers=auth_headers).json()
    assert [item["projectId"] for item in inbox["crashed"]] == [project.project_id]

    monkeypatch.setenv("FAKE_PI_MODE", "normal")
    response = client.post(
        "/api/runtimes/restart",
        json={"projectId": project.project_id},
        headers=auth_headers,
    )
    assert response.status_code == 200, response.text
    assert response.json()["state"] == "ready"
    assert runtime.state == "ready"
    # 重启后收件箱的崩溃待办必须清空，否则红点会一直挂着
    assert client.get("/api/inbox", headers=auth_headers).json()["crashed"] == []


def test_restart_unknown_project_is_rejected(
    client: TestClient,
    auth_headers: dict[str, str],
) -> None:
    response = client.post(
        "/api/runtimes/restart",
        json={"projectId": "proj-does-not-exist"},
        headers=auth_headers,
    )
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "PROJECT_NOT_FOUND"


def test_restart_audit_records_real_actor(
    engine: Engine,
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """重启的审计要记真实触发方：手机端点重启不该被记成 mac。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    _project, runtime = _register(engine, env["project"])
    runtime.stop(reason="test")
    runtime.restart(reason="restart-by-phone", actor="phone")
    audit_log = (engine.settings.base_dir / "logs" / "audit.log").read_text(encoding="utf-8")
    lines = [line for line in audit_log.splitlines() if "pi.restart" in line]
    assert lines, audit_log
    assert '"actor": "phone"' in lines[-1] or '"actor":"phone"' in lines[-1]


def test_checkpoint_restore_ignores_untracked_files(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """未跟踪文件不会被回退覆盖，就不该算「脏」——否则仓库里有个未跟踪目录
    （本项目自己就有 ``.workbuddy-ai/``）会让回退永久卡在 409。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id

    (project_path / "README.md").write_text("v1\n", encoding="utf-8")
    engine.workspace.checkpoint_create(project_id, "cp-untracked", "带未跟踪目录")
    (project_path / "README.md").write_text("v2\n", encoding="utf-8")
    run_git(project_path, "add", "README.md")
    run_git(project_path, "commit", "-q", "-m", "v2")
    (project_path / "scratch").mkdir()
    (project_path / "scratch" / "notes.md").write_text("临时文件\n", encoding="utf-8")

    response = client.post(
        "/api/checkpoints/restore",
        json={"projectId": project_id, "checkpointId": "cp-untracked"},
        headers=auth_headers,
    )
    assert response.status_code == 200, response.text
    assert (project_path / "README.md").read_text(encoding="utf-8") == "v1\n"
    # 未跟踪文件必须原样保留
    assert (project_path / "scratch" / "notes.md").exists()
    # 而且要如实回给客户端：不报出来，用户会以为工作树已完全回到快照那一刻
    body = response.json()
    assert body["untrackedCount"] == 1
    assert any("scratch" in path for path in body["untracked"])


def test_stop_does_not_broadcast_fake_crash(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """主动 stop 不是崩溃：不该广播 ``turn.ended{status:error}`` 或 ``pi.exit``。

    ``restart()`` 内部就是 ``stop()`` + ``ensure_started()``；如果 stop 期间退出
    回调还看到 ready/busy，会把这次主动停止当成崩溃收尾，两端随后弹出
    「pi 进程意外退出」——重启按钮反而变成了「报一次崩溃」。
    """
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    _project, runtime = _register(engine, env["project"])
    runtime.ensure_started()
    assert runtime.state == "ready"
    events.clear()

    runtime.stop(reason="restart")

    assert runtime.state == "stopped"
    assert [event for event in events if event.get("type") == "turn.ended"] == []
    assert [event for event in events if event.get("event") == "pi.exit"] == []


def test_late_exit_from_previous_process_is_ignored(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """上一代 pi 进程的退出回调迟到时不能把新 runtime 判成崩溃。

    ``PiProcess.stop()`` 只保证自己看到进程退出，读线程的回调可能晚一拍；此时代际
    已经换了新的，回调若不丢弃就会把刚启动的 runtime 打成 ``crashed``。
    """
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    _project, runtime = _register(engine, env["project"])
    runtime.ensure_started()
    runtime.stop(reason="swap")
    runtime.start()
    events.clear()
    stale_generation = runtime._generation - 1  # noqa: SLF001 - 直接模拟迟到的旧回调

    runtime._handle_exit(143, generation=stale_generation)  # noqa: SLF001

    assert runtime.state == "ready"
    assert [event for event in events if event.get("type") == "turn.ended"] == []
    assert [event for event in events if event.get("event") == "pi.exit"] == []

    # 同一代（当前进程）的真退出仍要按崩溃处理，别把保护写成「永不崩溃」
    runtime._handle_exit(1, generation=runtime._generation)  # noqa: SLF001
    assert runtime.state == "crashed"


# ---------------------------------------------------------------------------
# 检查点保留策略：干净跳过 / 保留窗口 / 手动删除
# ---------------------------------------------------------------------------
def test_checkpoint_skipped_when_worktree_clean(
    engine: Engine,
    events: list[dict],
    env: dict[str, Path],
) -> None:
    """工作树干净时不打点：那种 commit 的 tree 与上一轮相同，纯冗余。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    events.clear()

    engine._checkpoint_for_turn(project.project_id, "turn-clean", "干净轮次")  # noqa: SLF001

    assert [e for e in messages_of(events, "event") if e.get("event") == "checkpoint.created"] == []
    assert engine.workspace.checkpoint_list(project.project_id)["checkpoints"] == []

    # 有改动（含未跟踪文件）必须照常打点
    (project_path / "README.md").write_text("dirty\n", encoding="utf-8")
    (project_path / "untracked.txt").write_text("u\n", encoding="utf-8")
    engine._checkpoint_for_turn(project.project_id, "turn-dirty", "脏轮次")  # noqa: SLF001
    ids = [item["checkpointId"] for item in engine.workspace.checkpoint_list(project.project_id)["checkpoints"]]
    assert "turn-dirty" in ids
    assert any(e.get("event") == "checkpoint.created" for e in messages_of(events, "event"))


def test_checkpoint_prune_applies_retention_window(engine: Engine, env: dict[str, Path]) -> None:
    """prune 只保留「最近 N 个 + 每日一个」，且不动工作树与分支历史。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id

    for index in range(6):
        (project_path / "README.md").write_text(f"v{index}\n", encoding="utf-8")
        assert engine.workspace.checkpoint_create(project_id, f"cp-{index}", f"第{index}轮")
    all_ids = {item["checkpointId"] for item in engine.workspace.checkpoint_list(project_id)["checkpoints"]}
    assert all_ids == {f"cp-{i}" for i in range(6)}

    result = engine.workspace.checkpoint_prune(project_id, keep=2, keep_days=0)

    assert result["kept"] == 2
    assert len(result["removed"]) == 4
    remaining = {item["checkpointId"] for item in engine.workspace.checkpoint_list(project_id)["checkpoints"]}
    assert len(remaining) == 2
    assert remaining.isdisjoint(result["removed"])
    assert remaining | set(result["removed"]) == all_ids
    # 工作树内容与 git 历史不受影响
    assert (project_path / "README.md").read_text(encoding="utf-8") == "v5\n"
    assert _git(project_path, "log", "--oneline").count("\n") == 1

    # 同一天只保留最新一个：keep=1 时还剩「最近 1 个 + 当日 1 个」= 2 个
    assert engine.workspace.checkpoint_prune(project_id, keep=1, keep_days=7)["kept"] == 2


def test_checkpoint_prune_non_git_project_is_noop(engine: Engine, env: dict[str, Path]) -> None:
    project, _runtime = _register(engine, env["project"])
    assert engine.workspace.checkpoint_prune(project.project_id) == {
        "projectId": project.project_id,
        "removed": [],
        "kept": 0,
    }


def test_checkpoint_delete_api(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    env: dict[str, Path],
) -> None:
    """用户可手动删除旧检查点（历史只有 list/restore，仓库只能单向膨胀）。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id
    (project_path / "README.md").write_text("v1\n", encoding="utf-8")
    engine.workspace.checkpoint_create(project_id, "cp-del", "待删")

    response = client.delete("/api/checkpoints/cp-del", params={"projectId": project_id}, headers=auth_headers)
    assert response.status_code == 200, response.text
    assert response.json()["deleted"] is True
    assert engine.workspace.checkpoint_list(project_id)["checkpoints"] == []

    # 再删一次 → 404（不是静默成功，避免 UI 误以为删掉了别的东西）
    again = client.delete("/api/checkpoints/cp-del", params={"projectId": project_id}, headers=auth_headers)
    assert again.status_code == 404

    # 非法 ID 直接 400
    bad = client.delete("/api/checkpoints/bad id!", params={"projectId": project_id}, headers=auth_headers)
    assert bad.status_code in {400, 404, 422}


def test_checkpoint_delete_rejected_in_readonly_mode(
    engine: Engine,
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """只读模式下删除检查点必须被服务端拒绝。

    DELETE 是这一批里唯一新增的「破坏 ref」入口，漏掉写闸门就是手机端
    一条请求能把所有回退点删干净，因此单独锁一条。
    """
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    (project_path / "README.md").write_text("v1\n", encoding="utf-8")
    engine.workspace.checkpoint_create(project.project_id, "cp-ro", "只读")

    monkeypatch.setenv("PI_WEB_TOKEN", "off")
    readonly_engine = Engine(Settings.from_env())
    with TestClient(
        create_app(readonly_engine, manage_lifecycle=False), client=("127.0.0.1", 51234)
    ) as client:
        response = client.delete(
            "/api/checkpoints/cp-ro",
            params={"projectId": project.project_id},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )

    assert response.status_code == 403, response.text
    assert response.json()["error"]["code"] == "READ_ONLY_MODE"
    # 请求被拒绝，ref 仍在
    assert engine.workspace.checkpoint_list(project.project_id)["checkpoints"]


# ---------------------------------------------------------------------------
# 检查点跨端同步：删除 / 回退必须广播
# ---------------------------------------------------------------------------
def test_checkpoint_delete_broadcasts_event(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    events: list[dict],
    env: dict[str, Path],
) -> None:
    """删除只走 HTTP 而不广播时，另一台设备的列表会留着点开即 404 的幽灵快照。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id
    (project_path / "README.md").write_text("v1\n", encoding="utf-8")
    engine.workspace.checkpoint_create(project_id, "cp-sync", "跨端删除")

    response = client.delete(
        "/api/checkpoints/cp-sync",
        params={"projectId": project_id},
        headers=auth_headers,
    )
    assert response.status_code == 200, response.text

    deleted = [e for e in messages_of(events, "event") if e.get("event") == "checkpoint.deleted"]
    assert len(deleted) == 1
    assert deleted[0]["projectId"] == project_id
    assert deleted[0]["payload"] == {"checkpointId": "cp-sync"}


def test_checkpoint_restore_broadcasts_event(
    engine: Engine,
    client: TestClient,
    auth_headers: dict[str, str],
    events: list[dict],
    env: dict[str, Path],
) -> None:
    """回退改写的是工作树本体，其他设备必须收到事件才知道改动列表已失效。"""
    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id
    (project_path / "README.md").write_text("v1\n", encoding="utf-8")
    engine.workspace.checkpoint_create(project_id, "cp-restore", "回退点")
    (project_path / "README.md").write_text("v2\n", encoding="utf-8")

    response = client.post(
        "/api/checkpoints/restore",
        json={"projectId": project_id, "checkpointId": "cp-restore", "force": True},
        headers=auth_headers,
    )
    assert response.status_code == 200, response.text
    assert (project_path / "README.md").read_text(encoding="utf-8") == "v1\n"

    restored = [e for e in messages_of(events, "event") if e.get("event") == "checkpoint.restored"]
    assert len(restored) == 1
    assert restored[0]["projectId"] == project_id
    payload = restored[0]["payload"]
    assert payload["checkpointId"] == "cp-restore"
    assert payload["commit"]
    assert payload["removed"] == 0
    # 未跟踪文件不随广播外发路径，但数量要带出去，否则别的端会显示成「完全干净」
    assert payload["untrackedCount"] == 0


def test_housekeeping_prunes_checkpoints_at_most_once_per_day(
    engine: Engine,
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """工作树长期干净的仓库永远走不到「打点后 prune」，靠每日 housekeeping 兜底。"""
    from picore.app import CHECKPOINT_PRUNE_INTERVAL

    project_path = env["project"]
    _init_repo(project_path)
    project, _runtime = _register(engine, project_path)
    project_id = project.project_id
    for index in range(25):
        (project_path / "README.md").write_text(f"v{index}\n", encoding="utf-8")
        assert engine.workspace.checkpoint_create(project_id, f"cp-{index}", f"第{index}轮")
    assert len(engine.workspace.checkpoint_list(project_id)["checkpoints"]) == 25

    calls: list[str] = []
    original = engine.workspace.checkpoint_prune

    def counting_prune(target: str, **kwargs: object) -> dict:
        calls.append(target)
        return original(target, **kwargs)  # type: ignore[arg-type]

    monkeypatch.setattr(engine.workspace, "checkpoint_prune", counting_prune)

    engine._last_checkpoint_prune = float("-inf")  # noqa: SLF001
    engine._housekeeping()  # noqa: SLF001
    assert set(calls) == {project_id}
    # 默认保留窗口（最近 20 个 + 最近 7 天每日一个）落地后不再单调膨胀。
    # 同一天创建的 25 个会留下最近 20 个，外加窗口外的一个「当日代表」，故为 20~21。
    assert 20 <= len(engine.workspace.checkpoint_list(project_id)["checkpoints"]) <= 21

    before = len(calls)
    engine._housekeeping()  # noqa: SLF001 - 同一天再跑一次必须被节流掉
    assert len(calls) == before

    engine._last_checkpoint_prune -= CHECKPOINT_PRUNE_INTERVAL  # noqa: SLF001
    engine._housekeeping()  # noqa: SLF001
    assert len(calls) >= before + 1


# ---------------------------------------------------------------------------
# 模型 / 思考等级跨重启保持（GAP-5）
# ---------------------------------------------------------------------------
def test_session_prefs_persist_to_state_json(
    engine: Engine,
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """选完模型与思考等级必须落 state.json，否则重启后无从重放。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    project, runtime = _register(engine, env["project"])

    runtime.set_model("fake", "fake-model-2")
    runtime.set_thinking_level("high")

    assert engine.stored_session_prefs(project.project_id) == {
        "provider": "fake",
        "modelId": "fake-model-2",
        "thinkingLevel": "high",
    }
    stored = json.loads((env["base"] / "state.json").read_text(encoding="utf-8"))
    assert stored["settings"]["sessionPrefs"][project.project_id]["modelId"] == "fake-model-2"
    # 未登记的项目不该串味
    assert engine.stored_session_prefs("some-other-project") == {}


def test_session_prefs_replayed_after_pi_restart(
    engine: Engine,
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """pi 重启会退回默认模型与 off：PiCore 必须把上次的选择重放回去。

    回归背景：模型与思考等级只存在 pi 进程的会话状态里，进程一重启就是默认值，
    用户看到的是「昨天调的 xhigh 今天变 off」这种静默降级。
    """
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    _project, runtime = _register(engine, env["project"])
    runtime.set_model("fake", "fake-model-2")
    runtime.set_thinking_level("high")
    assert runtime.state_snapshot()["modelId"] == "fake-model-2"

    runtime.stop()
    runtime.start()

    state = runtime.state_snapshot()
    assert state["modelId"] == "fake-model-2"
    assert state["thinkingLevel"] == "high"


def test_session_prefs_replay_ignores_unknown_model(
    engine: Engine,
    env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """历史偏好里的模型已下架时只降级不掉链：启动照常，模型退回 pi 默认。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    project, runtime = _register(engine, env["project"])
    engine._remember_session_prefs(  # noqa: SLF001 - 构造一份过期偏好
        project.project_id,
        {"provider": "fake", "modelId": "removed-model", "thinkingLevel": "high"},
    )

    runtime.stop()
    runtime.start()

    state = runtime.state_snapshot()
    assert state["modelId"] == "fake-model"
    # 思考等级与模型解耦，模型重放失败不该连带丢等级
    assert state["thinkingLevel"] == "high"
