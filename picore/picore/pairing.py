"""配对流程（评审修正 B1，三段式）。

1. ``POST /api/pair/new``（仅本机）——生成 128bit 一次性码，5 分钟有效，首用即失效，
   视图打开时调用可自动续期。二维码只含一次性码，**不含 token**。
2. ``POST /api/pair/claim``（tailnet 内）——手机提交一次性码，服务端生成 4 位校验码，
   手机显示该 4 位码。
3. 本机侧（Mac App 窗口的 WS 会话或本机 HTTP）核对 4 位码一致后批准，
   ``GET /api/pair/status`` 由手机侧一次性领取 token。

代理头（X-Forwarded-For / Forwarded / X-Real-IP / Tailscale-User-Login）一律视为非本机。
"""

from __future__ import annotations

import secrets
import threading
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable

from .devices import Device, DeviceRegistry
from .errors import ErrorCode, PimacError


@dataclass(slots=True)
class Pairing:
    pairing_id: str
    code: str
    created_at: float
    expires_at: float
    state: str = "created"  # created | claimed | approved | denied | expired | consumed
    device_name: str | None = None
    device_kind: str = "phone"
    verify_code: str | None = None
    verify_deadline: float | None = None
    device_id: str | None = None
    token: str | None = None
    token_delivered: bool = False
    attempts: int = 0

    def to_public(self) -> dict[str, Any]:
        """本机视图可见的字段；一次性 code 与 token 明文永不出现。"""
        payload: dict[str, Any] = {
            "pairingId": self.pairing_id,
            "state": self.state,
            "expiresAt": self.expires_at,
            "createdAt": self.created_at,
            "deviceKind": self.device_kind,
        }
        if self.device_name:
            payload["deviceName"] = self.device_name
        if self.state == "claimed":
            payload["verifyCode"] = self.verify_code
            payload["verifyDeadline"] = self.verify_deadline
        return payload


class PairingManager:
    def __init__(
        self,
        devices: DeviceRegistry,
        *,
        ttl: float = 300.0,
        approve_window: float = 5.0,
        clock: Callable[[], float] = time.time,
        max_attempts: int = 5,
    ) -> None:
        self._devices = devices
        self._ttl = ttl
        self._approve_window = approve_window
        self._clock = clock
        self._max_attempts = max_attempts
        self._lock = threading.RLock()
        self._pairings: dict[str, Pairing] = {}

    # ---- 内部 -----------------------------------------------------------
    def _purge(self, now: float | None = None) -> None:
        now = self._clock() if now is None else now
        for pairing in list(self._pairings.values()):
            if pairing.state in {"approved", "denied", "consumed"}:
                continue
            if pairing.expires_at <= now:
                pairing.state = "expired"
                pairing.token = None
            elif pairing.verify_deadline is not None and pairing.verify_deadline <= now and pairing.state == "claimed":
                pairing.state = "expired"
                pairing.token = None

    def _get(self, pairing_id: str) -> Pairing:
        pairing = self._pairings.get(pairing_id)
        if pairing is None:
            raise PimacError(ErrorCode.PAIR_EXPIRED, "配对会话不存在或已失效。")
        return pairing

    # ---- 1. 生码（仅本机）------------------------------------------------
    def new_code(self) -> Pairing:
        now = self._clock()
        with self._lock:
            self._purge(now)
            # 同一时间只保留一条 created 状态的码，避免多码并存导致误批
            for existing in self._pairings.values():
                if existing.state == "created":
                    existing.state = "expired"
            code = secrets.token_hex(16)  # 128 bit
            pairing = Pairing(
                pairing_id=uuid.uuid4().hex,
                code=code,
                created_at=now,
                expires_at=now + self._ttl,
            )
            self._pairings[pairing.pairing_id] = pairing
            return pairing

    def renew(self, pairing_id: str) -> Pairing:
        """视图打开时自动续期。"""
        with self._lock:
            pairing = self._get(pairing_id)
            if pairing.state in {"created", "claimed"}:
                pairing.expires_at = self._clock() + self._ttl
            return pairing

    # ---- 2. 手机提交一次性码 --------------------------------------------
    def claim(self, code: str, device_name: str | None = None, device_kind: str = "phone") -> Pairing:
        now = self._clock()
        with self._lock:
            self._purge(now)
            target: Pairing | None = None
            known_code = False
            for pairing in self._pairings.values():
                if not secrets.compare_digest(pairing.code, code or ""):
                    continue
                known_code = True
                if pairing.state == "created":
                    target = pairing
                    break
            if target is None and known_code:
                # 码是真实发过的，但已过期 / 已使用 / 已撤销
                raise PimacError(ErrorCode.PAIR_EXPIRED, "配对码已失效或已被使用，请重新生成。")
            if target is None:
                # 统计失败次数，防止暴力枚举
                for pairing in self._pairings.values():
                    if pairing.state == "created":
                        pairing.attempts += 1
                if any(p.attempts > self._max_attempts for p in self._pairings.values()):
                    for pairing in self._pairings.values():
                        if pairing.state == "created":
                            pairing.state = "expired"
                raise PimacError(ErrorCode.PAIR_BAD_CODE, "配对码无效或已使用。")
            target.state = "claimed"
            target.device_name = device_name or device_kind
            target.device_kind = device_kind
            target.verify_code = f"{secrets.randbelow(10000):04d}"
            target.verify_deadline = now + self._approve_window
            # 一次性：首用即失效（code 不再可用于二次 claim）
            return target

    # ---- 3. 本机批准 -----------------------------------------------------
    def approve(self, pairing_id: str, verify_code: str | None = None) -> Pairing:
        now = self._clock()
        with self._lock:
            pairing = self._get(pairing_id)
            if pairing.state == "expired" or pairing.expires_at <= now:
                pairing.state = "expired"
                raise PimacError(ErrorCode.PAIR_EXPIRED, "配对会话已过期，请重新生成配对码。")
            if pairing.state != "claimed":
                raise PimacError(ErrorCode.PAIR_BAD_CODE, "配对会话尚未被手机提交。")
            if pairing.verify_deadline is not None and pairing.verify_deadline <= now:
                pairing.state = "expired"
                raise PimacError(ErrorCode.PAIR_EXPIRED, "确认窗口已超时（5 秒内需完成核对）。")
            if verify_code is not None and pairing.verify_code is not None:
                if not secrets.compare_digest(str(verify_code), str(pairing.verify_code)):
                    raise PimacError(ErrorCode.PAIR_VERIFY_MISMATCH, "4 位校验码不一致，请核对后重试。")
            device, token = self._devices.register(pairing.device_name or "phone", pairing.device_kind)
            pairing.device_id = device.device_id
            pairing.token = token
            pairing.state = "approved"
            return pairing

    def deny(self, pairing_id: str) -> Pairing:
        with self._lock:
            pairing = self._get(pairing_id)
            pairing.state = "denied"
            pairing.token = None
            return pairing

    # ---- 手机侧领取 token（一次性）--------------------------------------
    def status(self, pairing_id: str) -> dict[str, Any]:
        with self._lock:
            self._purge()
            pairing = self._get(pairing_id)
            payload: dict[str, Any] = {
                "pairingId": pairing.pairing_id,
                "state": pairing.state,
            }
            if pairing.state == "claimed":
                payload["verifyCode"] = pairing.verify_code
                payload["expiresAt"] = pairing.expires_at
            if pairing.state == "approved" and not pairing.token_delivered and pairing.token:
                payload["token"] = pairing.token
                payload["deviceId"] = pairing.device_id
                payload["state"] = "consumed"
                pairing.token_delivered = True
                pairing.token = None
                pairing.state = "consumed"
            return payload

    # ---- 测试/调试 -------------------------------------------------------
    def pending(self) -> list[dict[str, Any]]:
        with self._lock:
            self._purge()
            return [p.to_public() for p in self._pairings.values() if p.state in {"created", "claimed"}]


def approve_from_local(pairing: Pairing) -> Device:
    if pairing.device_id is None:
        raise PimacError(ErrorCode.PAIR_EXPIRED, "配对尚未批准。")
    return Device(
        device_id=pairing.device_id,
        name=pairing.device_name or "phone",
        kind=pairing.device_kind,
        token_hash="",
        created_at=pairing.created_at,
    )
