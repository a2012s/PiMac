"""pi 事件 → PiMac 语义对象的归一化。

pi 的事件字段在不同版本间存在差异，这里统一做**宽松解析**（缺字段不炸），
把上层（supervisor / ws）与具体的 pi 字段名解耦。
"""

from __future__ import annotations

from typing import Any, Mapping

DELTA_KIND_MAP = {
    "text_delta": "text",
    "text": "text",
    "thinking_delta": "thinking",
    "thinking": "thinking",
    "reasoning": "thinking",
    "tool_delta": "tool",
    "tool": "tool",
}

UI_KINDS = {"select", "confirm", "input", "editor"}


def _message_id(event: Mapping[str, Any]) -> str:
    message = event.get("message")
    if isinstance(message, Mapping):
        for key in ("id", "messageId"):
            if message.get(key):
                return str(message[key])
    for key in ("messageId", "message_id", "id"):
        if event.get(key):
            return str(event[key])
    return "message-unknown"


def extract_delta(event: Mapping[str, Any]) -> dict[str, Any] | None:
    """返回 ``{"messageId", "text", "kind"}`` 或 None（非增量事件）。"""
    delta = event.get("delta")
    text: str | None = None
    kind = "text"
    if isinstance(delta, str):
        text = delta
    elif isinstance(delta, Mapping):
        delta_type = str(delta.get("type", ""))
        kind = DELTA_KIND_MAP.get(delta_type, str(delta.get("kind", "text")))
        raw_text = delta.get("text") or delta.get("content") or delta.get("delta")
        if isinstance(raw_text, str):
            text = raw_text
    if text is None:
        for key in ("text", "content"):
            value = event.get(key)
            if isinstance(value, str):
                text = value
                break
    if text is None:
        return None
    return {"messageId": _message_id(event), "text": text, "kind": kind}


def extract_tool_event(event: Mapping[str, Any]) -> dict[str, Any] | None:
    """归一化 tool_execution_start/update/end。"""
    msg_type = str(event.get("type", ""))
    if not msg_type.startswith("tool_execution"):
        return None
    tool_call = event.get("toolCall") if isinstance(event.get("toolCall"), Mapping) else {}
    args = event.get("args") or event.get("arguments") or tool_call.get("arguments") or {}
    if not isinstance(args, Mapping):
        args = {"raw": args}
    return {
        "phase": msg_type.replace("tool_execution_", ""),
        "toolCallId": str(event.get("toolCallId") or event.get("tool_call_id") or tool_call.get("id") or ""),
        "name": str(event.get("name") or event.get("toolName") or tool_call.get("name") or ""),
        "args": dict(args),
        "result": event.get("result"),
        "error": event.get("error"),
    }


def extract_command(args: Mapping[str, Any]) -> str | None:
    """从工具参数里取 shell 命令原文（用于 FR-403 翻译）。"""
    for key in ("command", "cmd", "script", "shellCommand"):
        value = args.get(key)
        if isinstance(value, str) and value.strip():
            return value
        if isinstance(value, list) and value and all(isinstance(item, str) for item in value):
            return " ".join(value)
    return None


def _normalize_options(raw: Any) -> list[dict[str, Any]]:
    options: list[dict[str, Any]] = []
    if isinstance(raw, list):
        for item in raw:
            if isinstance(item, str):
                options.append({"value": item, "label": item})
            elif isinstance(item, Mapping):
                value = item.get("value", item.get("label", ""))
                label = item.get("label", value)
                option = {"value": str(value), "label": str(label)}
                if item.get("description"):
                    option["description"] = str(item["description"])
                options.append(option)
    return options


def normalize_ui_request(event: Mapping[str, Any]) -> dict[str, Any] | None:
    """把 ``extension_ui_request`` 归一化成四种 payload 之一。"""
    if str(event.get("type", "")) != "extension_ui_request":
        return None
    kind = str(event.get("method") or event.get("kind") or event.get("uiType") or "").lower()
    if kind == "permission" or kind == "":
        # 老版本把权限确认或选择统一叫 permission，按有无 options 推断
        kind = "select" if event.get("options") else "confirm"
    if kind not in UI_KINDS:
        return None
    title = str(event.get("title") or event.get("prompt") or event.get("message") or "扩展请求确认")
    permission_id = str(event.get("permissionId") or event.get("permission_id") or event.get("id") or "")
    payload: dict[str, Any]
    if kind == "select":
        options = _normalize_options(event.get("options"))
        if not options:
            return None
        payload = {
            "kind": "select",
            "title": title,
            "options": options,
            "defaultIndex": int(event.get("defaultIndex") or 0),
        }
    elif kind == "confirm":
        payload = {"kind": "confirm", "title": title, "default": bool(event.get("default", False))}
        if event.get("message"):
            payload["message"] = str(event["message"])
    elif kind == "input":
        payload = {
            "kind": "input",
            "title": title,
            "placeholder": str(event.get("placeholder") or ""),
            "secret": bool(event.get("secret", False)),
        }
        if event.get("default"):
            payload["default"] = str(event["default"])
    else:
        payload = {
            "kind": "editor",
            "title": title,
            "initialText": str(event.get("initialText") or event.get("text") or ""),
            "language": str(event.get("language") or "plaintext"),
        }
    return {
        "permissionId": permission_id,
        "kind": kind,
        "payload": payload,
        "raw": dict(event),
    }


def normalize_event(event: Mapping[str, Any]) -> dict[str, Any]:
    """对外广播的通用事件体（保留原始 pi 字段以便调试）。"""
    return {
        "type": "event",
        "event": str(event.get("type", "unknown")),
        "payload": dict(event),
    }
