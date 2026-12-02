"""「来自手机的消息」：用户消息由服务端统一广播，各端都能看到谁在说话。

pi 不会把 prompt 文本回推，此前各端只在本地回显自己发的消息，导致手机发起的对话
在 Mac 上整段缺失（GUI 与 CLI 能力对齐的缺口之一）。本文件锁住三件事：

1. ``prompt`` / ``steer`` 都会广播 ``message.user``，且先于 ``turn.started``；
2. 来源按 hello.clientKind / 认证方式判定，非法值收敛为 unknown；
3. 广播面向全部连接——非发起方也能收到，并带着可展示的来源标签。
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
from picore.rpc.supervisor import normalize_origin

Predicate = Callable[[dict[str, Any]], bool]


@pytest.fixture()
def mm_engine(env: dict, monkeypatch: pytest.MonkeyPatch) -> Iterator[Engine]:
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    instance = Engine(Settings.from_env())
    instance.start()
    try:
        yield instance
    finally:
        instance.stop()


@pytest.fixture()
def mm_slow_engine(env: dict, monkeypatch: pytest.MonkeyPatch) -> Iterator[Engine]:
    """delta 间隔 0.5s：steer 必须在 turn 仍在进行时发出，慢速假 pi 给出稳定窗口。"""
    monkeypatch.setenv("FAKE_PI_NO_UI", "1")
    monkeypatch.setenv("FAKE_PI_DELTA_DELAY", "0.5")
    instance = Engine(Settings.from_env())
    instance.start()
    try:
        yield instance
    finally:
        instance.stop()


@pytest.fixture()
def mm_slow_client(mm_slow_engine: Engine) -> Iterator[TestClient]:
    app = create_app(mm_slow_engine, manage_lifecycle=False)
    with TestClient(app) as test_client:
        yield test_client


@pytest.fixture()
def mm_slow_project(mm_slow_client: TestClient, mm_slow_engine: Engine, dirs: dict[str, Path]) -> str:
    headers = {"Authorization": f"Bearer {mm_slow_engine.settings.token}"}
    response = mm_slow_client.post("/api/projects", json={"path": str(dirs["project"])}, headers=headers)
    assert response.status_code == 200, response.text
    return response.json()["project"]["projectId"]


@pytest.fixture()
def mm_client(mm_engine: Engine) -> Iterator[TestClient]:
    app = create_app(mm_engine, manage_lifecycle=False)
    with TestClient(app) as test_client:
        yield test_client


@pytest.fixture()
def mm_headers(mm_engine: Engine) -> dict[str, str]:
    return {"Authorization": f"Bearer {mm_engine.settings.token}"}


@pytest.fixture()
def mm_project(mm_client: TestClient, mm_headers: dict[str, str], dirs: dict[str, Path]) -> str:
    response = mm_client.post("/api/projects", json={"path": str(dirs["project"])}, headers=mm_headers)
    assert response.status_code == 200, response.text
    return response.json()["project"]["projectId"]


def _open_ws(engine: Engine, client: TestClient, client_kind: str) -> Any:
    ws = client.websocket_connect(f"/api/ws?token={engine.settings.token}")
    ws.__enter__()
    ws.send_text(
        json.dumps(
            {
                "type": "hello",
                "id": f"hello-{client_kind}",
                "protocolVersion": PROTOCOL_VERSION,
                "clientKind": client_kind,
            }
        )
    )
    ack = json.loads(ws.receive_text())
    assert ack["type"] == "hello.ack", ack
    return ws


def _drain(ws: Any, predicate: Predicate, *, limit: int = 300) -> list[dict[str, Any]]:
    seen: list[dict[str, Any]] = []
    for _ in range(limit):
        frame = json.loads(ws.receive_text())
        seen.append(frame)
        if predicate(frame):
            return seen
    raise AssertionError(f"未收到期望帧；最近帧：{seen[-3:]}")


def _is_type(name: str) -> Predicate:
    return lambda frame: frame.get("type") == name


# --------------------------------------------------------------------------
# 来源归一化（纯函数）
# --------------------------------------------------------------------------
def test_normalize_origin_accepts_known_values() -> None:
    assert normalize_origin("pwa") == ("pwa", "手机")
    assert normalize_origin("MAC") == ("mac", "本机")
    assert normalize_origin("cli") == ("cli", "终端")


def test_normalize_origin_falls_back_to_unknown() -> None:
    assert normalize_origin(None) == ("unknown", "未知来源")
    assert normalize_origin("telepathy") == ("unknown", "未知来源")
    assert normalize_origin("  ") == ("unknown", "未知来源")


def test_normalize_origin_prefers_client_label() -> None:
    assert normalize_origin("pwa", "iPhone 15") == ("pwa", "iPhone 15")
    # 标签只做展示，长度上限 64
    assert len(normalize_origin("pwa", "x" * 200)[1]) <= 64


# --------------------------------------------------------------------------
# 广播链路
# --------------------------------------------------------------------------
def test_prompt_broadcasts_user_message_before_turn_started(
    mm_engine: Engine, mm_client: TestClient, mm_project: str
) -> None:
    ws = _open_ws(mm_engine, mm_client, "pwa")
    try:
        ws.send_text(json.dumps({"type": "prompt", "id": "p1", "projectId": mm_project, "text": "手机发的指令"}))
        frames = _drain(ws, _is_type("turn.started"))
        types = [frame["type"] for frame in frames]
        assert "message.user" in types, types
        assert types.index("message.user") < types.index("turn.started"), types

        user = next(frame for frame in frames if frame["type"] == "message.user")
        assert user["text"] == "手机发的指令"
        assert user["origin"] == "pwa"
        assert user["originLabel"] == "手机"
        assert user["projectId"] == mm_project
        assert user["messageId"]
        assert user["turnId"]
    finally:
        ws.__exit__(None, None, None)


def test_hello_client_kind_decides_origin(mm_engine: Engine, mm_client: TestClient, mm_project: str) -> None:
    ws = _open_ws(mm_engine, mm_client, "mac")
    try:
        ws.send_text(json.dumps({"type": "prompt", "id": "p2", "projectId": mm_project, "text": "本机发的"}))
        frames = _drain(ws, _is_type("message.user"))
        user = frames[-1]
        assert user["origin"] == "mac"
        assert user["originLabel"] == "本机"
    finally:
        ws.__exit__(None, None, None)


def test_unknown_client_kind_is_tolerated(mm_engine: Engine, mm_client: TestClient, mm_project: str) -> None:
    ws = _open_ws(mm_engine, mm_client, "whatever")
    try:
        ws.send_text(json.dumps({"type": "prompt", "id": "p3", "projectId": mm_project, "text": "来源不明"}))
        frames = _drain(ws, _is_type("message.user"))
        user = frames[-1]
        # 静态 token 只发给本机 Mac 壳：clientKind 不认识也能判定为 mac
        assert user["origin"] == "mac"
        assert user["originLabel"]
    finally:
        ws.__exit__(None, None, None)


def test_paired_device_name_becomes_origin_label(
    mm_engine: Engine, mm_client: TestClient, mm_project: str
) -> None:
    """配对设备的 token 自带设备名：未知 clientKind 也要判成手机，并显示设备名而不是 local。"""
    device, token = mm_engine.devices.register("Pixel 9", "phone")
    assert device.name == "Pixel 9"
    ws = mm_client.websocket_connect(f"/api/ws?token={token}")
    ws.__enter__()
    ws.send_text(
        json.dumps(
            {"type": "hello", "id": "hello-device", "protocolVersion": PROTOCOL_VERSION, "clientKind": "mobile"}
        )
    )
    ack = json.loads(ws.receive_text())
    assert ack["type"] == "hello.ack", ack
    try:
        ws.send_text(json.dumps({"type": "prompt", "id": "p8", "projectId": mm_project, "text": "配对手机发的"}))
        frames = _drain(ws, _is_type("message.user"))
        user = frames[-1]
        assert user["origin"] == "pwa"
        assert user["originLabel"] == "Pixel 9"
    finally:
        ws.__exit__(None, None, None)


def test_broadcast_reaches_the_other_side(mm_engine: Engine, mm_client: TestClient, mm_project: str) -> None:
    """手机发消息，Mac 端要能收到并标注「来自手机」——这正是本次修复的目标。"""
    phone = _open_ws(mm_engine, mm_client, "pwa")
    desktop = _open_ws(mm_engine, mm_client, "mac")
    try:
        phone.send_text(json.dumps({"type": "prompt", "id": "p4", "projectId": mm_project, "text": "手机上说的"}))
        phone_frames = _drain(phone, _is_type("turn.started"))
        desktop_frames = _drain(desktop, _is_type("turn.started"))
        assert any(frame["type"] == "message.user" for frame in phone_frames)
        desktop_user = next(frame for frame in desktop_frames if frame["type"] == "message.user")
        assert desktop_user["text"] == "手机上说的"
        assert desktop_user["origin"] == "pwa"
        assert desktop_user["originLabel"] == "手机"
    finally:
        phone.__exit__(None, None, None)
        desktop.__exit__(None, None, None)


def test_steer_broadcasts_user_message(
    mm_slow_engine: Engine, mm_slow_client: TestClient, mm_slow_project: str
) -> None:
    ws = _open_ws(mm_slow_engine, mm_slow_client, "mac")
    try:
        ws.send_text(json.dumps({"type": "prompt", "id": "p5", "projectId": mm_slow_project, "text": "第一句"}))
        _drain(ws, _is_type("turn.started"))
        ws.send_text(json.dumps({"type": "steer", "id": "p6", "projectId": mm_slow_project, "text": "补充一句"}))
        frames = _drain(ws, lambda frame: frame.get("type") == "result" and frame.get("action") == "steer")
        steer_user = [frame for frame in frames if frame.get("type") == "message.user" and frame.get("steer")]
        assert steer_user, [frame["type"] for frame in frames]
        assert steer_user[0]["text"] == "补充一句"
        assert steer_user[0]["origin"] == "mac"
        assert steer_user[0]["turnId"]
    finally:
        ws.__exit__(None, None, None)


def test_empty_prompt_still_broadcasts(mm_engine: Engine, mm_client: TestClient, mm_project: str) -> None:
    ws = _open_ws(mm_engine, mm_client, "pwa")
    try:
        ws.send_text(json.dumps({"type": "prompt", "id": "p8", "projectId": mm_project, "text": ""}))
        frames = _drain(ws, _is_type("message.user"))
        user = frames[-1]
        assert user["text"] == ""
        assert user["imageCount"] == 0
    finally:
        ws.__exit__(None, None, None)
