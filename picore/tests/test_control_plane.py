"""控制面端到端：get_state / 模型 / 思考等级 / 命名 / 导出 / 统计。

这些能力此前只在 CLI 可用，GUI 完全没有入口（PRD「CLI 有的能力 GUI 不能少」）。
本文件全部跑在 ``fake_pi`` 替身上，验证 WS 协议 → supervisor → pi RPC 这条链路。
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any, Callable, Iterator

import pytest
from fastapi.testclient import TestClient

from picore.api.http import create_app
from picore.app import Engine
from picore.config import PROTOCOL_VERSION, Settings

Predicate = Callable[[dict[str, Any]], bool]


# --------------------------------------------------------------------------
# 夹具
# --------------------------------------------------------------------------
@pytest.fixture()
def cp_engine(env: dict, monkeypatch: pytest.MonkeyPatch) -> Iterator[Engine]:
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    instance = Engine(Settings.from_env())
    instance.start()
    try:
        yield instance
    finally:
        instance.stop()


@pytest.fixture()
def cp_client(cp_engine: Engine) -> Iterator[TestClient]:
    app = create_app(cp_engine, manage_lifecycle=False)
    with TestClient(app) as test_client:
        yield test_client


@pytest.fixture()
def cp_headers(cp_engine: Engine) -> dict[str, str]:
    return {"Authorization": f"Bearer {cp_engine.settings.token}"}


@pytest.fixture()
def cp_project(cp_client: TestClient, cp_headers: dict[str, str], dirs: dict[str, Path]) -> str:
    response = cp_client.post("/api/projects", json={"path": str(dirs["project"])}, headers=cp_headers)
    assert response.status_code == 200, response.text
    return response.json()["project"]["projectId"]


def _ws_url(engine: Engine) -> str:
    return f"/api/ws?token={engine.settings.token}"


def _hello(ws: Any) -> dict[str, Any]:
    ws.send_text(
        json.dumps(
            {
                "type": "hello",
                "id": "hello-cp",
                "protocolVersion": PROTOCOL_VERSION,
                "clientKind": "mac",
            }
        )
    )
    return json.loads(ws.receive_text())


def _drain(ws: Any, predicate: Predicate, *, limit: int = 200) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """读到满足 predicate 的帧为止，同时把途中经过的帧（含广播）一并返回。"""
    seen: list[dict[str, Any]] = []
    for _ in range(limit):
        frame = json.loads(ws.receive_text())
        seen.append(frame)
        if predicate(frame):
            return frame, seen
    raise AssertionError(f"未收到期望帧；最近帧：{seen[-3:]}")


def _call(
    ws: Any, project_id: str, payload: dict[str, Any], predicate: Predicate
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    body = {"projectId": project_id, **payload}
    ws.send_text(json.dumps(body, ensure_ascii=False))
    return _drain(ws, predicate)


def _is_action(action: str) -> Predicate:
    return lambda frame: frame.get("type") == "result" and frame.get("action") == action


def _is_event(msg_type: str) -> Predicate:
    return lambda frame: frame.get("type") == msg_type


def _is_error(frame: dict[str, Any]) -> bool:
    return frame.get("type") == "error"


def _last_event(frames: list[dict[str, Any]], msg_type: str) -> dict[str, Any]:
    matched = [frame for frame in frames if frame.get("type") == msg_type]
    assert matched, f"途中没有 {msg_type} 帧：{[f.get('type') for f in frames]}"
    return matched[-1]


# --------------------------------------------------------------------------
# 1. get_state → session.state
# --------------------------------------------------------------------------
def test_get_state_returns_session_state(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(ws, cp_project, {"type": "get_state", "id": "state-1"}, _is_event("session.state"))

    assert frame["id"] == "state-1"
    assert frame["projectId"] == cp_project
    assert frame["sessionId"]
    assert frame["thinkingLevel"] == "off"
    assert frame["modelId"] == "fake-model"
    assert frame["provider"] == "fake"
    assert frame["isStreaming"] is False
    assert frame["messageCount"] == 0


# --------------------------------------------------------------------------
# 2. get_available_models
# --------------------------------------------------------------------------
def test_get_available_models_returns_list(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(
            ws, cp_project, {"type": "get_available_models", "id": "models-1"}, _is_action("get_available_models")
        )

    models = frame["result"]["models"]
    assert [item["id"] for item in models] == ["fake-model", "fake-model-2"]
    assert frame["result"]["count"] == 2


# --------------------------------------------------------------------------
# 3. set_model / cycle_model
# --------------------------------------------------------------------------
def test_set_model_and_cycle_model(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        switched, seen = _call(
            ws,
            cp_project,
            {"type": "set_model", "id": "set-model-1", "provider": "fake", "modelId": "fake-model-2"},
            _is_action("set_model"),
        )
        assert switched["result"]["data"]["id"] == "fake-model-2"
        # 写操作后必须主动广播一次最新运行态，GUI 才能不轮询地刷新
        assert _last_event(seen, "session.state")["modelId"] == "fake-model-2"

        cycled, seen = _call(ws, cp_project, {"type": "cycle_model", "id": "cycle-1"}, _is_action("cycle_model"))
        assert cycled["result"]["data"]["model"]["id"] == "fake-model"
        assert _last_event(seen, "session.state")["modelId"] == "fake-model"


def test_set_model_rejects_unknown_model(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(
            ws,
            cp_project,
            {"type": "set_model", "id": "set-model-bad", "provider": "fake", "modelId": "nope"},
            lambda item: item.get("type") in {"error", "result"},
        )
    assert frame["type"] == "error"
    assert "unknown model" in frame["error"]["message"]


# --------------------------------------------------------------------------
# 4. 思考等级
# --------------------------------------------------------------------------
def test_set_thinking_level_camel_and_snake_alias(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        # 驼峰别名必须与 snake_case 等价
        frame, seen = _call(
            ws, cp_project, {"type": "setThinkingLevel", "id": "think-1", "level": "xhigh"}, _is_action("set_thinking_level")
        )
        assert frame["result"]["data"]["level"] == "xhigh"
        assert _last_event(seen, "session.state")["thinkingLevel"] == "xhigh"

        cycled, _ = _call(
            ws, cp_project, {"type": "cycle_thinking_level", "id": "think-2"}, _is_action("cycle_thinking_level")
        )
    # xhigh 是最后一档，循环回到 off
    assert cycled["result"]["data"]["level"] == "off"


def test_set_thinking_level_rejects_unknown_level(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(
            ws, cp_project, {"type": "set_thinking_level", "id": "think-bad", "level": "ultra"}, _is_error
        )
    assert frame["error"]["code"] == "BAD_REQUEST"
    assert "ultra" in frame["error"]["message"]


# --------------------------------------------------------------------------
# 5. 会话命名
# --------------------------------------------------------------------------
def test_set_session_name_publishes_rename_event(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        result, seen = _call(
            ws,
            cp_project,
            {"type": "set_session_name", "id": "name-1", "name": "重构 PiMac 控制面"},
            _is_action("set_session_name"),
        )
        assert result["result"]["data"]["name"] == "重构 PiMac 控制面"
        renamed = _last_event(seen, "session.renamed")
        assert renamed["name"] == "重构 PiMac 控制面"
        assert renamed["sessionId"]


@pytest.mark.parametrize("bad_name", ["", "   ", "x" * 201])
def test_set_session_name_rejects_invalid(
    cp_client: TestClient, cp_engine: Engine, cp_project: str, bad_name: str
) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(
            ws, cp_project, {"type": "set_session_name", "id": "name-bad", "name": bad_name}, _is_error
        )
    assert frame["error"]["code"] == "BAD_REQUEST"


# --------------------------------------------------------------------------
# 6. 导出 HTML
# --------------------------------------------------------------------------
def test_export_html_writes_inside_project(
    cp_client: TestClient, cp_engine: Engine, cp_project: str, dirs: dict[str, Path]
) -> None:
    target = dirs["project"] / "exports" / "session.html"
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        result, seen = _call(
            ws, cp_project, {"type": "export_html", "id": "export-1", "path": str(target)}, _is_action("export_html")
        )
        exported = _last_event(seen, "session.exported")

    assert result["result"]["path"] == str(target)
    assert target.exists()
    assert exported["path"] == str(target)


def test_export_html_accepts_null_path(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    """不传 path 时交给 pi 决定，落点必须仍是真实存在的文件。"""
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        result, _ = _call(
            ws, cp_project, {"type": "export_html", "id": "export-2", "path": None}, _is_action("export_html")
        )
    assert Path(result["result"]["path"]).exists()


@pytest.mark.parametrize("escape", ["/tmp/pimac-escape.html", "../escape.html"])
def test_export_html_rejects_path_escape(
    cp_client: TestClient, cp_engine: Engine, cp_project: str, escape: str
) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(
            ws, cp_project, {"type": "export_html", "id": "export-bad", "path": escape}, _is_error
        )
    assert frame["error"]["code"] == "BAD_REQUEST"
    # 绝对路径越界报「项目目录」，相对路径直接判非法
    assert "项目目录" in frame["error"]["message"] or "绝对路径" in frame["error"]["message"]


# --------------------------------------------------------------------------
# 7. 会话统计
# --------------------------------------------------------------------------
def test_get_session_stats(cp_client: TestClient, cp_engine: Engine, cp_project: str) -> None:
    with cp_client.websocket_connect(_ws_url(cp_engine)) as ws:
        _hello(ws)
        frame, _ = _call(ws, cp_project, {"type": "get_session_stats", "id": "stats-1"}, _is_action("get_session_stats"))
    assert frame["result"]["stats"]["sessionId"]


# --------------------------------------------------------------------------
# 8. 只读模式：写命令一律拒绝
# --------------------------------------------------------------------------
@pytest.mark.parametrize(
    "payload",
    [
        {"type": "set_model", "provider": "fake", "modelId": "fake-model"},
        {"type": "cycle_model"},
        {"type": "set_thinking_level", "level": "low"},
        {"type": "cycle_thinking_level"},
        {"type": "set_session_name", "name": "只读"},
        {"type": "export_html"},
    ],
)
def test_readonly_blocks_write_commands(
    env: dict, monkeypatch: pytest.MonkeyPatch, payload: dict[str, Any]
) -> None:
    """``PI_WEB_TOKEN=off`` → 只读：控制面写命令必须被拒，读命令不受影响。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("PI_WEB_TOKEN", "off")
    engine = Engine(Settings.from_env())
    engine.start()
    try:
        assert engine.settings.readonly is True
        app = create_app(engine, manage_lifecycle=False)
        with TestClient(app) as client:
            # 只读模式下连项目登记都被拒，说明拦截发生在副作用之前
            created = client.post(
                "/api/projects",
                json={"path": str(env["project"])},
                headers={"Authorization": f"Bearer {engine.settings.token}"},
            )
            assert created.status_code == 403
            assert created.json()["error"]["code"] == "READ_ONLY_MODE"
            with client.websocket_connect(_ws_url(engine)) as ws:
                _hello(ws)
                frame, _ = _call(ws, "readonly-project", {"id": "ro-1", **payload}, _is_error)
        assert frame["error"]["code"] == "READ_ONLY_MODE"
    finally:
        engine.stop()
