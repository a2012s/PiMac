"""API Key 纯内存存放（评审修正 B8）。

设计约束（一条都不能让步）：

1. **不落盘**：密钥只存在于进程内存，绝不写入 ``state.json``、``cache``、任何日志；
2. **不进日志 / 审计**：审计只记录「谁、对哪个键名、做了什么、结果如何」，
   明文一律不出现（值本身会注册到 ``AuditLog`` 的脱敏表，双保险）；
3. **不出网络**：``GET /api/secrets`` 只返回键名与尾 4 位掩码，永不回明文；
4. **受限键名**：只接受 provider 的 API Key 变量（``ANTHROPIC_API_KEY``、
   ``OPENAI_API_KEY`` 以及 ``ANTHROPIC_*_API_KEY`` / ``OPENAI_*_API_KEY`` 变体），
   避免把任意环境变量变成可注入通道；
5. **受限注入**：子进程只拿到这里放行的键，见 ``rpc/supervisor.py`` 的白名单前缀。

密钥来源是 macOS 客户端的 Keychain：客户端在 WS 连接成功后把 Keychain 里已存的
密钥经 ``PUT /api/secrets`` 推过来，PiCore 只在内存里留一份，重启即失效（重新推送）。
"""

from __future__ import annotations

import re
import threading
import time
from typing import Any, Iterable, Mapping

from .errors import ErrorCode, PimacError

#: 精确放行的键名（provider 主密钥）
ALLOWED_EXACT: frozenset[str] = frozenset({"ANTHROPIC_API_KEY", "OPENAI_API_KEY"})

#: 允许的键名前缀：``ANTHROPIC_xxx_API_KEY`` / ``OPENAI_xxx_API_KEY``
ALLOWED_PREFIXES: tuple[str, ...] = ("ANTHROPIC_", "OPENAI_")

#: 统一后缀
KEY_SUFFIX = "_API_KEY"

#: 键名合法性（大写字母开头，仅大写字母/数字/下划线）
NAME_PATTERN = re.compile(r"^[A-Z][A-Z0-9_]{0,63}$")

#: 单个密钥长度上限（防止把大块内容塞进环境变量）
MAX_VALUE_LENGTH = 4096

#: 掩码保留的尾部位数
MASK_SUFFIX_LENGTH = 4


def is_allowed_name(name: str) -> bool:
    """键名是否落在白名单内。

    规则：必须以 ``_API_KEY`` 结尾，且以 ``ANTHROPIC_`` 或 ``OPENAI_`` 开头。
    ``ANTHROPIC_API_KEY`` / ``OPENAI_API_KEY`` 天然满足，无需单列。
    """
    if not isinstance(name, str):
        return False
    candidate = name.strip()
    if not candidate or not NAME_PATTERN.match(candidate):
        return False
    if candidate in ALLOWED_EXACT:
        return True
    if not candidate.endswith(KEY_SUFFIX):
        return False
    return any(candidate.startswith(prefix) for prefix in ALLOWED_PREFIXES)


def mask_value(value: str) -> str:
    """生成掩码：保留尾 4 位，其余以 ``***`` 概括。"""
    if not value:
        return "***"
    tail = value[-MASK_SUFFIX_LENGTH:] if len(value) >= MASK_SUFFIX_LENGTH else ""
    return f"***{tail}" if tail else "***"


class SecretStore:
    """线程安全的纯内存密钥表。

    ``initial`` 用于把进程环境里已有的 ``*_API_KEY`` 预置进来（便于迁移旧部署），
    不在白名单内的键一律忽略，不做任何提示之外的副作用。
    """

    def __init__(self, initial: Mapping[str, str] | None = None) -> None:
        self._lock = threading.RLock()
        self._values: dict[str, str] = {}
        self._updated_at: dict[str, float] = {}
        if initial:
            for name, value in initial.items():
                if is_allowed_name(name):
                    self._values[name] = value
                    self._updated_at[name] = time.time()

    # ---- 校验 -----------------------------------------------------------
    @staticmethod
    def _normalize_name(name: str) -> str:
        candidate = (name or "").strip()
        if not is_allowed_name(candidate):
            raise PimacError(
                ErrorCode.BAD_REQUEST,
                "只接受 provider 的 API Key 变量名（如 ANTHROPIC_API_KEY / OPENAI_API_KEY）。",
                details={"name": candidate[:64]},
            )
        return candidate

    @staticmethod
    def _normalize_value(value: str) -> str:
        if not isinstance(value, str):
            raise PimacError(ErrorCode.BAD_REQUEST, "密钥内容必须是字符串。")
        candidate = value.strip()
        if not candidate:
            raise PimacError(ErrorCode.BAD_REQUEST, "密钥内容为空，已拒绝。")
        if len(candidate) > MAX_VALUE_LENGTH:
            raise PimacError(
                ErrorCode.BAD_REQUEST,
                "密钥内容过长，已拒绝。",
                details={"maxLength": MAX_VALUE_LENGTH},
            )
        # 拒绝控制字符：避免把换行/转义塞进环境变量或日志格式
        if any(ord(char) < 0x20 or ord(char) == 0x7F for char in candidate):
            raise PimacError(ErrorCode.BAD_REQUEST, "密钥内容包含控制字符，已拒绝。")
        return candidate

    # ---- 读写 -----------------------------------------------------------
    def set(self, name: str, value: str) -> str:
        """写入/覆盖一个密钥，返回规范化后的键名。"""
        key = self._normalize_name(name)
        normalized = self._normalize_value(value)
        with self._lock:
            self._values[key] = normalized
            self._updated_at[key] = time.time()
        return key

    def delete(self, name: str) -> bool:
        """删除密钥；键名非法抛 ``BAD_REQUEST``，不存在返回 ``False``。"""
        key = self._normalize_name(name)
        with self._lock:
            existed = self._values.pop(key, None) is not None
            self._updated_at.pop(key, None)
        return existed

    def clear(self) -> None:
        with self._lock:
            self._values.clear()
            self._updated_at.clear()

    # ---- 查询 -----------------------------------------------------------
    def env(self) -> dict[str, str]:
        """注入子进程用的环境变量副本（已按白名单收窄）。"""
        with self._lock:
            return {key: value for key, value in self._values.items() if is_allowed_name(key)}

    def names(self) -> list[str]:
        with self._lock:
            return sorted(self._values)

    def values(self) -> list[str]:
        """仅用于脱敏表注册；不要用于任何输出。"""
        with self._lock:
            return list(self._values.values())

    def masked_hint(self, name: str) -> str | None:
        with self._lock:
            value = self._values.get(name.strip())
        if value is None:
            return None
        return mask_value(value)

    def snapshot(self) -> list[dict[str, Any]]:
        """对外可见的密钥清单：只有键名、掩码、更新时间，没有明文。"""
        with self._lock:
            items = [
                {
                    "name": key,
                    "masked": mask_value(value),
                    "updatedAt": self._updated_at.get(key),
                }
                for key, value in sorted(self._values.items())
            ]
        return items

    def __len__(self) -> int:
        with self._lock:
            return len(self._values)

    def __contains__(self, name: object) -> bool:
        if not isinstance(name, str):
            return False
        with self._lock:
            return name.strip() in self._values

    def register_redaction(self, audit: Any, name: str) -> None:
        """把某个键的当前值注册到审计脱敏表（值不进日志的第二道保险）。"""
        with self._lock:
            value = self._values.get(name.strip())
        if value:
            audit.add_secret(value)


def collect_from_env(env: Mapping[str, str] | None) -> dict[str, str]:
    """从进程环境里挑出白名单内的 ``*_API_KEY``（老部署平滑迁移用）。"""
    if not env:
        return {}
    picked: dict[str, str] = {}
    for name, value in env.items():
        if value and is_allowed_name(name):
            picked[name] = value
    return picked


def redaction_values(store: SecretStore | None) -> list[str]:
    """给 ``redact()`` 用的值列表；``store`` 为空时返回空表。"""
    if store is None:
        return []
    return store.values()


def iter_allowed(names: Iterable[str]) -> list[str]:
    """过滤出白名单键名（稳定排序），供上层展示/校验。"""
    return sorted({name.strip() for name in names if is_allowed_name(name)})
