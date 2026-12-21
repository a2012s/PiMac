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
    #: 收到的帧类型，失败时打出来，便于区分"没发"和"晚到"
    seen: list[str] = []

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
            seen.append(str(msg_type))
            if msg_type == "error":
                pytest.fail(f"收到协议错误：{message}")
            if msg_type == "turn.started":
                continue
            if msg_type == "stream.delta":
                deltas.append(message)
                continue
            if msg_type == "result" and message.get("action") == "prompt":
                result = message
            elif msg_type == "turn.ended":
                ended = message
            else:
                continue
            # result 与 turn.ended 的先后取决于两条投递通道的调度：回执走当前连接直写，
            # 事件走广播队列。fake_pi 近乎瞬时完成时两者会交叉（CI 的慢 CPU 上就曾把
            # result 排到 turn.ended 之后）。协议只保证 result 是对 prompt 的应答，不保证
            # 先后顺序，所以两个分支都必须走同一条退出判断：只让 turn.ended 分支检查
            # result、result 分支不检查 ended，一旦顺序是 turn.ended → result，先到的
            # 那帧赋完值就 continue 过去，等 result 到时又没人 break，只能一路卡到
            # receive_text() 的 30s 超时。
            if result is not None and ended is not None:
                break

    assert result is not None, f"未收到 prompt 的 result 回执（已收到帧：{seen}）"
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


# --------------------------------------------------------------------------
# 4. 配对换来的 device token 必须与 HTTP 认证同口径地通过 WS 认证
# --------------------------------------------------------------------------
def test_ws_accepts_registered_device_token(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
) -> None:
    """缺陷回归：手机用配对换来的 device token 建 WS 必须成功握手。

    修复前 /api/ws 只认静态 token，device token 会在握手期被 close(4401)，
    浏览器侧表现为 `Connection closed before receiving a handshake response`。
    """
    device, device_token = e2e_engine.devices.register(name="PiMac PWA", kind="phone")
    assert device_token

    # HTTP 侧口径：device token 可访问受保护接口
    status = e2e_client.get("/api/status", headers={"Authorization": f"Bearer {device_token}"})
    assert status.status_code == 200, status.text

    # WS 侧口径：同一 token 必须能完成 hello → hello.ack
    with e2e_client.websocket_connect(f"/api/ws?token={device_token}") as ws:
        ack = _hello(ws)
        assert ack["type"] == "hello.ack"
        assert ack["mode"] in {"full", "readonly"}

    # 静态 token 仍然有效（不因放开 device token 而回归）
    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        assert _hello(ws)["type"] == "hello.ack"

    # 伪造 token 必须被拒，且错误码可判别
    with e2e_client.websocket_connect("/api/ws?token=not-a-real-token") as ws:
        message = json.loads(ws.receive_text())
        assert message["type"] == "error"
        assert message["error"]["code"] == "AUTH_BAD_TOKEN"


def test_ws_accepts_device_token_in_readonly_mode(env: dict, monkeypatch: pytest.MonkeyPatch) -> None:
    """只读模式下 device token 同样要能连上（只读是能力限制，不是认证限制）。"""
    monkeypatch.setenv("PI_WEB_TOKEN", "off")
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    settings = Settings.from_env()
    assert settings.readonly is True
    engine = Engine(settings)
    engine.start()
    try:
        app = create_app(engine, manage_lifecycle=False)
        _device, device_token = engine.devices.register(name="PiMac PWA", kind="phone")
        with TestClient(app) as client:
            with client.websocket_connect(f"/api/ws?token={device_token}") as ws:
                ack = _hello(ws)
                assert ack["type"] == "hello.ack"
                assert ack["mode"] == "readonly"
    finally:
        engine.stop()


# --------------------------------------------------------------------------
# 5. 同一 permissionId 只投递一次 ui.request
# --------------------------------------------------------------------------
def test_ui_request_delivered_once_per_permission(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
    dirs: dict,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """缺陷回归：on_open 与 deliver 曾经各发一次 ui.request，客户端只能靠去重兜住。"""
    monkeypatch.delenv("FAKE_PI_NO_UI", raising=False)
    project_id = _open_project(e2e_client, e2e_headers, dirs["project"])
    counts: dict[str, int] = {}
    resolved: list[dict[str, Any]] = []
    ended: dict[str, Any] | None = None
    answered = False

    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        assert _hello(ws)["type"] == "hello.ack"
        _send(ws, {"type": "prompt", "id": "prompt-3", "projectId": project_id, "text": "跑一下 ls"})
        deadline = time.time() + WS_TIMEOUT
        while time.time() < deadline:
            message = json.loads(ws.receive_text())
            msg_type = message.get("type")
            if msg_type == "error":
                pytest.fail(f"收到协议错误：{message}")
            if msg_type == "ui.request":
                counts[message["permissionId"]] = counts.get(message["permissionId"], 0) + 1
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
            if msg_type == "ui.resolved":
                resolved.append(message)
                continue
            if msg_type == "turn.ended":
                ended = message
                break

    assert counts, "未收到 ui.request"
    assert all(count == 1 for count in counts.values()), f"permission 被重复投递：{counts}"
    assert ended is not None and ended["status"] == "done"


# --------------------------------------------------------------------------
# 6. 手机端真实配对链路（new → claim → approve → status）换来的 device token
# --------------------------------------------------------------------------
def test_ws_accepts_device_token_from_pairing_flow(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
) -> None:
    """缺陷回归：整条配对链路下发的 device token 必须能建 WS 并收到 hello.ack。

    与 ``test_ws_accepts_registered_device_token`` 的区别：这里不直接调
    ``devices.register()``，而是走手机端真实经历的四个 HTTP 接口，覆盖
    「approve 落盘 → DeviceRegistry 内存索引 → authenticate_ws 解析 query.token」
    这一段真实数据流；缺陷正是这段同步断掉后 device token 在握手期被拒。

    ``/api/pair/*`` 只接受本机直连（``PAIR_NOT_LOCAL``），而默认 ``TestClient``
    的 client host 是 ``testclient``，所以这里显式把来源地址设成本机回环。
    """
    with TestClient(e2e_client.app, client=("127.0.0.1", 51234)) as e2e_client:
        _assert_pairing_device_token_reaches_ws(e2e_client, e2e_engine, e2e_headers)


def _assert_pairing_device_token_reaches_ws(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
) -> None:
    created = e2e_client.post("/api/pair/new", json={}, headers=e2e_headers)
    assert created.status_code == 200, created.text
    code = created.json()["code"]

    claimed = e2e_client.post(
        "/api/pair/claim",
        json={"code": code, "deviceName": "PiMac PWA", "deviceKind": "phone"},
    )
    assert claimed.status_code == 200, claimed.text
    pairing_id = claimed.json()["pairingId"]
    verify_code = claimed.json()["verifyCode"]
    assert len(verify_code) == 4

    approved = e2e_client.post(
        "/api/pair/approve",
        json={"pairingId": pairing_id, "verifyCode": verify_code},
        headers=e2e_headers,
    )
    assert approved.status_code == 200, approved.text
    device_id = approved.json()["deviceId"]

    status = e2e_client.get(f"/api/pair/status/{pairing_id}")
    assert status.status_code == 200, status.text
    body = status.json()
    assert body["state"] == "consumed"
    device_token = body.get("token") or ""
    # device token 形态：32 字节 url-safe ⇒ 43 字符
    assert len(device_token) == 43, body
    assert body.get("deviceId") == device_id

    # 明文 token 只下发一次，绝不落盘
    assert device_token not in json.dumps(e2e_engine.state.data, ensure_ascii=False)
    # 第二次取 status 不得再给 token
    assert "token" not in e2e_client.get(f"/api/pair/status/{pairing_id}").json()

    # 设备确实进了注册表（Mac 端设备列表可见）
    listed = e2e_client.get("/api/devices", headers=e2e_headers).json()
    assert device_id in {item["deviceId"] for item in listed["items"]}

    # HTTP 与 WS 同口径：同一个 device token 都要能认证
    http_status = e2e_client.get("/api/status", headers={"Authorization": f"Bearer {device_token}"})
    assert http_status.status_code == 200, http_status.text
    with e2e_client.websocket_connect(f"/api/ws?token={device_token}") as ws:
        ack = _hello(ws, hello_id="hello-paired")
        assert ack["type"] == "hello.ack", ack
        assert ack["protocolVersion"] == PROTOCOL_VERSION


# --------------------------------------------------------------------------
# 7. 同一 permissionId 的重复事件不得二次投递（真实广播通道）
# --------------------------------------------------------------------------
def test_duplicate_permission_event_is_delivered_once(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
    dirs: dict,
) -> None:
    """缺陷回归：``pi`` 对同一 permissionId 会重复推 ``extension_ui_request``。

    旧实现每条事件都 ``permissions.open()`` + 广播一次，手机端会挂两张同样的审批卡；
    第二次作答必然撞 ``UI_REQUEST_CLOSED``。修好后重复事件在服务端就地丢弃。
    """
    project_id = _open_project(e2e_client, e2e_headers, dirs["project"])
    runtime = e2e_engine.supervisor.find(project_id)
    assert runtime is not None
    duplicate_event = {
        "type": "extension_ui_request",
        "permissionId": "perm-dup-0001",
        "method": "confirm",
        "title": "是否允许删除 dist/ ？",
    }
    counts: dict[str, int] = {}
    resolved: list[dict[str, Any]] = []
    ended: dict[str, Any] | None = None
    answered = False

    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        assert _hello(ws)["type"] == "hello.ack"
        # 同一 permissionId 连推两次（模拟 on_open 与 deliver 双路径）
        runtime._open_permission(duplicate_event)
        runtime._open_permission(dict(duplicate_event))
        # 用一次 prompt 当收尾哨兵：turn.ended 之前的帧全部读完
        _send(ws, {"type": "prompt", "id": "prompt-dup", "projectId": project_id, "text": "跑一下 ls"})
        deadline = time.time() + WS_TIMEOUT
        while time.time() < deadline:
            message = json.loads(ws.receive_text())
            msg_type = message.get("type")
            if msg_type == "error":
                pytest.fail(f"收到协议错误：{message}")
            if msg_type == "ui.request":
                counts[message["permissionId"]] = counts.get(message["permissionId"], 0) + 1
                if message["permissionId"] == "perm-dup-0001" and not answered:
                    answered = True
                    _send(
                        ws,
                        {
                            "type": "ui.response",
                            "id": "ui-dup-1",
                            "projectId": project_id,
                            "permissionId": message["permissionId"],
                            "answer": _answer_for(message),
                        },
                    )
                continue
            if msg_type == "ui.resolved":
                resolved.append(message)
                continue
            if msg_type == "turn.ended":
                ended = message
                break

    assert counts.get("perm-dup-0001") == 1, f"同一 permissionId 被投递 {counts.get('perm-dup-0001')} 次"
    assert all(count == 1 for count in counts.values()), f"permission 被重复投递：{counts}"
    assert [item["permissionId"] for item in resolved].count("perm-dup-0001") <= 1
    assert ended is not None and ended["status"] == "done"
    # ui.resolved 与 turn.ended 的投递顺序不保证（都走同一广播队列），因此按"收到即校验"断言，
    # 不把它当成本用例的前置条件；它保证了就一定会带上 answered 状态与对应用户操作 id。
    for item in resolved:
        assert item["status"] == "answered"
        assert item["permissionId"] in counts


# --------------------------------------------------------------------------
# 9. error 帧要带上触发它的请求 id（replyTo）
# --------------------------------------------------------------------------
def test_error_frame_carries_reply_to(
    e2e_client: TestClient,
    e2e_engine: Engine,
    e2e_headers: dict[str, str],
) -> None:
    """客户端靠 replyTo 判断「这条错误是哪个请求失败的」。

    没有 replyTo 时，任何一个无关错误（例如另一个项目的 set_plan_mode 失败）都会
    把界面上正在等待确认的乐观开关一起回滚掉。
    """
    with e2e_client.websocket_connect(_ws_url(e2e_engine)) as ws:
        assert _hello(ws)["type"] == "hello.ack"
        _send(
            ws,
            {
                "type": "set_plan_mode",
                "id": "plan-mode-1",
                "projectId": "proj-does-not-exist",
                "planMode": True,
            },
        )
        message = json.loads(ws.receive_text())

    assert message["type"] == "error", message
    assert message["error"]["code"] == "PROJECT_NOT_FOUND"
    assert message.get("replyTo") == "plan-mode-1"
