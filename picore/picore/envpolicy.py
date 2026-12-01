"""子进程环境白名单（P0-1：禁止 ``pi`` 子进程全量继承宿主环境）。

## 威胁模型

PiCore 常驻在用户登录会话里，进程环境可能带着 ``AWS_SECRET_ACCESS_KEY``、
``GITHUB_TOKEN``、``*_PROXY`` 里的凭据、各类云厂商 key。``pi`` 子进程是"会把模型
建议变成真实命令执行"的组件，**全量继承**等于把这些凭据无条件交给它。历史实现是
``env = {**os.environ, **self.env}``，白名单只约束"额外注入"、不约束"继承"。

## 规则

1. 从父进程环境里只挑**运行必需且不含凭据**的变量（见 ``PASSTHROUGH_EXACT`` /
   ``PASSTHROUGH_PREFIXES``）；
2. 显式注入（``PiProcess(env=...)`` 的 overrides，如 ``injected_secrets()``）
   **无条件放行**——那是 PiCore 有意给子进程的；
3. 其余一律丢弃，并把丢弃的**键名**（不含值）回报给调用方写日志，便于排查"为什么
   pi 读不到某个变量"。

## 为什么不"清空后只放注入项"

``pi`` 需要 ``PATH`` 找 node、``HOME`` 读配置、``TMPDIR`` 建临时目录、``LANG``
决定 UTF-8，全清会让子进程直接起不来。所以策略是"最小可用系统集 + 显式注入"。
"""

from __future__ import annotations

import os
from typing import Iterable, Mapping

#: 原样透传的系统变量（全部与凭据无关，且缺了会让 pi 起不来或行为异常）
PASSTHROUGH_EXACT: frozenset[str] = frozenset(
    {
        # 进程基本运行条件
        "PATH",
        "HOME",
        "SHELL",
        "USER",
        "LOGNAME",
        "PWD",
        "TMPDIR",
        "TMP",
        "TEMP",
        # 区域与编码：pi 的流式输出必须是 UTF-8
        "LANG",
        "TERM",
        "TERM_PROGRAM",
        # TLS 信任链（企业代理 / 自签根证书场景，值本身不是凭据）
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "REQUESTS_CA_BUNDLE",
        "CURL_CA_BUNDLE",
        "NODE_EXTRA_CA_CERTS",
        # 出网代理：用户用本机代理访问模型 API，缺了会直接连不通
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "NO_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
    }
)

#: 按前缀透传的变量族
#:
#: - ``LC_``：区域细分（``LC_ALL`` / ``LC_CTYPE`` 等）
#: - ``XDG_``：配置与缓存目录（pi 可能把状态放在 XDG 路径下）
#: - ``FAKE_PI_``：**仅影响** ``fake_pi`` 模拟器的行为开关（crash / no_ready /
#:   garbage / hang_turn / flood / exit_mid_turn 等），不含任何凭据；测试里靠
#:   ``monkeypatch.setenv`` 设置，必须透传到子进程才能生效
PASSTHROUGH_PREFIXES: tuple[str, ...] = ("LC_", "XDG_", "FAKE_PI_")

#: 即便命中上面的规则也要强制拦下的名字（防御性兜底，防止将来误扩白名单）
BLOCKED_EXACT: frozenset[str] = frozenset(
    {
        "NODE_OPTIONS",  # 可 --require 任意模块，等于代码注入
        "PYTHONPATH",  # 可劫持 import
        "PYTHONSTARTUP",
        "BASH_ENV",
        "ENV",
        "LD_PRELOAD",
        "DYLD_INSERT_LIBRARIES",
    }
)


def is_passthrough(name: str) -> bool:
    """该键名是否允许从父进程继承到子进程。"""
    if not name or name in BLOCKED_EXACT:
        return False
    if name in PASSTHROUGH_EXACT:
        return True
    return any(name.startswith(prefix) for prefix in PASSTHROUGH_PREFIXES)


def filter_parent_env(base: Mapping[str, str] | None = None) -> tuple[dict[str, str], list[str]]:
    """把父进程环境收敛成白名单子集。

    返回 ``(kept, dropped_names)``：``dropped_names`` 只有键名、没有值，可直接进日志。
    """
    source = dict(os.environ if base is None else base)
    kept: dict[str, str] = {}
    dropped: list[str] = []
    for name, value in source.items():
        if is_passthrough(name):
            kept[name] = value
        else:
            dropped.append(name)
    dropped.sort()
    return kept, dropped


def build_child_env(
    overrides: Mapping[str, str] | None = None,
    *,
    base: Mapping[str, str] | None = None,
) -> tuple[dict[str, str], list[str]]:
    """构造子进程 ``env``：父环境白名单 + 显式注入项。

    ``overrides`` 里的键无条件入选（由 PiCore 主动传入，代表"我们就是要给它的"）。
    """
    kept, dropped = filter_parent_env(base)
    for name, value in dict(overrides or {}).items():
        if name:
            kept[name] = value
            if name in dropped:
                dropped.remove(name)
    return kept, dropped


def describe_dropped(dropped: Iterable[str], limit: int = 20) -> str:
    """把丢弃的键名压成一行日志（截断，且永不含值）。"""
    names = list(dropped)
    head = ",".join(names[:limit])
    if len(names) > limit:
        head = f"{head},...(+{len(names) - limit})"
    return head
