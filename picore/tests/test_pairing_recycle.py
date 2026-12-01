"""配对失败计数的语义与内存回收（评审 P2）。

两个靶点：
1. ``claim()`` 的失败计数原本是「给所有 created 加 1，再用 any() 遍历整个
   ``_pairings``（含历史 expired 对象）判定超限」——历史累计会把新码误杀；
2. ``_purge()`` 只改 ``state`` 不删对象，``_pairings`` 长期只增不减。

这里从行为侧锁定修正结果，不依赖实现细节（只看 attempts 归属、作废范围与字典大小）。
"""

from __future__ import annotations

from pathlib import Path

import pytest

from picore.config import StateStore
from picore.devices import DeviceRegistry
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
    return PairingManager(devices, clock=clock, ttl=300.0, approve_window=5.0, max_attempts=3)


def _code_for_managers(manager: PairingManager) -> str:
    return manager.new_code().code


# --------------------------------------------------------------------------
# 计数归属
# --------------------------------------------------------------------------
def test_attempts_only_count_against_the_current_code(pairing: PairingManager) -> None:
    first = pairing.new_code()

    with pytest.raises(PimacError) as excinfo:
        pairing.claim("deadbeef")
    assert excinfo.value.code is ErrorCode.PAIR_BAD_CODE
    assert first.attempts == 1

    # 生成新码后，计数从零开始，不继承上一条码的历史
    second = pairing.new_code()
    assert second.attempts == 0
    with pytest.raises(PimacError):
        pairing.claim("feedface")
    assert second.attempts == 1
    assert first.attempts == 1  # 旧对象不再被累加


def test_exhausted_code_is_voided_with_actionable_message(pairing: PairingManager) -> None:
    pairing.new_code()

    for _ in range(3):
        with pytest.raises(PimacError):
            pairing.claim("nope")

    # 第 4 次错误：码已作废，提示要重新生成
    with pytest.raises(PimacError) as excinfo:
        pairing.claim("nope")
    assert "作废" in str(excinfo.value)
    assert excinfo.value.code is ErrorCode.PAIR_BAD_CODE
    assert excinfo.value.details == {"attempts": 4, "maxAttempts": 3}


def test_voided_code_cannot_be_claimed_after_regen(pairing: PairingManager) -> None:
    pairing.new_code()
    for _ in range(4):
        with pytest.raises(PimacError):
            pairing.claim("nope")

    # 作废的码彻底失效（视同过期），并且不影响新码正常走通
    with pytest.raises(PimacError) as excinfo:
        pairing.claim("nope")
    assert excinfo.value.code is ErrorCode.PAIR_BAD_CODE

    fresh = pairing.new_code()
    claimed = pairing.claim(fresh.code, device_name="iPhone")
    assert claimed.state == "claimed"
    assert claimed.pairing_id == fresh.pairing_id


def test_stale_attempts_from_previous_codes_never_kill_a_new_code(devices: DeviceRegistry, clock: Clock) -> None:
    """回归：历史累计不应把新码判死。

    旧实现里 attempts 累加发生在 created 对象上，但判定用 ``any()`` 扫全池；
    只要历史对象带着超限计数，新码第一次输错就会被连带作废。
    """
    manager = PairingManager(devices, clock=clock, ttl=300.0, approve_window=5.0, max_attempts=2)

    # 第一轮：把码用到作废（attempts 会涨到 3）
    stale = manager.new_code()
    for _ in range(3):
        with pytest.raises(PimacError):
            manager.claim("bad")
    assert stale.attempts == 3

    # 第二轮：新码只错 1 次，就应仍是可用状态（attempts=1，未超限 2）
    fresh = manager.new_code()
    with pytest.raises(PimacError):
        manager.claim("bad")
    assert fresh.state == "created"
    assert fresh.attempts == 1

    # 而且仍然可以用正确的一次性码完成 claim
    claimed = manager.claim(fresh.code)
    assert claimed.state == "claimed"


# --------------------------------------------------------------------------
# 内存回收
# --------------------------------------------------------------------------
def test_final_pairings_are_pruned_after_retention(pairing: PairingManager, clock: Clock) -> None:
    code = pairing.new_code().code
    pairing.claim(code)
    manager_ids = len(pairing._pairings)  # noqa: SLF001 - 测试直接观测内部字典规模

    assert manager_ids == 1

    # 过期 → 终态，但仍在保留期内（给客户端读状态的窗口）
    clock.advance(301)
    pairing.status(next(iter(pairing._pairings)))  # 触发 _purge + _prune
    assert len(pairing._pairings) == 1  # noqa: SLF001

    # 再过保留期（ttl=300s）即被回收
    clock.advance(301)
    pairing.new_code()
    expired_left = [p for p in pairing._pairings.values() if p.state == "expired"]  # noqa: SLF001
    assert expired_left == []


def test_repeated_new_code_does_not_grow_without_bound(pairing: PairingManager, clock: Clock) -> None:
    for _ in range(40):
        pairing.new_code()
        clock.advance(120)  # 单条码 ttl=300s，这里跨越多个保留期
    # 保留期 = ttl，最多留下最近几条 + 当前活跃码，绝不会是 40 条
    assert len(pairing._pairings) <= 8  # noqa: SLF001


def test_max_pairings_is_a_hard_ceiling(devices: DeviceRegistry, clock: Clock) -> None:
    manager = PairingManager(devices, clock=clock, ttl=300.0, approve_window=5.0, max_pairings=5)
    # 时间不前移 → 都不会被保留期回收，只能靠上限兜底
    for _ in range(30):
        manager.new_code()
    assert len(manager._pairings) <= 5  # noqa: SLF001
    # 活跃码不被淘汰：仍可正常 claim
    active = manager._active_created()  # noqa: SLF001
    assert active is not None
    assert manager.claim(active.code).state == "claimed"


def test_prune_never_drops_an_active_claim(devices: DeviceRegistry, clock: Clock) -> None:
    manager = PairingManager(devices, clock=clock, ttl=300.0, approve_window=5.0, max_pairings=3)
    code = manager.new_code().code
    claimed = manager.claim(code)

    for _ in range(10):
        manager.new_code()  # 反复生成，制造压力

    # claimed 不是终态，上限淘汰只挑终态对象，因此它必须原样保留
    survivor = manager._pairings.get(claimed.pairing_id)  # noqa: SLF001
    assert survivor is not None
    assert survivor.state == "claimed"
