"""统一错误码与错误响应封装。

错误码表与 PRD 第 13 章一致；HTTP 侧统一输出
``{"error": {"code": ..., "message": ..., "details": {...}}}``，
WS 侧统一输出 ``{"type": "error", "id": ..., "error": {...}}``。
"""

from __future__ import annotations

import enum
import uuid
from typing import Any, Mapping


class ErrorCode(str, enum.Enum):
    PI_NOT_FOUND = "PI_NOT_FOUND"
    PI_VERSION_UNSUPPORTED = "PI_VERSION_UNSUPPORTED"
    PI_SPAWN_FAILED = "PI_SPAWN_FAILED"
    PI_CRASHED = "PI_CRASHED"
    RPC_PARSE_ERROR = "RPC_PARSE_ERROR"
    RPC_TIMEOUT = "RPC_TIMEOUT"
    RPC_BACKPRESSURE = "RPC_BACKPRESSURE"
    SESSION_FILE_LOCKED = "SESSION_FILE_LOCKED"
    SESSION_NOT_FOUND = "SESSION_NOT_FOUND"
    AUTH_MISSING_TOKEN = "AUTH_MISSING_TOKEN"
    AUTH_BAD_TOKEN = "AUTH_BAD_TOKEN"
    ORIGIN_REJECTED = "ORIGIN_REJECTED"
    PAIR_EXPIRED = "PAIR_EXPIRED"
    PAIR_NOT_LOCAL = "PAIR_NOT_LOCAL"
    PAIR_BAD_CODE = "PAIR_BAD_CODE"
    PAIR_VERIFY_MISMATCH = "PAIR_VERIFY_MISMATCH"
    PATH_ESCAPE = "PATH_ESCAPE"
    FILE_TOO_LARGE = "FILE_TOO_LARGE"
    GIT_NOT_REPO = "GIT_NOT_REPO"
    GIT_WORKTREE_DIRTY = "GIT_WORKTREE_DIRTY"
    EXTENSION_UNSUPPORTED = "EXTENSION_UNSUPPORTED"
    AGENT_BUSY = "AGENT_BUSY"
    READ_ONLY_MODE = "READ_ONLY_MODE"
    UI_REQUEST_EXPIRED = "UI_REQUEST_EXPIRED"
    UI_REQUEST_INVALID = "UI_REQUEST_INVALID"
    UI_REQUEST_NOT_FOUND = "UI_REQUEST_NOT_FOUND"
    UI_REQUEST_CLOSED = "UI_REQUEST_CLOSED"
    UI_REQUEST_UNSUPPORTED = "UI_REQUEST_UNSUPPORTED"
    PROJECT_NOT_FOUND = "PROJECT_NOT_FOUND"
    WS_UNAUTHORIZED = "WS_UNAUTHORIZED"
    PROTOCOL_VERSION_UNSUPPORTED = "PROTOCOL_VERSION_UNSUPPORTED"
    BAD_REQUEST = "BAD_REQUEST"
    NOT_FOUND = "NOT_FOUND"
    INTERNAL_ERROR = "INTERNAL_ERROR"


#: 错误码 → HTTP 状态码
HTTP_STATUS: dict[ErrorCode, int] = {
    ErrorCode.PI_NOT_FOUND: 503,
    ErrorCode.PI_VERSION_UNSUPPORTED: 503,
    ErrorCode.PI_SPAWN_FAILED: 503,
    ErrorCode.PI_CRASHED: 502,
    ErrorCode.RPC_PARSE_ERROR: 502,
    ErrorCode.RPC_TIMEOUT: 504,
    ErrorCode.RPC_BACKPRESSURE: 429,
    ErrorCode.SESSION_FILE_LOCKED: 409,
    ErrorCode.SESSION_NOT_FOUND: 404,
    ErrorCode.AUTH_MISSING_TOKEN: 401,
    ErrorCode.AUTH_BAD_TOKEN: 401,
    ErrorCode.ORIGIN_REJECTED: 403,
    ErrorCode.PAIR_EXPIRED: 410,
    ErrorCode.PAIR_NOT_LOCAL: 403,
    ErrorCode.PAIR_BAD_CODE: 403,
    ErrorCode.PAIR_VERIFY_MISMATCH: 403,
    ErrorCode.PATH_ESCAPE: 403,
    ErrorCode.FILE_TOO_LARGE: 413,
    ErrorCode.GIT_NOT_REPO: 409,
    ErrorCode.GIT_WORKTREE_DIRTY: 409,
    ErrorCode.EXTENSION_UNSUPPORTED: 501,
    ErrorCode.AGENT_BUSY: 409,
    ErrorCode.READ_ONLY_MODE: 403,
    ErrorCode.UI_REQUEST_EXPIRED: 410,
    ErrorCode.UI_REQUEST_INVALID: 400,
    ErrorCode.UI_REQUEST_NOT_FOUND: 404,
    ErrorCode.UI_REQUEST_CLOSED: 409,
    ErrorCode.UI_REQUEST_UNSUPPORTED: 400,
    ErrorCode.PROJECT_NOT_FOUND: 404,
    ErrorCode.WS_UNAUTHORIZED: 401,
    ErrorCode.PROTOCOL_VERSION_UNSUPPORTED: 400,
    ErrorCode.BAD_REQUEST: 400,
    ErrorCode.NOT_FOUND: 404,
    ErrorCode.INTERNAL_ERROR: 500,
}


class PimacError(Exception):
    """携带统一错误码的业务异常。"""

    def __init__(
        self,
        code: ErrorCode,
        message: str,
        *,
        details: Mapping[str, Any] | None = None,
        retryable: bool = False,
    ) -> None:
        super().__init__(f"{code.value}: {message}")
        self.code = code
        self.message = message
        self.details = dict(details or {})
        self.retryable = retryable

    @property
    def http_status(self) -> int:
        return HTTP_STATUS.get(self.code, 500)

    def to_object(self) -> dict[str, Any]:
        obj: dict[str, Any] = {"code": self.code.value, "message": self.message}
        if self.details:
            obj["details"] = self.details
        if self.retryable:
            obj["retryable"] = True
        return obj

    def to_http(self) -> dict[str, Any]:
        return {"error": self.to_object()}

    def to_message(self, *, reply_to: str | None = None) -> dict[str, Any]:
        msg: dict[str, Any] = {
            "type": "error",
            "id": uuid.uuid4().hex,
            "error": self.to_object(),
        }
        if reply_to:
            msg["replyTo"] = reply_to
        return msg


def error_response(code: ErrorCode, message: str, **kwargs: Any) -> PimacError:
    return PimacError(code, message, **kwargs)
