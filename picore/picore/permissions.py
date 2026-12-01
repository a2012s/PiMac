"""权限中心：扩展 UI 请求 ↔ 前端卡片配对、超时关闭、本轮结束关闭（FR-401/405）。"""

from __future__ import annotations

import threading
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable, Mapping

from .errors import ErrorCode, PimacError

PENDING = "pending"
ANSWERED = "answered"
CLOSED = "closed"
EXPIRED = "expired"

DEFAULT_TIMEOUT = 180.0


@dataclass(slots=True)
class PermissionRequest:
    permission_id: str
    project_id: str
    turn_id: str | None
    message_id: str | None
    kind: str
    payload: dict[str, Any]
    explain: dict[str, Any] | None
    created_at: float
    deadline_at: float
    status: str = PENDING
    answer: dict[str, Any] | None = None
    closed_reason: str | None = None
    raw_event: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        data = {
            "type": "ui.request",
            "permissionId": self.permission_id,
            "projectId": self.project_id,
            "turnId": self.turn_id,
            "messageId": self.message_id,
            "createdAt": self.created_at,
            "deadlineAt": self.deadline_at,
            "status": self.status,
            "payload": self.payload,
        }
        if self.explain:
            data["explain"] = self.explain
        if self.answer is not None:
            data["answer"] = self.answer
        if self.closed_reason:
            data["closedReason"] = self.closed_reason
        return data

    def to_resolved(self) -> dict[str, Any]:
        """终态广播：同一 permissionId 只增量告知状态变化，绝不再投递一次 ``ui.request``。

        早期实现把 ``to_dict()``（type 恒为 ``ui.request``）在"建卡"和"作答/关闭"时各广播
        一次，客户端无法区分"新卡"与"状态更新"，只能靠 permissionId 去重兜住，多设备
        场景下还会重复弹卡、重复自动作答并撞上 ``UI_REQUEST_CLOSED``。
        """
        data: dict[str, Any] = {
            "type": "ui.resolved",
            "id": self.permission_id,
            "permissionId": self.permission_id,
            "projectId": self.project_id,
            "turnId": self.turn_id,
            "messageId": self.message_id,
            "status": self.status,
            "resolvedAt": time.time(),
        }
        if self.answer is not None:
            data["answer"] = self.answer
        if self.closed_reason:
            data["closedReason"] = self.closed_reason
        return data


class PermissionCenter:
    def __init__(
        self,
        *,
        timeout: float = DEFAULT_TIMEOUT,
        on_close: Callable[[PermissionRequest, str], None] | None = None,
        on_open: Callable[[PermissionRequest], None] | None = None,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self._timeout = timeout
        self._on_close = on_close or (lambda request, reason: None)
        self._on_open = on_open or (lambda request: None)
        self._clock = clock
        self._lock = threading.RLock()
        self._requests: dict[str, PermissionRequest] = {}

    # ---- 创建 -----------------------------------------------------------
    def open(
        self,
        *,
        project_id: str,
        kind: str,
        payload: Mapping[str, Any],
        turn_id: str | None = None,
        message_id: str | None = None,
        explain: Mapping[str, Any] | None = None,
        raw_event: Mapping[str, Any] | None = None,
        timeout: float | None = None,
        permission_id: str | None = None,
    ) -> PermissionRequest:
        now = self._clock()
        request = PermissionRequest(
            permission_id=permission_id or uuid.uuid4().hex,
            project_id=project_id,
            turn_id=turn_id,
            message_id=message_id,
            kind=kind,
            payload=dict(payload),
            explain=dict(explain) if explain else None,
            created_at=now,
            deadline_at=now + (self._timeout if timeout is None else timeout),
            raw_event=dict(raw_event or {}),
        )
        with self._lock:
            existing = self._requests.get(request.permission_id)
            if existing is not None:
                # 同一 permissionId 重复到达（pi 重发 extension_ui_request）：保持既有卡片，
                # 不再触发 on_open，避免同一张卡被投递多次。
                return existing
            self._requests[request.permission_id] = request
        self._on_open(request)
        return request

    # ---- 查询 -----------------------------------------------------------
    def find(self, permission_id: str) -> PermissionRequest | None:
        with self._lock:
            return self._requests.get(permission_id)

    def get(self, permission_id: str) -> PermissionRequest:
        with self._lock:
            request = self._requests.get(permission_id)
        if request is None:
            raise PimacError(
                ErrorCode.UI_REQUEST_NOT_FOUND,
                "该权限请求不存在或已清理。",
                details={"permissionId": permission_id},
            )
        return request

    def pending(self, project_id: str | None = None) -> list[PermissionRequest]:
        with self._lock:
            items = [item for item in self._requests.values() if item.status == PENDING]
        if project_id:
            items = [item for item in items if item.project_id == project_id]
        return sorted(items, key=lambda item: item.created_at)

    # ---- 回答 -----------------------------------------------------------
    def answer(self, permission_id: str, decision: Mapping[str, Any]) -> PermissionRequest:
        request = self.get(permission_id)
        with self._lock:
            if request.status != PENDING:
                raise PimacError(
                    ErrorCode.UI_REQUEST_CLOSED,
                    "该权限请求已关闭，无法再回答。",
                    details={"permissionId": permission_id, "status": request.status},
                )
            normalized = validate_decision(request, decision)
            request.answer = normalized
            request.status = ANSWERED
        return request

    def fail(self, permission_id: str, reason: str) -> PermissionRequest:
        request = self.get(permission_id)
        with self._lock:
            request.status = ANSWERED
            request.answer = {"error": reason}
        return request

    # ---- 关闭 -----------------------------------------------------------
    def _close(self, request: PermissionRequest, reason: str, status: str) -> None:
        with self._lock:
            if request.status != PENDING:
                return
            request.status = status
            request.closed_reason = reason
        self._on_close(request, reason)

    def close(self, permission_id: str, reason: str = "cancelled") -> PermissionRequest:
        request = self.get(permission_id)
        self._close(request, reason, CLOSED)
        return request

    def close_turn(self, project_id: str, turn_id: str | None, reason: str = "turn-ended") -> list[PermissionRequest]:
        closed: list[PermissionRequest] = []
        for request in self.pending(project_id):
            if turn_id is None or request.turn_id == turn_id:
                self._close(request, reason, CLOSED)
                closed.append(request)
        return closed

    def expire(self, now: float | None = None) -> list[PermissionRequest]:
        moment = self._clock() if now is None else now
        expired: list[PermissionRequest] = []
        for request in self.pending():
            if request.deadline_at <= moment:
                self._close(request, "timeout", EXPIRED)
                expired.append(request)
        return expired

    def tick(self) -> None:
        self.expire()

    def clear(self) -> None:
        with self._lock:
            self._requests.clear()


def validate_decision(request: PermissionRequest, decision: Mapping[str, Any]) -> dict[str, Any]:
    """严格校验回传答案：选项必须来自原始 options（逐字呈现，不改写）。"""
    if not isinstance(decision, Mapping):
        raise PimacError(ErrorCode.UI_REQUEST_INVALID, "answer 必须是对象。")
    payload = request.payload
    kind = request.kind
    if kind == "select":
        options = payload.get("options") or []
        values = [str(option.get("value")) for option in options if isinstance(option, Mapping)]
        if "index" in decision:
            try:
                index = int(decision["index"])
            except (TypeError, ValueError) as exc:
                raise PimacError(ErrorCode.UI_REQUEST_INVALID, "index 必须是整数。") from exc
            if index < 0 or index >= len(values):
                raise PimacError(ErrorCode.UI_REQUEST_INVALID, "index 越界。", details={"index": index})
            return {"index": index, "value": values[index]}
        value = str(decision.get("value", ""))
        if value not in values:
            raise PimacError(
                ErrorCode.UI_REQUEST_INVALID,
                "value 不在原始选项内（不得改写选项）。",
                details={"value": value},
            )
        return {"value": value, "index": values.index(value)}
    if kind == "confirm":
        value = decision.get("value")
        if not isinstance(value, bool):
            raise PimacError(ErrorCode.UI_REQUEST_INVALID, "confirm 类型的 value 必须是布尔值。")
        return {"value": value}
    if kind == "input":
        value = decision.get("value")
        if not isinstance(value, str):
            raise PimacError(ErrorCode.UI_REQUEST_INVALID, "input 类型的 value 必须是字符串。")
        return {"value": value}
    if kind == "editor":
        text = decision.get("text")
        if not isinstance(text, str):
            raise PimacError(ErrorCode.UI_REQUEST_INVALID, "editor 类型的 text 必须是字符串。")
        return {"text": text}
    raise PimacError(ErrorCode.UI_REQUEST_UNSUPPORTED, f"不支持的对话框类型：{kind}")
