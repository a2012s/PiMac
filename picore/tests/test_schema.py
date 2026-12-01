"""Bridge 协议 schema 自检：合法性与运行时消息一致性。

评审修正 B2：``protocol/bridge.schema.json`` 必须是字段级定义，覆盖全部消息族、
统一错误结构、seq/lastSeq 补发语义、版本协商；四种 ui.request payload 都要有
必填/可选字段说明。
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from jsonschema import Draft202012Validator
from jsonschema.exceptions import ValidationError

SCHEMA_PATH = Path(__file__).resolve().parents[2] / "protocol" / "bridge.schema.json"
FOUR_UI_KINDS = {"select", "confirm", "input", "editor"}


@pytest.fixture(scope="module")
def schema() -> dict[str, Any]:
    return json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def validator(schema: dict[str, Any]) -> Draft202012Validator:
    Draft202012Validator.check_schema(schema)
    return Draft202012Validator(schema)


def _base(**overrides: Any) -> dict[str, Any]:
    payload = {"type": "ping", "id": "msg-1", "ts": 1732963200.0}
    payload.update(overrides)
    return payload


def test_schema_meta(schema: dict[str, Any]) -> None:
    assert schema["$schema"].endswith("2020-12/schema")
    assert schema["x-protocol-version"] == "1.0"
    assert schema["x-protocol-major"] == 1
    transport = schema["x-transport"]
    assert {"websocket", "http"} == set(transport if isinstance(transport, list) else [transport])


def test_all_families_are_covered(schema: dict[str, Any]) -> None:
    families = schema["x-message-families"]
    expected = {"handshake", "stream", "turn", "session", "ui", "event", "fs", "cfg", "sys", "pair", "result"}
    assert expected.issubset(set(families))
    listed = {name for names in families.values() for name in names}
    referenced = {item["$ref"].split("/")[-1] for item in schema["oneOf"]}
    assert len(schema["oneOf"]) == len(referenced), "oneOf 里不应有重复引用"
    # 每个 $defs 中的消息体都应出现在 oneOf 中（id / protocolVersion 等基础类型除外）
    primitives = {"id", "protocolVersion", "errorCode", "errorObject", "envelope"}
    payloads = {
        name
        for name in schema["$defs"]
        if name.endswith("Payload")
        or name in {"uiOption", "imageAttachment", "fsEntry", "sessionSummary"}
    }
    message_defs = set(schema["$defs"]) - primitives - payloads
    assert message_defs <= referenced, f"未纳入 oneOf: {message_defs - referenced}"
    assert listed, "消息族清单不能为空"


def test_four_ui_payloads_are_field_level(schema: dict[str, Any]) -> None:
    defs = schema["$defs"]
    assert {"kind", "title", "options"}.issubset(set(defs["selectPayload"]["required"]))
    option_props = defs["uiOption"]["properties"]
    assert "label" in option_props and "value" in option_props
    for kind, name in (
        ("select", "selectPayload"),
        ("confirm", "confirmPayload"),
        ("input", "inputPayload"),
        ("editor", "editorPayload"),
    ):
        assert defs[name]["properties"]["kind"]["const"] == kind
        assert defs[name]["additionalProperties"] is False, "payload 必须字段级收口，不允许自由字段"
    assert "defaultIndex" in defs["selectPayload"]["properties"]
    assert "default" in defs["confirmPayload"]["properties"]
    assert "placeholder" in defs["inputPayload"]["properties"]
    assert "secret" in defs["inputPayload"]["properties"]
    assert "initialText" in defs["editorPayload"]["properties"]
    assert "language" in defs["editorPayload"]["properties"]
    kinds = {item["$ref"].split("/")[-1] for item in defs["uiRequest"]["properties"]["payload"]["oneOf"]}
    assert kinds == {"selectPayload", "confirmPayload", "inputPayload", "editorPayload"}


def test_error_codes_align_with_runtime(schema: dict[str, Any]) -> None:
    from picore.errors import ErrorCode

    declared = set(schema["$defs"]["errorCode"]["enum"])
    runtime = {item.value for item in ErrorCode}
    assert runtime <= declared, f"schema 缺少错误码: {runtime - declared}"
    assert declared <= runtime, f"ErrorCode 缺少错误码: {declared - runtime}"


def test_valid_messages_pass(validator: Draft202012Validator) -> None:
    samples = [
        _base(type="hello", protocolVersion="1.0", clientKind="mac"),
        _base(
            type="hello.ack",
            protocolVersion="1.0",
            serverVersion="0.2.0",
            mode="full",
            capabilities={"session": True, "turn": True, "stream": True, "ui": True},
        ),
        _base(type="ping"),
        _base(type="pong"),
        _base(
            type="error",
            error={"code": "PI_NOT_FOUND", "message": "找不到 pi", "retryable": False},
        ),
        _base(type="prompt", projectId="p1", text="hello", images=[]),
        _base(type="steer", projectId="p1", text="再快一点"),
        _base(type="abort", projectId="p1"),
        _base(type="get_messages", projectId="p1"),
        _base(type="new_session", projectId="p1"),
        _base(type="switch_session", projectId="p1", sessionId="s1"),
        _base(type="compact", projectId="p1"),
        _base(type="stream.delta", projectId="p1", turnId="t1", messageId="m1", seq=3, text="abc", kind="text"),
        _base(
            type="stream.resend",
            projectId="p1",
            turnId="t1",
            messageId="m1",
            fromSeq=2,
            deltas=[{"seq": 3, "text": "abc", "kind": "text"}],
        ),
        _base(type="turn.started", projectId="p1", turnId="t1", sessionId="s1"),
        _base(type="turn.ended", projectId="p1", turnId="t1", status="done"),
        _base(type="session.list", projectId="p1", sessions=[]),
        _base(
            type="session.created",
            projectId="p1",
            sessionId="s1",
            session={
                "sessionId": "s1",
                "path": "/tmp/s1.jsonl",
                "title": "t",
                "createdAt": 1.0,
                "updatedAt": 2.0,
                "size": 10,
                "messageCount": 1,
            },
        ),
        _base(type="session.switched", projectId="p1", sessionId="s1"),
        _base(type="messages.result", projectId="p1", messages=[]),
        _base(type="fs.list.result", projectId="p1", path="", entries=[]),
        _base(
            type="fs.file.result",
            projectId="p1",
            path="README.md",
            mimeType="text/markdown",
            size=128,
        ),
        _base(type="cfg.updated", key="theme", value="dark"),
        _base(
            type="ui.response",
            id="m1",
            permissionId="perm-1",
            projectId="p1",
            value=True,
        ),
        _base(type="pair.approve", pairingId="pair-1", verifyCode="1234"),
        _base(
            type="sys.health",
            ok=True,
            serverVersion="0.2.0",
            mode="full",
            protocolVersion="1.0",
        ),
        _base(type="result", action="prompt", turnId="t1"),
        _base(type="pair.pending", pairingId="pair-1", verifyCode="1234"),
        _base(type="pair.approved", pairingId="pair-1", deviceId="d1"),
    ]
    for message in samples:
        validator.validate(message)


def test_invalid_messages_are_rejected(validator: Draft202012Validator) -> None:
    bad = [
        _base(type="stream.delta", projectId="p1", turnId="t1", messageId="m1", seq=0, text="x", kind="text"),
        _base(type="stream.delta", projectId="p1", turnId="t1", messageId="m1", seq=1, text="x", kind="audio"),
        _base(type="prompt", text="缺少 projectId"),
        _base(type="error", error={"message": "缺少 code"}),
        _base(type="turn.ended", projectId="p1", turnId="t1", status="finished"),
        _base(type="hello", protocolVersion="1.0", clientKind="windows"),
        {"type": "ping"},
    ]
    for message in bad:
        with pytest.raises(ValidationError):
            validator.validate(message)


def test_tool_execution_end_requires_is_error(validator: Draft202012Validator) -> None:
    payload = {
        "toolCallId": "call-1",
        "name": "bash",
        "args": {"command": "cat README.md"},
        "result": {"content": [{"type": "text", "text": "ok"}]},
        "isError": False,
    }
    validator.validate(_base(type="event", projectId="p1", event="tool_execution_end", payload=payload))

    missing = {key: value for key, value in payload.items() if key != "isError"}
    with pytest.raises(ValidationError):
        validator.validate(_base(type="event", projectId="p1", event="tool_execution_end", payload=missing))

    # 其它 tool 阶段不强制 isError，避免把 start/update 误收口
    validator.validate(
        _base(
            type="event",
            projectId="p1",
            event="tool_execution_start",
            payload={"toolCallId": "call-2", "name": "bash", "args": {"command": "ls"}},
        )
    )


def test_ui_request_payload_variants(validator: Draft202012Validator) -> None:
    for kind, payload in (
        ("select", {"kind": "select", "title": "允许执行？", "options": [{"label": "允许", "value": "yes"}], "defaultIndex": 0}),
        ("confirm", {"kind": "confirm", "title": "继续？", "default": False}),
        ("input", {"kind": "input", "title": "补充说明", "placeholder": "…", "secret": False}),
        ("editor", {"kind": "editor", "title": "编辑内容", "initialText": "", "language": "python"}),
    ):
        message = _base(
            type="ui.request",
            projectId="p1",
            permissionId=f"perm-{kind}",
            payload=payload,
            createdAt=1.0,
            deadlineAt=61.0,
        )
        validator.validate(message)
        assert payload["kind"] in FOUR_UI_KINDS
