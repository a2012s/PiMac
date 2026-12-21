"""第一批/第二批工作流能力回归：崩溃收尾、模型/思考选择、steer、变更操作、
检查点回退、Plan 模式、收件箱、worktree 并行工作区。"""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from conftest import messages_of, run_git
from picore.app import Engine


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
