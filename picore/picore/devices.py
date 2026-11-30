"""设备注册表：token 只以 sha256 摘要落盘，永不保存明文（评审 B8）。"""

from __future__ import annotations

import hashlib
import secrets
import threading
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable

from .config import StateStore


def hash_token(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


@dataclass(slots=True)
class Device:
    device_id: str
    name: str
    kind: str
    token_hash: str
    created_at: float
    last_seen_at: float | None = None
    revoked: bool = False
    extra: dict[str, Any] = field(default_factory=dict)

    def to_public(self) -> dict[str, Any]:
        return {
            "deviceId": self.device_id,
            "name": self.name,
            "kind": self.kind,
            "createdAt": self.created_at,
            "lastSeenAt": self.last_seen_at,
            "revoked": self.revoked,
        }

    def to_state(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "kind": self.kind,
            "tokenHash": self.token_hash,
            "createdAt": self.created_at,
            "lastSeenAt": self.last_seen_at,
            "revoked": self.revoked,
        }


class DeviceRegistry:
    """设备与 token 的持久化注册表。"""

    def __init__(self, store: StateStore | None = None, clock: Callable[[], float] = time.time) -> None:
        self._store = store
        self._clock = clock
        self._lock = threading.RLock()
        self._devices: dict[str, Device] = {}
        if store is not None:
            self._load()

    # ---- 持久化 ---------------------------------------------------------
    def _load(self) -> None:
        assert self._store is not None
        devices = self._store.data.get("devices", {})
        with self._lock:
            self._devices = {}
            for device_id, raw in devices.items():
                self._devices[device_id] = Device(
                    device_id=device_id,
                    name=raw.get("name", "unknown"),
                    kind=raw.get("kind", "phone"),
                    token_hash=raw.get("tokenHash", ""),
                    created_at=float(raw.get("createdAt", 0.0)),
                    last_seen_at=raw.get("lastSeenAt"),
                    revoked=bool(raw.get("revoked", False)),
                )

    def _persist(self) -> None:
        if self._store is None:
            return
        with self._store.locked():
            self._store.data["devices"] = {d.device_id: d.to_state() for d in self._devices.values()}
            self._store.save()

    # ---- 业务 -----------------------------------------------------------
    def register(self, name: str, kind: str = "phone") -> tuple[Device, str]:
        """注册设备并返回 (device, token明文)。明文只在这一次返回给调用方。"""
        token = secrets.token_urlsafe(32)
        device = Device(
            device_id=uuid.uuid4().hex,
            name=name or kind,
            kind=kind,
            token_hash=hash_token(token),
            created_at=self._clock(),
        )
        with self._lock:
            self._devices[device.device_id] = device
            self._persist()
        return device, token

    def verify(self, token: str | None) -> Device | None:
        if not token:
            return None
        digest = hash_token(token)
        with self._lock:
            for device in self._devices.values():
                if device.revoked:
                    continue
                # 摘要比较仍是定长十六进制字符串比较
                if secrets.compare_digest(device.token_hash, digest):
                    return device
        return None

    def touch(self, device_id: str) -> None:
        with self._lock:
            device = self._devices.get(device_id)
            if device is None:
                return
            device.last_seen_at = self._clock()
            self._persist()

    def revoke(self, device_id: str) -> bool:
        with self._lock:
            device = self._devices.get(device_id)
            if device is None:
                return False
            device.revoked = True
            self._persist()
            return True

    def list(self) -> list[dict[str, Any]]:
        with self._lock:
            return [device.to_public() for device in self._devices.values()]

    def count(self) -> int:
        with self._lock:
            return sum(1 for device in self._devices.values() if not device.revoked)
