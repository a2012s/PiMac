"""HTTP / WebSocket 认证与本机判定。

PRD §7.5：
- Token 永远必需；``PI_WEB_TOKEN=off`` 时降级为**只读**（服务端拒绝执行类请求）；
- Token 比较用常数时间；
- 任何携带代理头的请求一律视为非本机（评审修正 B1）。
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Mapping

from fastapi import Request, WebSocket

from ..config import Settings
from ..devices import DeviceRegistry
from ..errors import ErrorCode, PimacError
from ..security import constant_time_equals, has_proxy_headers, request_is_local


@dataclass(slots=True)
class AuthContext:
    device_id: str | None = None
    device_name: str | None = None
    device_kind: str | None = None
    token_source: str = "none"
    readonly: bool = False
    is_local: bool = False

    @property
    def authenticated(self) -> bool:
        return self.device_id is not None or self.token_source in {"device", "static"}


def extract_token(headers: Mapping[str, str], query: Mapping[str, Any] | None = None) -> tuple[str | None, str]:
    """返回 (token, 来源)。来源用于日志，不落明文。"""
    authorization = headers.get("authorization") or headers.get("Authorization")
    if authorization:
        parts = str(authorization).split(None, 1)
        if len(parts) == 2 and parts[0].lower() == "bearer" and parts[1].strip():
            return parts[1].strip(), "authorization"
    for header in ("x-pimac-token", "X-PiMac-Token"):
        if headers.get(header):
            return str(headers[header]).strip(), "header"
    if query:
        token = query.get("token")
        if isinstance(token, str) and token:
            return token, "query"
    return None, "none"


def _resolve(token: str | None, settings: Settings, devices: DeviceRegistry) -> AuthContext:
    if token:
        device = devices.verify(token)
        if device is not None:
            return AuthContext(
                device_id=device.device_id,
                device_name=device.name,
                device_kind=device.kind,
                token_source="device",
                readonly=settings.readonly,
            )
        if settings.token and constant_time_equals(token, settings.token):
            return AuthContext(
                device_id="local",
                device_name="local",
                device_kind="mac",
                token_source="static",
                readonly=settings.readonly,
            )
        raise PimacError(ErrorCode.AUTH_BAD_TOKEN, "Token 无效。")
    if settings.readonly:
        if not settings.token:
            return AuthContext(token_source="anonymous", readonly=True)
        raise PimacError(ErrorCode.AUTH_MISSING_TOKEN, "缺少 Token。")
    raise PimacError(ErrorCode.AUTH_MISSING_TOKEN, "缺少 Token。")


def authenticate_http(request: Request, settings: Settings, devices: DeviceRegistry) -> AuthContext:
    token, source = extract_token(request.headers, request.query_params)
    context = _resolve(token, settings, devices)
    context.token_source = source if source != "none" else context.token_source
    context.is_local = is_local_request(request, settings)
    return context


def authenticate_ws(websocket: WebSocket, settings: Settings, devices: DeviceRegistry) -> AuthContext:
    token, source = extract_token(websocket.headers, websocket.query_params)
    context = _resolve(token, settings, devices)
    context.token_source = source if source != "none" else context.token_source
    context.is_local = is_local_request(websocket, settings)
    return context


def is_local_request(request: Request | WebSocket, settings: Settings) -> bool:
    client = getattr(request, "client", None)
    host = getattr(client, "host", None)
    return request_is_local(host, request.headers, settings.local_hosts)


def require_local(request: Request, settings: Settings) -> None:
    if is_local_request(request, settings):
        return
    if has_proxy_headers(request.headers):
        raise PimacError(
            ErrorCode.PAIR_NOT_LOCAL,
            "配对接口只接受本机直连请求；检测到代理头，已拒绝。",
            details={"reason": "proxy-headers"},
        )
    raise PimacError(ErrorCode.PAIR_NOT_LOCAL, "配对接口只接受本机直连请求。")


def require_writable(context: AuthContext) -> None:
    if context.readonly:
        raise PimacError(
            ErrorCode.READ_ONLY_MODE,
            "当前为只读模式（PI_WEB_TOKEN=off），服务端拒绝执行类请求。",
        )
