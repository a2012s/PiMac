"""``fake_pi`` 测试替身。

不是真实的 pi，只按 ``pi --mode rpc`` 的 JSONL 协议回放确定性事件，
用于 PiCore 的进程管理 / 流式 / 权限 / 会话测试。生产环境请把 ``PI_BIN``
指向真实 pi 可执行文件。
"""

from __future__ import annotations

from pathlib import Path

FAKE_PI_SCRIPT = Path(__file__).with_name("fake_pi.py")


def fake_pi_path() -> str:
    """返回 fake_pi 脚本的绝对路径（给 ``PI_BIN`` 用）。"""
    return str(FAKE_PI_SCRIPT.resolve())


__all__ = ["FAKE_PI_SCRIPT", "fake_pi_path"]
