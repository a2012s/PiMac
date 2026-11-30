"""认证、本机判定、Origin 校验、路径 realpath 安全校验、日志脱敏。"""

from __future__ import annotations

import hmac
import os
import re
from pathlib import Path
from typing import Iterable, Mapping

from .errors import ErrorCode, PimacError

#: 出现任一即视为"经过代理"，按非本机处理（PRD §7.5 / 评审 B1）
PROXY_HEADERS: tuple[str, ...] = (
    "x-forwarded-for",
    "forwarded",
    "x-real-ip",
    "tailscale-user-login",
)

_TOKEN_PATTERN = re.compile(r"(token|authorization|api[_-]?key|secret|password)=([^&\s\"']+)", re.I)
_BEARER_PATTERN = re.compile(r"(Bearer\s+)([A-Za-z0-9._\-]+)", re.I)


def constant_time_equals(left: str | None, right: str | None) -> bool:
    """常数时间比较，避免按字节比较带来的时序泄露。"""
    if left is None or right is None:
        return False
    return hmac.compare_digest(left.encode("utf-8"), right.encode("utf-8"))


def has_proxy_headers(headers: Mapping[str, str]) -> bool:
    lowered = {key.lower() for key in headers.keys()}
    return any(header in lowered for header in PROXY_HEADERS)


def is_local_host(host: str | None, local_hosts: Iterable[str]) -> bool:
    if not host:
        return False
    normalized = host.strip().lower()
    if normalized.startswith("[") and normalized.endswith("]"):
        normalized = normalized[1:-1]
    allowed = {item.lower() for item in local_hosts}
    if normalized in allowed:
        return True
    # 127.0.0.0/8 视为本机
    if normalized.startswith("127."):
        return True
    return False


def request_is_local(host: str | None, headers: Mapping[str, str], local_hosts: Iterable[str]) -> bool:
    """本机判定：地址属本机 **且** 没有任何代理头。"""
    if has_proxy_headers(headers):
        return False
    return is_local_host(host, local_hosts)


def check_origin(origin: str | None, *, allowed: Iterable[str] = (), port: int | None = None) -> bool:
    """WS 必须校验 Origin。无 Origin（原生客户端）视为通过，由 token 兜底。"""
    if origin is None or origin == "":
        return True
    if origin == "null":
        return False
    normalized = origin.rstrip("/").lower()
    for item in allowed:
        candidate = str(item).rstrip("/").lower()
        if not candidate:
            continue
        if normalized == candidate:
            return True
        # 白名单允许写裸主机名（如 tailnet 域名），此时按 host[:port] 比较
        if "://" not in candidate:
            host_port = normalized.split("://", 1)[-1]
            if host_port == candidate or host_port.split(":", 1)[0] == candidate:
                return True
    # 默认只允许本机同端口来源
    if port is not None:
        for scheme in ("http", "https"):
            for host in ("127.0.0.1", "localhost", "[::1]"):
                if origin.rstrip("/").lower() == f"{scheme}://{host}:{port}":
                    return True
    return False


def enforce_origin(origin: str | None, *, allowed: Iterable[str] = (), port: int | None = None) -> None:
    if not check_origin(origin, allowed=allowed, port=port):
        raise PimacError(
            ErrorCode.ORIGIN_REJECTED,
            "请求来源不在白名单内，已拒绝。",
            details={"origin": origin},
        )


def _resolve_root(root: Path) -> Path:
    return Path(os.path.realpath(Path(root).expanduser()))


def ensure_within(root: Path, candidate: Path) -> Path:
    """realpath 校验：candidate 必须落在 root 之内（含 root 本身）。"""
    root_real = _resolve_root(root)
    candidate_real = Path(os.path.realpath(Path(candidate).expanduser()))
    try:
        candidate_real.relative_to(root_real)
    except ValueError as exc:
        raise PimacError(
            ErrorCode.PATH_ESCAPE,
            "路径越出项目根目录，已拒绝。",
            details={"root": str(root_real), "candidate": str(candidate_real)},
        ) from exc
    return candidate_real


def resolve_project_relative(root: Path, relative: str | None) -> Path:
    """把客户端给的相对路径解析成项目内绝对路径。

    FR-504：拒绝绝对路径、拒绝 ``..``、并通过 realpath 拦住指向项目外的符号链接。
    """
    relative = (relative or "").strip()
    if relative in {"", ".", "./"}:
        return ensure_within(root, Path(root))
    raw = Path(relative)
    if raw.is_absolute():
        raise PimacError(
            ErrorCode.PATH_ESCAPE,
            "不接受绝对路径，请使用项目内相对路径。",
            details={"path": relative},
        )
    parts = [part for part in raw.parts if part not in {"", "."}]
    if any(part == ".." for part in parts):
        raise PimacError(
            ErrorCode.PATH_ESCAPE,
            "路径包含 .. 跳转，已拒绝。",
            details={"path": relative},
        )
    candidate = Path(root).joinpath(*parts)
    resolved = ensure_within(root, candidate)
    if not resolved.exists():
        raise PimacError(
            ErrorCode.NOT_FOUND,
            "目标路径不存在。",
            details={"path": relative},
        )
    return resolved


def to_posix_relative(root: Path, absolute: Path) -> str:
    root_real = _resolve_root(root)
    resolved = Path(os.path.realpath(Path(absolute)))
    return resolved.relative_to(root_real).as_posix()


def redact(text: str, secrets: Iterable[str | None] = ()) -> str:
    """日志脱敏：token / provider key 一律不得出现明文。"""
    if not text:
        return text
    result = text
    for secret in secrets:
        if secret and len(secret) >= 6:
            result = result.replace(secret, "***")
    result = _TOKEN_PATTERN.sub(lambda m: f"{m.group(1)}=***", result)
    result = _BEARER_PATTERN.sub(lambda m: f"{m.group(1)}***", result)
    return result
