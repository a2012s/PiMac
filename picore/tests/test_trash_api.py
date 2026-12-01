"""HTTP 层的 _trash 容量与回收接口（评审 P3）。

- ``GET /api/sessions-trash``：原有 ``items`` 不变，追加 ``stats``；
- ``POST /api/sessions-trash/collect``：默认 dryRun=True，只报告不删；显式 False 才删。

安全约束同时验证：只读模式（``PI_WEB_TOKEN=off``）下回收请求被拒。
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Iterator

import pytest
from fastapi.testclient import TestClient

from picore.api.http import create_app
from picore.app import Engine
from picore.config import Settings
from picore.sessions import TRASH_DIRNAME, TRASH_MAX_AGE_DAYS


@pytest.fixture()
def api(engine: Engine) -> Iterator[TestClient]:
    app = create_app(engine, manage_lifecycle=False)
    with TestClient(app) as test_client:
        yield test_client


def _seed(engine: Engine, name: str, size: int, mtime: float) -> Path:
    trash = engine.settings.effective_sessions_root / TRASH_DIRNAME
    trash.mkdir(parents=True, exist_ok=True)
    path = trash / f"{name}.jsonl"
    path.write_bytes(b"x" * size)
    os.utime(path, (mtime, mtime))
    return path


def test_trash_endpoint_exposes_stats(
    api: TestClient, engine: Engine, auth_headers: dict[str, str]
) -> None:
    _seed(engine, "a", 128, engine.sessions._clock() - 60)  # noqa: SLF001 - 只读取时钟

    response = api.get("/api/sessions-trash", headers=auth_headers)

    assert response.status_code == 200
    payload = response.json()
    assert len(payload["items"]) == 1
    assert payload["stats"]["count"] == 1
    assert payload["stats"]["bytes"] == 128
    assert payload["stats"]["overLimit"] is False
    assert payload["stats"]["limits"]["maxAgeDays"] == TRASH_MAX_AGE_DAYS


def test_collect_endpoint_defaults_to_dry_run(
    api: TestClient, engine: Engine, auth_headers: dict[str, str]
) -> None:
    path = _seed(engine, "old", 64, engine.sessions._clock() - 100 * 86400)  # noqa: SLF001

    response = api.post("/api/sessions-trash/collect", json={}, headers=auth_headers)

    assert response.status_code == 200
    payload = response.json()
    assert payload["dryRun"] is True
    assert payload["removedCount"] == 1
    assert path.exists()


def test_collect_endpoint_deletes_on_explicit_request(
    api: TestClient, engine: Engine, auth_headers: dict[str, str]
) -> None:
    old = _seed(engine, "old", 64, engine.sessions._clock() - 100 * 86400)  # noqa: SLF001
    fresh = _seed(engine, "fresh", 64, engine.sessions._clock())  # noqa: SLF001

    response = api.post(
        "/api/sessions-trash/collect",
        json={"dryRun": False, "maxAgeDays": 1},
        headers=auth_headers,
    )

    assert response.status_code == 200
    payload = response.json()
    assert payload["dryRun"] is False
    assert payload["removedCount"] == 1
    assert not old.exists()
    assert fresh.exists()
    assert payload["stats"]["count"] == 1


def test_collect_endpoint_validates_body(
    api: TestClient, auth_headers: dict[str, str]
) -> None:
    response = api.post(
        "/api/sessions-trash/collect",
        json={"dryRun": False, "maxAgeDays": -1},
        headers=auth_headers,
    )
    # 项目把 pydantic 校验失败统一映射为 400（见 create_app 的异常处理）
    assert response.status_code == 400


def test_collect_endpoint_rejects_readonly_mode(
    env: dict[str, Path], monkeypatch: pytest.MonkeyPatch, auth_headers: dict[str, str]
) -> None:
    monkeypatch.setenv("PI_WEB_TOKEN", "off")
    readonly_engine = Engine(Settings.from_env())
    readonly_engine.start()
    try:
        app = create_app(readonly_engine, manage_lifecycle=False)
        with TestClient(app) as client:
            response = client.post(
                "/api/sessions-trash/collect",
                json={"dryRun": False},
                headers=auth_headers,
            )
        assert response.status_code in {403, 401, 409}
    finally:
        readonly_engine.stop()


def test_collect_endpoint_requires_auth(api: TestClient) -> None:
    response = api.post("/api/sessions-trash/collect", json={})
    assert response.status_code in {401, 403}
