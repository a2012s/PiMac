"""pi 版本门禁：把 ``PI_VERSION_UNSUPPORTED`` 从"只有枚举、没有抛出点"变成真闸。

背景：``ErrorCode.PI_VERSION_UNSUPPORTED`` 自第一版就存在，协议文档也写了"pi 主版本
不在支持范围 → 503"，但全仓没有一处 raise —— 版本不匹配时照常启动，只在 ``/health``
里显示一个版本号。真实后果是：换到行为不同的 pi（``agent_settled`` 换成
``agent_end`` 那次就是这样发现的）时，故障表现成"对话永远 busy"，排查要翻 RPC 日志。

支持面刻意写得窄而保守：
- 只认 ``X.Y[.Z]``（取自 ``pi --version`` 首行首个版本号）；
- 解析不出 → **放行**并标记 ``unknown``。包装脚本、自编译版、带自定义前缀的
  版本串都很常见，凭一条正则解不出就拒绝启动，误伤面远大于收益；
- ``major == 0`` 要求 ``minor >= 74``（0.74 是本仓唯一实测过的真实 pi 基线；
  更早的版本还没有本仓依赖的 ``--mode rpc`` 事件形态）；
- ``major == 1`` 放行（PRD §11.3 要求支持 1.x）；
- ``major >= 2`` 拒绝：没有实测过的大版本，宁可明确报错让用户降到支持版本。

门禁位置：``Supervisor.start()`` spawn 之前（``ensure_supported``）。放在这里是因为
它是所有起 pi 路径的唯一入口（``POST /projects``、``prompt`` 的惰性启动、重连都走它），
且抛错时 ``last_error`` 会被置成 ``PI_VERSION_UNSUPPORTED``，客户端能拿到结构化原因。
"""

from __future__ import annotations

import re
import subprocess

from .errors import ErrorCode, PimacError

#: 本仓实测基线：pi 0.74（``agent_settled`` → ``agent_end``、``get_state`` 握手等行为都按它写）。
MIN_MINOR_0X = 74
#: 实测过的大版本上限（含）。
MAX_SUPPORTED_MAJOR = 1

_VERSION_RE = re.compile(r"(\d+)\.(\d+)(?:\.(\d+))?")


def parse_version(text: str | None) -> tuple[int, int, int] | None:
    """从版本串里取首个 ``X.Y[.Z]``；取不到返回 ``None``（调用方据此放行）。"""
    if not text:
        return None
    match = _VERSION_RE.search(text)
    if match is None:
        return None
    major, minor, patch = match.groups()
    return int(major), int(minor), int(patch or 0)


def is_supported(text: str | None) -> bool:
    """版本是否在支持范围内。解析不出时返回 ``True``（放行，见模块注释）。"""
    parsed = parse_version(text)
    if parsed is None:
        return True
    major, minor, _ = parsed
    if major > MAX_SUPPORTED_MAJOR:
        return False
    if major == 0 and minor < MIN_MINOR_0X:
        return False
    return True


def requirement() -> str:
    """给用户看的支持范围描述（同时用于错误详情与文档）。"""
    return f"pi >= 0.{MIN_MINOR_0X} 且主版本 <= {MAX_SUPPORTED_MAJOR}"


def executable_prefix(argv: list[str]) -> list[str]:
    """从完整启动 argv 里截出可执行前缀（到第一个 ``-`` 开关之前）。

    ``resolve_pi_argv()`` 返回的是 ``[..., "--mode", "rpc"]``，探版本时要把这截参数
    去掉，否则会变成 ``pi --mode rpc --version``：真实 pi 会先按 rpc 模式起来。
    """
    for index, token in enumerate(argv):
        if token.startswith("-"):
            return argv[:index]
    return list(argv)


def probe_version(argv: list[str], *, timeout: float = 5.0) -> str | None:
    """跑一次 ``<pi> --version`` 拿版本串；跑不起来返回 ``None``（不在这里报错）。"""
    prefix = executable_prefix(argv)
    if not prefix:
        return None
    try:
        completed = subprocess.run(
            [*prefix, "--version"],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if completed.returncode != 0:
        return None
    lines = (completed.stdout or completed.stderr or "").strip().splitlines()
    return lines[0].strip() if lines else None


def ensure_supported(argv: list[str], *, timeout: float = 5.0) -> str | None:
    """spawn 前的门禁：不支持则抛 ``PI_VERSION_UNSUPPORTED``，支持则返回版本串。

    返回 ``None`` 表示探不到版本（例如 pi 不存在）：这种情况交给后续
    ``PI_NOT_FOUND`` / ``PI_SPAWN_FAILED`` 处理，本函数不越权判定。
    """
    version = probe_version(argv, timeout=timeout)
    if version is None or is_supported(version):
        return version
    raise PimacError(
        ErrorCode.PI_VERSION_UNSUPPORTED,
        f"不支持的 pi 版本：{version}（要求 {requirement()}）。",
        details={"version": version, "requirement": requirement()},
    )
