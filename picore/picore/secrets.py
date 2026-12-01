"""API Key 纯内存存放（评审修正 B8）。

设计约束（一条都不能让步）：

1. **不落盘**：密钥只存在于进程内存，绝不写入 ``state.json``、``cache``、任何日志；
2. **不进日志 / 审计**：审计只记录「谁、对哪个键名、做了什么、结果如何」，
   明文一律不出现（值本身会注册到 ``AuditLog`` 的脱敏表，双保险）；
3. **不出网络**：``GET /api/secrets`` 只返回键名与尾 4 位掩码，永不回明文；
4. **受限键名**：只接受 ``providers.py`` 注册表里的键名（与 ``pi --help`` 的
   Environment Variables 段逐条对齐），避免把任意环境变量变成可注入通道；
5. **受限注入**：子进程只拿到这里放行的键，见 ``rpc/supervisor.py``。

## 两类键（P1）

- ``secret``：真密钥。``GET /api/secrets`` 只回 ``***`` + 尾 4 位。
- ``config``：端点/参数（如 ``AZURE_OPENAI_BASE_URL``）。为让用户核对"key 到底被
  发到哪个域名"，这类键明文回显，但入库前过 ``providers.validate_config``。

配置类键**永不从宿主环境继承**（``collect_from_env`` 只收 standard 档的 secret），
否则宿主 env 里塞一个 ``AZURE_OPENAI_BASE_URL`` 就能把手里的真 key 导流到任意网关。

密钥来源是 macOS 客户端的 Keychain：客户端在 WS 连接成功后把 Keychain 里已存的
密钥经 ``PUT /api/secrets`` 推过来，PiCore 只在内存里留一份，重启即失效（重新推送）。
"""

from __future__ import annotations

import re
import threading
import time
from typing import Any, Iterable, Mapping

from .errors import ErrorCode, PimacError
from .providers import (
    ALLOWED_EXACT,
    ALLOWED_FAMILIES,
    KIND_CONFIG,
    KIND_SECRET,
    MAX_SECRET_LENGTH,
    TIER_STANDARD,
    catalog,
    config_names,
    is_injectable,
    kind_of,
    resolve,
    secret_names,
    validate_value,
)

#: 兼容旧名：单值长度上限（现由 ``providers.MAX_SECRET_LENGTH`` 定义）
MAX_VALUE_LENGTH = MAX_SECRET_LENGTH

#: 允许的变体家族前缀（如 ``ANTHROPIC_`` / ``AZURE_OPENAI_``），由注册表派生
ALLOWED_PREFIXES: tuple[str, ...] = tuple(f"{family}_" for family in ALLOWED_FAMILIES)

#: 统一后缀
KEY_SUFFIX = "_API_KEY"

#: 键名合法性（大写字母开头，仅大写字母/数字/下划线）
NAME_PATTERN = re.compile(r"^[A-Z][A-Z0-9_]{0,63}$")

#: 掩码保留的尾部位数
MASK_SUFFIX_LENGTH = 4


__all__ = [
    "ALLOWED_EXACT",
    "ALLOWED_PREFIXES",
    "KEY_SUFFIX",
    "MAX_VALUE_LENGTH",
    "MASK_SUFFIX_LENGTH",
    "NAME_PATTERN",
    "SecretStore",
    "catalog",
    "collect_from_env",
    "config_names",
    "is_allowed_name",
    "iter_allowed",
    "mask_value",
    "redaction_values",
    "secret_names",
]


def is_allowed_name(name: str) -> bool:
    """键名是否落在 pi provider 注册表内（secret 与 config 都算允许）。

    判定完全交给 ``providers.resolve``：精确键名 + ``<FAMILY>_<X>_API_KEY`` 变体，
    云凭据档默认关闭。``ANTHROPIC_BASE_URL`` / ``OPENAI_ORG_ID`` 这类 pi 根本不读
    的键不在注册表里，因此仍然被拒。
    """
    return resolve(name) is not None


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
        resolved = resolve(name)
        if resolved is None:
            raise PimacError(
                ErrorCode.BAD_REQUEST,
                "键名不在 pi provider 注册表内（如 ANTHROPIC_API_KEY / AZURE_OPENAI_BASE_URL，"
                "完整清单见 GET /api/providers）。",
                details={"name": (name or "").strip()[:64]},
            )
        return resolved.name

    @staticmethod
    def _normalize_value(value: str) -> str:
        """密钥型值校验（保留旧入口，供既有调用方复用）。"""
        candidate = value.strip() if isinstance(value, str) else value
        if not isinstance(candidate, str):
            raise PimacError(ErrorCode.BAD_REQUEST, "密钥内容必须是字符串。")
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
        """写入/覆盖一个键，返回规范化后的键名。

        密钥型按 ``MAX_VALUE_LENGTH`` + 控制字符校验；配置型按 ``providers.validate_config``
        做格式校验（base URL 必须 http(s) 且不带 userinfo，避免把 key 导流到外部网关）。
        """
        key = self._normalize_name(name)
        normalized, _kind = validate_value(key, value)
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

    def plain_value(self, name: str) -> str | None:
        """取明文；**只允许**用于 config 型键（端点 / 参数）的对外回显。

        调用方必须先确认 ``providers.kind_of(name) == KIND_CONFIG``，
        否则就是明文泄漏密钥。
        """
        resolved = resolve(name)
        if resolved is None or resolved.kind != KIND_CONFIG:
            return None
        with self._lock:
            return self._values.get(resolved.name)

    def probe_value(self, name: str) -> str | None:
        """取 secret 型键的明文，**仅供本进程内的探活请求使用**。

        与 ``plain_value`` 严格分工：那个只服务 config 型的对外回显，这个只落进
        ``Authorization`` / ``x-api-key`` 头里发出去。返回值**不得**进入任何响应体、
        日志、异常信息或审计明细 —— 调用方用完即弃。
        """
        resolved = resolve(name)
        if resolved is None or resolved.kind != KIND_SECRET:
            return None
        with self._lock:
            return self._values.get(resolved.name)

    def snapshot(self) -> list[dict[str, Any]]:
        """对外可见的键清单。

        - ``secret``：只有键名、掩码、更新时间，**没有明文**；
        - ``config``：额外带 ``value`` 明文。这类键不是凭据（端点 / api version /
          部署名映射），但用户必须能看到它指向哪个域名，否则无法判断 key 会被发到哪。
        """
        with self._lock:
            items: list[dict[str, Any]] = []
            for key, value in sorted(self._values.items()):
                kind = kind_of(key) or KIND_SECRET
                item: dict[str, Any] = {
                    "name": key,
                    "kind": kind,
                    "updatedAt": self._updated_at.get(key),
                }
                if kind == KIND_CONFIG:
                    item["value"] = value
                    item["masked"] = None
                else:
                    item["masked"] = mask_value(value)
                items.append(item)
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
    """从进程环境里挑出可继承的密钥（老部署平滑迁移用）。

    只有 **standard 档的 secret** 允许继承：
    - ``config`` 类（``AZURE_OPENAI_BASE_URL`` 等）绝不继承——宿主 env 里塞一个 base URL
      就能把手里真金白银的 key 导流到任意网关；
    - ``cloud`` 档（AWS / Cloudflare）也绝不继承——必须由客户端显式推送。
    """
    if not env:
        return {}
    picked: dict[str, str] = {}
    for name, value in env.items():
        if not value:
            continue
        resolved = resolve(name)
        if resolved is None:
            continue
        if resolved.kind != KIND_SECRET or resolved.tier != TIER_STANDARD:
            continue
        picked[resolved.name] = value
    return picked


def secret_names_available() -> list[str]:
    """注册表里当前可用的密钥型键名（供客户端渲染，不含值）。"""
    return secret_names()


def config_names_available() -> list[str]:
    """注册表里当前可用的配置型键名（供客户端渲染，不含值）。"""
    return config_names()


def redaction_values(store: SecretStore | None) -> list[str]:
    """给 ``redact()`` 用的值列表；``store`` 为空时返回空表。"""
    if store is None:
        return []
    return store.values()


def iter_allowed(names: Iterable[str]) -> list[str]:
    """过滤出白名单键名（稳定排序），供上层展示/校验。"""
    return sorted({name.strip() for name in names if is_allowed_name(name)})
