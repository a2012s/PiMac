"""只读路径不得拉起 pi：``current_session_id`` 的副作用回归。

历史缺陷：``current_session_id → _ensure_session_id → state_snapshot → ensure_started``
意味着「看一眼会话 ID」也会 spawn 一个 pi 进程。HTTP 端点遍历 ``runtimes()`` 做匹配时，
点一次「重命名会话」就会把注册表里所有尚未启动的 pi 全拉起来；缺 ``pi`` 二进制时
每个还要等 20s spawn 超时，异常又被 ``except PimacError: return ""`` 静默吞掉，
一个按钮能卡几分钟。
"""

from __future__ import annotations

from pathlib import Path
from typing import Iterator

import pytest
from fastapi.testclient import TestClient

from picore.api.http import create_app
from picore.app import Engine
from picore.config import Settings


@pytest.fixture()
def ro_engine(env: dict, monkeypatch: pytest.MonkeyPatch) -> Iterator[Engine]:
    instance = Engine(Settings.from_env())
    instance.start()
    try:
        yield instance
    finally:
        instance.stop()


@pytest.fixture()
def ro_client(ro_engine: Engine) -> Iterator[TestClient]:
    app = create_app(ro_engine, manage_lifecycle=False)
    with TestClient(app) as test_client:
        yield test_client


@pytest.fixture()
def ro_headers(ro_engine: Engine) -> dict[str, str]:
    return {"Authorization": f"Bearer {ro_engine.settings.token}"}


def test_current_session_id_never_spawns_pi(ro_engine: Engine, dirs: dict[str, Path]) -> None:
    """两个项目都注册但没跑过 turn：读会话 ID 不能拉起任何 pi。"""
    second = dirs["base"].parent / "project-2"
    second.mkdir(parents=True, exist_ok=True)

    ro_engine.supervisor.register(dirs["project"])
    ro_engine.supervisor.register(second)
    runtimes = ro_engine.supervisor.runtimes()
    assert len(runtimes) == 2

    for runtime in runtimes:
        assert runtime.started is False
        assert runtime.session_id is None

        assert runtime.current_session_id() == ""
        # 关键断言：读一次 ID 不得留下进程，也不得累加 spawn 计数
        assert runtime.started is False
        assert runtime.spawn_count == 0


def test_session_endpoint_miss_does_not_spawn(
    ro_client: TestClient,
    ro_engine: Engine,
    ro_headers: dict[str, str],
    dirs: dict[str, Path],
) -> None:
    """打到一个不存在的会话上：只报「不是当前会话」，不许为此启动 pi。"""
    second = dirs["base"].parent / "project-2"
    second.mkdir(parents=True, exist_ok=True)
    ro_engine.supervisor.register(dirs["project"])
    ro_engine.supervisor.register(second)

    response = ro_client.get("/api/sessions/does-not-exist/stats", headers=ro_headers)
    assert response.status_code == 409, response.text
    assert response.json()["error"]["code"] == "SESSION_FILE_LOCKED"

    for runtime in ro_engine.supervisor.runtimes():
        assert runtime.started is False
        assert runtime.spawn_count == 0
