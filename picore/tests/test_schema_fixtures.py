"""三端共用协议样例（fixtures）的合法性自检。

真源：``protocol/bridge.schema.json``（Draft 2020-12）。
样例：``protocol/fixtures/messages.json``，由 ``scripts/gen-protocol-fixtures.mjs`` 生成，
macos / picore / web 三端测试读**同一份**文件。

本文件守两件事：
1. 每条样例都能通过真源 schema 校验（生成器不能凭空造字段）；
2. 顶层 ``oneOf`` 的每个分支（= 每个协议消息族）都至少有一条样例（不许漏协议族）。
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest
from jsonschema import Draft202012Validator

REPO_ROOT = Path(__file__).resolve().parents[2]
SCHEMA_PATH = REPO_ROOT / "protocol" / "bridge.schema.json"
FIXTURE_PATH = REPO_ROOT / "protocol" / "fixtures" / "messages.json"

UI_PAYLOAD_KINDS = {"select", "confirm", "input", "editor"}


@pytest.fixture(scope="module")
def schema() -> dict[str, Any]:
    return json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def fixtures_doc(schema: dict[str, Any]) -> dict[str, Any]:
    assert FIXTURE_PATH.is_file(), (
        f"缺少 {FIXTURE_PATH.relative_to(REPO_ROOT)}，"
        "请运行 node scripts/gen-protocol-fixtures.mjs 生成"
    )
    return json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))


@pytest.fixture(scope="module")
def fixtures(fixtures_doc: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return fixtures_doc["fixtures"]


@pytest.fixture(scope="module")
def validator(schema: dict[str, Any]) -> Draft202012Validator:
    Draft202012Validator.check_schema(schema)
    return Draft202012Validator(schema)


def _deref(schema: dict[str, Any], node: dict[str, Any]) -> dict[str, Any]:
    """解析 ``$ref``，只支持 schema 内部 ``#/$defs/xxx``。"""
    seen = 0
    current = node
    while isinstance(current, dict) and "$ref" in current:
        name = str(current["$ref"]).split("/")[-1]
        current = schema["$defs"][name]
        seen += 1
        assert seen < 32, f"$ref 疑似循环: {node}"
    return current


def _flatten(schema: dict[str, Any], node: dict[str, Any]) -> tuple[dict[str, Any], list[str]]:
    """摊平 ``allOf``，返回 (properties, required)。消息体 = envelope ∪ 自身。"""
    properties: dict[str, Any] = {}
    required: list[str] = []

    def walk(raw: dict[str, Any]) -> None:
        sub = _deref(schema, raw)
        for part in sub.get("allOf", []) or []:
            walk(part)
        properties.update(sub.get("properties", {}) or {})
        for name in sub.get("required", []) or []:
            if name not in required:
                required.append(name)

    walk(node)
    return properties, required


def _branch_types(schema: dict[str, Any]) -> list[str]:
    """顶层 oneOf 每个分支声明的消息 type（``properties.type.const``）。"""
    types: list[str] = []
    for branch in schema["oneOf"]:
        properties, _ = _flatten(schema, branch)
        const = properties.get("type", {}).get("const")
        assert isinstance(const, str) and const, f"oneOf 分支缺少 type const: {branch}"
        types.append(const)
    return types


def test_fixture_file_declares_schema_source(fixtures_doc: dict[str, Any], schema: dict[str, Any]) -> None:
    assert fixtures_doc["schema"] == "protocol/bridge.schema.json"
    assert fixtures_doc["protocolVersion"] == schema["x-protocol-version"]
    assert fixtures_doc["fixtureCount"] == len(fixtures_doc["fixtures"]), "fixtureCount 与实际条数不一致（文件被手改？）"


def test_every_fixture_is_valid(validator: Draft202012Validator, fixtures: dict[str, dict[str, Any]]) -> None:
    failures: list[str] = []
    for name, message in fixtures.items():
        errors = sorted(validator.iter_errors(message), key=lambda error: list(error.path))
        if errors:
            first = errors[0]
            failures.append(f"{name}: {first.message} (path={'/'.join(map(str, first.path)) or '<root>'})")
    assert not failures, "以下样例未通过 bridge.schema.json 校验：\n" + "\n".join(failures)


def test_every_oneof_branch_has_fixture(schema: dict[str, Any], fixtures: dict[str, dict[str, Any]]) -> None:
    expected = _branch_types(schema)
    assert len(expected) == len(schema["oneOf"]), "oneOf 分支数量与解析结果不一致"
    present = {message["type"] for message in fixtures.values()}
    missing = sorted(set(expected) - present)
    assert not missing, f"oneOf 分支没有对应样例（协议族漏测）: {missing}"


def test_no_fixture_uses_unknown_type(schema: dict[str, Any], fixtures: dict[str, dict[str, Any]]) -> None:
    known = set(_branch_types(schema))
    unknown = sorted({message["type"] for message in fixtures.values()} - known)
    assert not unknown, f"样例使用了 schema 未声明的 type: {unknown}"


def test_ui_request_covers_four_payload_kinds(fixtures: dict[str, dict[str, Any]]) -> None:
    requests = [message for message in fixtures.values() if message["type"] == "ui.request"]
    kinds = {message["payload"]["kind"] for message in requests}
    assert kinds == UI_PAYLOAD_KINDS, f"ui.request 样例未覆盖四种 payload: {sorted(kinds)}"
    assert len(requests) == len(UI_PAYLOAD_KINDS), "ui.request 样例条数与四种 payload 不一致"


def test_each_fixture_has_envelope_type_and_id(fixtures: dict[str, dict[str, Any]]) -> None:
    for name, message in fixtures.items():
        assert isinstance(message.get("type"), str) and message["type"], f"{name} 缺少 type"
        assert isinstance(message.get("id"), str) and message["id"], f"{name} 缺少 envelope.id"


def test_fixture_keys_follow_type_mapping(fixtures: dict[str, dict[str, Any]]) -> None:
    for name, message in fixtures.items():
        assert name == message["type"] or name.startswith(f"{message['type']}/"), (
            f"样例键名 {name} 与消息 type {message['type']} 不对应"
        )
