"""usage 提取与累计：token 消耗 / 缓存 / 成本的口径。

这两条是「把 pi 原生 footer 搬到界面上」的数据源，字段名与 pi 的
``message.usage`` 强耦合，所以用真实抓到的报文钉住，避免改名后静默变成 0。
"""

from __future__ import annotations

from picore.rpc import events

#: 真实 pi 0.74（百炼 qwen3.8-flash）message_end 里的 message 片段
PI_MESSAGE_END = {
    "type": "message_end",
    "message": {
        "role": "assistant",
        "api": "openai-completions",
        "provider": "bailian",
        "model": "qwen3.8-flash",
        "usage": {
            "input": 618,
            "output": 16,
            "cacheRead": 8192,
            "cacheWrite": 0,
            "totalTokens": 8826,
            "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0},
        },
        "stopReason": "stop",
        "timestamp": 1796140_000_000,
    },
}


def test_extract_usage_reads_pi_message_usage() -> None:
    usage = events.extract_usage(PI_MESSAGE_END)
    assert usage is not None
    assert usage["model"] == "qwen3.8-flash"
    assert usage["provider"] == "bailian"
    assert usage["stopReason"] == "stop"
    assert usage["usage"]["input"] == 618
    assert usage["usage"]["output"] == 16
    assert usage["usage"]["cacheRead"] == 8192
    assert usage["usage"]["totalTokens"] == 8826
    assert usage["usage"]["cost"]["total"] == 0


def test_extract_usage_ignores_non_assistant_and_missing_usage() -> None:
    user_end = {"type": "message_end", "message": {"role": "user", "content": []}}
    assert events.extract_usage(user_end) is None
    assert events.extract_usage({"type": "message_update"}) is None
    no_usage = {"type": "message_end", "message": {"role": "assistant", "model": "x"}}
    assert events.extract_usage(no_usage) is None


def test_extract_usage_tolerates_garbage_numbers() -> None:
    """provider 偶尔给字符串或 None：不允许因此把整轮统计炸掉。"""
    event = {
        "type": "message_end",
        "message": {
            "role": "assistant",
            "usage": {"input": "618", "output": None, "cacheRead": "x", "cost": "n/a"},
        },
    }
    usage = events.extract_usage(event)
    assert usage is not None
    assert usage["usage"]["input"] == 618
    assert usage["usage"]["output"] == 0
    assert usage["usage"]["cacheRead"] == 0
    assert usage["usage"]["cost"]["total"] == 0


def test_sum_usage_accumulates_only_assistant_messages() -> None:
    messages = [
        {"role": "user", "content": [{"type": "text", "text": "hi"}]},
        {"role": "assistant", "usage": {"input": 100, "output": 10, "cacheRead": 20, "cacheWrite": 0,
                                        "totalTokens": 130, "cost": {"total": 0.5}}},
        {"role": "assistant", "usage": {"input": 50, "output": 5, "cacheRead": 0, "cacheWrite": 7,
                                        "totalTokens": 62, "cost": {"total": 0.25}}},
    ]
    totals = events.sum_usage(messages)
    assert totals["input"] == 150
    assert totals["output"] == 15
    assert totals["cacheRead"] == 20
    assert totals["cacheWrite"] == 7
    assert totals["totalTokens"] == 192
    assert totals["cost"] == 0.75
    assert totals["requests"] == 2


def test_sum_usage_on_empty_or_bad_input() -> None:
    empty = events.sum_usage(None)
    assert empty["requests"] == 0 and empty["totalTokens"] == 0
    bad = events.sum_usage([{"role": "assistant", "usage": "oops"}, "nope", 42])
    assert bad["requests"] == 0
