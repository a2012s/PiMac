"""配对链路（B1 三段式）与设备登记（token 摘要存储）。"""

from __future__ import annotations

from pathlib import Path

import pytest

from picore.config import StateStore
from picore.devices import DeviceRegistry, hash_token
from picore.errors import ErrorCode, PimacError
from picore.pairing import PairingManager


class Clock:
    def __init__(self, now: float = 1_000.0) -> None:
        self.now = now

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


@pytest.fixture()
def clock() -> Clock:
    return Clock()


@pytest.fixture()
def devices(tmp_path: Path, clock: Clock) -> DeviceRegistry:
    return DeviceRegistry(StateStore(tmp_path / "state.json"), clock=clock)


@pytest.fixture()
def pairing(devices: DeviceRegistry, clock: Clock) -> PairingManager:
    return PairingManager(devices, clock=clock, ttl=300.0, approve_window=5.0)


# --------------------------------------------------------------------------
# 设备
# --------------------------------------------------------------------------
def test_device_token_is_hashed_at_rest(devices: DeviceRegistry, tmp_path: Path) -> None:
    device, token = devices.register("iPhone", "phone")
    assert token and device.device_id
    state = (tmp_path / "state.json").read_text(encoding="utf-8")
    assert token not in state
    assert hash_token(token) in state
    assert devices.verify(token) is not None
    assert devices.verify("wrong-token") is None


def test_device_revoke(devices: DeviceRegistry) -> None:
    device, token = devices.register("iPhone", "phone")
    assert devices.revoke(device.device_id) is True
    assert devices.verify(token) is None
    assert devices.count() == 0
    assert devices.revoke("nope") is False


# --------------------------------------------------------------------------
# 配对
# --------------------------------------------------------------------------
def test_pairing_full_flow(pairing: PairingManager, devices: DeviceRegistry) -> None:
    issued = pairing.new_code()
    assert len(issued.code) == 32  # 128bit
    assert issued.state == "created"

    claimed = pairing.claim(issued.code, "iPhone 15", "phone")
    assert claimed.state == "claimed"
    assert len(claimed.verify_code) == 4 and claimed.verify_code.isdigit()

    # 手机轮询：尚未批准 → 无 token
    status = pairing.status(claimed.pairing_id)
    assert status["state"] == "claimed"
    assert "token" not in status

    approved = pairing.approve(claimed.pairing_id, claimed.verify_code)
    assert approved.state == "approved"
    assert approved.device_id

    delivered = pairing.status(claimed.pairing_id)
    assert delivered["state"] == "consumed"
    token = delivered["token"]
    assert devices.verify(token) is not None

    # token 只领取一次
    again = pairing.status(claimed.pairing_id)
    assert again["state"] == "consumed"
    assert "token" not in again


def test_pairing_code_is_single_use(pairing: PairingManager) -> None:
    issued = pairing.new_code()
    pairing.claim(issued.code, "Pixel", "phone")
    with pytest.raises(PimacError) as excinfo:
        pairing.claim(issued.code, "Pixel", "phone")
    assert excinfo.value.code is ErrorCode.PAIR_EXPIRED


def test_pairing_code_expires(pairing: PairingManager, clock: Clock) -> None:
    issued = pairing.new_code()
    clock.advance(301)
    with pytest.raises(PimacError) as excinfo:
        pairing.claim(issued.code, "Pixel", "phone")
    assert excinfo.value.code is ErrorCode.PAIR_EXPIRED


def test_pairing_wrong_code(pairing: PairingManager) -> None:
    with pytest.raises(PimacError) as excinfo:
        pairing.claim("0" * 32, "Pixel", "phone")
    assert excinfo.value.code is ErrorCode.PAIR_BAD_CODE


def test_pairing_verify_mismatch(pairing: PairingManager) -> None:
    issued = pairing.new_code()
    claimed = pairing.claim(issued.code, "Pixel", "phone")
    wrong = "0000" if claimed.verify_code != "0000" else "1111"
    with pytest.raises(PimacError) as excinfo:
        pairing.approve(claimed.pairing_id, wrong)
    assert excinfo.value.code is ErrorCode.PAIR_VERIFY_MISMATCH
    # 校验码错误后仍可在窗口内重试正确码
    ok = pairing.approve(claimed.pairing_id, claimed.verify_code)
    assert ok.state == "approved"


def test_pairing_verify_code_expires(pairing: PairingManager, clock: Clock) -> None:
    issued = pairing.new_code()
    claimed = pairing.claim(issued.code, "Pixel", "phone")
    clock.advance(6)
    with pytest.raises(PimacError) as excinfo:
        pairing.approve(claimed.pairing_id, claimed.verify_code)
    assert excinfo.value.code is ErrorCode.PAIR_EXPIRED


def test_pairing_deny(pairing: PairingManager) -> None:
    issued = pairing.new_code()
    claimed = pairing.claim(issued.code, "Pixel", "phone")
    denied = pairing.deny(claimed.pairing_id)
    assert denied.state == "denied"
    status = pairing.status(claimed.pairing_id)
    assert status["state"] == "denied"
    assert "token" not in status


def test_pairing_pending_is_public_safe(pairing: PairingManager) -> None:
    issued = pairing.new_code()
    claimed = pairing.claim(issued.code, "Pixel", "phone")
    pending = pairing.pending()
    assert len(pending) == 1
    item = pending[0]
    assert item["pairingId"] == claimed.pairing_id
    assert item["verifyCode"] == claimed.verify_code
    # 一次性码不得出现在本机列表里
    assert issued.code not in str(item)


def test_pairing_renew(pairing: PairingManager, clock: Clock) -> None:
    issued = pairing.new_code()
    original_expiry = issued.expires_at
    clock.advance(200)
    renewed = pairing.renew(issued.pairing_id)
    assert renewed.expires_at > original_expiry
    assert renewed.code == issued.code
    pairing.claim(renewed.code, "Pixel", "phone")
