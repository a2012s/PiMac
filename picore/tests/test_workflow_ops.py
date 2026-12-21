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

    restored = client.post(
        "/api/checkpoints/restore",
        json={"projectId": project_id, "checkpointId": "cp-1"},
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
    assert {"permissions", "crashed", "busy", "count"} <= set(payload)
