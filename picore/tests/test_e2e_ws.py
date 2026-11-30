"""端到端回归：应用装配 → HTTP 鉴权 / 路径安全 → WS 握手 → prompt 流式 → 轮次结束。

覆盖的缺陷（本次修复）：``create_app`` 里 ``create_ws_router(app.state)`` 与函数
keyword-only 签名 ``create_ws_router(*, app_state)`` 不匹配，``python -m picore``
一启动就抛 ``TypeError``；而原有 pytest 全部通过 ``events`` 夹具直接接管广播出口，
从未真正走过 ``create_app`` + WS 这条启动路径，所以全绿也没暴露崩溃。

这些用例只依赖 ``fake_pi`` 替身，不接触任何真实项目/会话数据。
"""

from __future__ import annotations

import inspect
import json
import time
from typing import Any, Iterator

import pytest
from fastapi.testclient import TestClient

from picore.api.http import create_app
from picore.api.ws import create_ws_router
from picore.app import Engine
from picore.config import PROTOCOL_VERSION, Settings

WS_TIMEOUT = 30.0


# --------------------------------------------------------------------------
# 夹具
# --------------------------------------------------------------------------
@pytest.fixture()
def e2e_engine(env: dict, monkeypatch: pytest.MonkeyPatch) -> Iterator[Engine]:
    """真实启动 Engine；关掉 fake_pi 的权限对话框，专注验证流式链路。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    instance = Engine(Settings.from_env())
    instance.start()
    try:
        yield instance
    finally:
        instance.stop()


@pytest.fixture()
def e2e_client(e2e_engine: Engine) -> Iterator[TestClient]:
    app = create_app(e2e_engine, manage_lifecycle=False)
    with TestClient(app) as test_client:
        yield test_client


@pytest.fixture()
def e2e_headers(e2e_engine: Engine) -> dict[str, str]:
    return {"Authorization": f"Bearer {e2e_engine.settings.token}"}


def _ws_url(engine: Engine) -> str:
    return f"/api/ws?token={engine.settings.token}"


def _route_paths(app: Any) -> set[str]:
    """递归收集路由路径（Starlette 1.x 把 include_router 包成 _IncludedRouter）。"""

    def walk(routes: Any) -> set[str]:
        found: set[str] = set()
        for route in routes or ():
            path = getattr(route, "path", None)
            if path:
                found.add(path)
            inner = getattr(route, "original_router", None)
            if inner is not None:
                found |= walk(getattr(inner, "routes", ()))
            inner_routes = getattr(route, "routes", None)
            if isinstance(inner_routes, (list, tuple)):
                found |= walk(inner_routes)
        return found

    return walk(getattr(app.router, "routes", ()))


def _send(ws: Any, payload: dict[str, Any]) -> None:
    ws.send_text(json.dumps(payload, ensure_ascii=False))


def _hello(ws: Any, *, hello_id: str = "hello-1") -> dict[str, Any]:
    _send(
        ws,
        {
            "type": "hello",
            "id": hello_id,
            "protocolVersion": PROTOCOL_VERSION,
            "clientKind": "mac",
        },
    )
    return json.loads(ws.receive_text())


def _open_project(client: TestClient, headers: dict[str, str], path: Any) -> str:
    """走真实 HTTP 接口登记项目（同时建立 pi 子进程 supervisor）。"""
    response = client.post("/api/projects", json={"path": str(path)}, headers=headers)
    assert response.status_code == 200, response.text
    return response.json()["project"]["projectId"]


def _answer_for(request: dict[str, Any]) -> dict[str, Any]:
    """按对话框类型生成合法的 ui.response 答案。"""
    payload = request.get("payload") or {}
    kind = payload.get("kind")
    if kind == "confirm":
        return {"value": True}
    if kind == "input":
        return {"value": "main"}
    if kind == "editor":
        return {"text": "# 已确认\n"}
    return {"index": payload.get("defaultIndex") or 0}


# --------------------------------------------------------------------------
# 1. 装配回归：app 工厂与 create_ws_router 签名必须一致
# --------------------------------------------------------------------------
def test_create_app_matches_ws_router_signature(env: dict) -> None:
    """回归用例：app.state 必须以关键字 app_state 传给 create_ws_router。"""
    signature = inspect.signature(create_ws_router)
    assert list(signature.parameters) == ["app_state"]
    assert signature.parameters["app_state"].kind is inspect.Parameter.KEYWORD_ONLY

    engine = Engine(Settings.from_env())
    # 修复前此行直接抛 TypeError: create_ws_router() takes 0 positional arguments
    app = create_app(engine, manage_lifecycle=False)
    paths = _route_paths(app)
    assert "/api/ws" in paths
    assert "/api/health" in paths


def test_engine_health_reports_resolved_pi_bin(e2e_engine: Engine) -> None:
    """PI_BIN 指向 .py 脚本时，health 的 piBin / piVersion 必须指向脚本而非解释器。"""
    health = e2e_engine.health()
    assert health["piAvailable"] is True
    assert "fake_pi.py" in health["piBin"]
    assert health["piVersion"] and "fake-pi" in health["piVersion"]


# --------------------------------------------------------------------------
# 2. /api/health 无需 token
# --------------------------------------------------------------------------
def test_health_ok_without_token(e2e_client: TestClient) -> None:
    response = e2e_client.get("/api/health")
    assert response.status_code == 200
    payload = response.json()
    assert payload["status"] == "ok"
    assert payload["protocolVersion"] == PROTOCOL_VERSION
    assert payload["piAvailable"] is True


# --------------------------------------------------------------------------
# 3. 受保护接口无 token → 401
# --------------------------------------------------------------------------
def test_status_without_token_returns_401(e2e_client: TestClient, e2e_headers: dict[str, str]) -> None:
    anonymous = e2e_client.get("/api/status")
    assert anonymous.status_code == 401
    assert anonymous.json()["error"]["code"] == "AUTH_MISSING_TOKEN"

    authorized = e2e_client.get("/api/status", headers=e2e_headers)
    assert authorized.status_code == 200
    assert authorized.json()["status"] == "ok"
    assert authorized.json()["auth"]["readonly"] is False


def test_ws_without_token_is_rejected(e2e_client: TestClient) -> None:
    with e2e_client.websocket_connect("/api/ws") as ws:
        first = json.loads(ws.receive_text())
    assert first["type"] == "error"
    assert first["error"]["code"] == "AUTH_MISSING_TOKEN"


# --------------------------------------------------------------------------
# 4. /api/fs/file 路径穿越 → 403
# --------------------------------------------------------------------------
@pytest.mark.parametrize("escape_path", ["../../etc/passwd", "/etc/passwd"])
def test_fs_file_rejects_escape(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
    dirs: dict,
    escape_path: str,
) -> None:
    project = e2e_engine.workspace.register(dirs["project"])
    response = e2e_client.get(
        "/api/fs/file",
        params={"projectId": project.project_id, "path": escape_path},
        headers=e2e_headers,
    )
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "PATH_ESCAPE"


# --------------------------------------------------------------------------
# 5. WS 握手
# --------------------------------------------------------------------------
def test_ws_hello_returns_hello_ack(e2e_client: TestClient, e2e_engine: Engine) -> None:
    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        ack = _hello(ws)
    assert ack["type"] == "hello.ack"
    assert ack["id"] == "hello-1"
    assert ack["protocolVersion"] == PROTOCOL_VERSION
    assert ack["mode"] == "full"
    assert ack["clientKind"] == "mac"
    assert ack["capabilities"]


def test_ws_rejects_incompatible_protocol(e2e_client: TestClient, e2e_engine: Engine) -> None:
    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        _send(ws, {"type": "hello", "id": "hello-1", "protocolVersion": "9.0"})
        message = json.loads(ws.receive_text())
    assert message["type"] == "error"
    assert message["error"]["code"] == "PROTOCOL_VERSION_UNSUPPORTED"


# --------------------------------------------------------------------------
# 6. prompt → stream.delta 流式 + 轮次结束
# --------------------------------------------------------------------------
def test_prompt_streams_deltas_and_ends_turn(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
    dirs: dict,
) -> None:
    project_id = _open_project(e2e_client, e2e_headers, dirs["project"])
    deltas: list[dict[str, Any]] = []
    result: dict[str, Any] | None = None
    ended: dict[str, Any] | None = None

    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        ack = _hello(ws)
        assert ack["type"] == "hello.ack"

        _send(
            ws,
            {
                "type": "prompt",
                "id": "prompt-1",
                "projectId": project_id,
                "text": "用一句话讲讲这个项目",
            },
        )

        deadline = time.time() + WS_TIMEOUT
        while time.time() < deadline:
            message = json.loads(ws.receive_text())
            msg_type = message.get("type")
            if msg_type == "error":
                pytest.fail(f"收到协议错误：{message}")
            if msg_type == "turn.started":
                continue
            if msg_type == "stream.delta":
                deltas.append(message)
                continue
            if msg_type == "result" and message.get("action") == "prompt":
                result = message
                continue
            if msg_type == "turn.ended":
                ended = message
                break

    assert result is not None, "未收到 prompt 的 result 回执"
    turn_id = result["turnId"]
    assert turn_id

    assert deltas, "未收到任何 stream.delta"
    assert [item["seq"] for item in deltas] == list(range(1, len(deltas) + 1))
    assert all(item["turnId"] == turn_id for item in deltas)
    assert all(item["kind"] for item in deltas)
    assert "".join(item["text"] for item in deltas).strip(), "流式文本为空"

    assert ended is not None, "未收到 turn.ended"
    assert ended["turnId"] == turn_id
    assert ended["status"] == "done"
    assert ended["reason"] == "settled"


def test_ws_ui_request_can_be_answered(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
    dirs: dict,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """带权限对话框的完整回路：ui.request → ui.response → turn.ended。"""
    monkeypatch.delenv("FAKE_PI_NO_UI", raising=False)
    project_id = _open_project(e2e_client, e2e_headers, dirs["project"])
    request: dict[str, Any] | None = None
    ended: dict[str, Any] | None = None
    answered = False

    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        assert _hello(ws)["type"] == "hello.ack"
        _send(
            ws,
            {
                "type": "prompt",
                "id": "prompt-2",
                "projectId": project_id,
                "text": "跑一下 ls",
            },
        )
        deadline = time.time() + WS_TIMEOUT
        while time.time() < deadline:
            message = json.loads(ws.receive_text())
            msg_type = message.get("type")
            if msg_type == "error":
                pytest.fail(f"收到协议错误：{message}")
            if msg_type == "ui.request":
                request = message
                if not answered:
                    answered = True
                    _send(
                        ws,
                        {
                            "type": "ui.response",
                            "id": "ui-1",
                            "projectId": project_id,
                            "permissionId": message["permissionId"],
                            "answer": _answer_for(message),
                        },
                    )
                continue
            if msg_type == "turn.ended":
                ended = message
                break

    assert request is not None, "未收到 ui.request"
    assert request["permissionId"]
    assert request["payload"]
    assert ended is not None, "未收到 turn.ended"
    assert ended["status"] == "done"
