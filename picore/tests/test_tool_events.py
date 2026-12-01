"""工具执行事件归一化：pi 的 isError 必须原样透传，不能被 error=null 误判。"""

from __future__ import annotations

from picore.rpc.events import extract_tool_event


def _end(**extra: object) -> dict:
    event = {
        "type": "tool_execution_end",
        "toolCallId": "call-1",
        "toolName": "bash",
        "args": {"command": "cat README.md"},
        "result": {"content": [{"type": "text", "text": "ok"}]},
    }
    event.update(extra)
    return event


def test_end_passes_pi_is_error_false() -> None:
    tool = extract_tool_event(_end(isError=False))
    assert tool is not None
    assert tool["isError"] is False
    assert tool["name"] == "bash"
    assert tool["error"] is None


def test_end_passes_pi_is_error_true() -> None:
    tool = extract_tool_event(_end(isError=True))
    assert tool is not None
    assert tool["isError"] is True


def test_end_without_is_error_falls_back_to_error_presence() -> None:
    ok = extract_tool_event(_end())
    failed = extract_tool_event(_end(error="boom"))
    assert ok is not None and ok["isError"] is False
    assert failed is not None and failed["isError"] is True


def test_start_without_is_error_defaults_false() -> None:
    tool = extract_tool_event(
        {
            "type": "tool_execution_start",
            "toolCallId": "call-2",
            "toolName": "bash",
            "args": {"command": "ls"},
        }
    )
    assert tool is not None
    assert tool["isError"] is False
