"""pi 版本门禁：``PI_VERSION_UNSUPPORTED`` 的解析规则与真实抛出点。

这部分此前只有错误码没有抛出点：``pi --version`` 的输出只进 ``/health`` 展示，
版本不对照样启动，故障最后表现成"对话永远 busy"。测试分两层：
- 纯函数层（``parse_version`` / ``is_supported`` / ``executable_prefix``）定规则边界；
- 端到端层用 ``FAKE_PI_VERSION`` 让 fake_pi 冒充一个过老的 pi，验证
  ``Supervisor.start()`` 真的会抛 503、落 ``last_error`` 并记一条审计。
"""

from __future__ import annotations

import sys
from pathlib import Path

import pytest

from fake_pi import fake_pi_path
from picore.config import Settings
from picore.errors import ErrorCode, PimacError
from picore.pi_version import (
    MIN_MINOR_0X,
    ensure_supported,
    executable_prefix,
    is_supported,
    parse_version,
    probe_version,
    requirement,
)


# --------------------------------------------------------------------------
# 纯函数
# --------------------------------------------------------------------------
@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("0.74.0", (0, 74, 0)),
        ("pi 0.74.1", (0, 74, 1)),
        ("0.74", (0, 74, 0)),
        ("fake-pi 1.0.0 (pi --mode rpc emulator)", (1, 0, 0)),
        ("v2.3.4-beta.1", (2, 3, 4)),
        ("", None),
        (None, None),
        ("no version here", None),
    ],
)
def test_parse_version(text: str | None, expected: tuple[int, int, int] | None) -> None:
    assert parse_version(text) == expected


@pytest.mark.parametrize(
    ("text", "ok"),
    [
        (f"0.{MIN_MINOR_0X}.0", True),  # 最低支持线本身要放行
        (f"0.{MIN_MINOR_0X - 1}.9", False),  # 差一个 minor 就拒
        ("1.0.0", True),  # PRD 要求支持 1.x
        ("1.9.9", True),
        ("2.0.0", False),  # 没实测过的大版本不冒险
        ("fake-pi 1.0.0 (pi --mode rpc emulator)", True),
        # 解析不出就放行：包装脚本 / 自编译版的版本串千奇百怪，
        # 凭一条正则解不出就拒绝启动，误伤面远大于收益。
        ("dev-build", True),
        (None, True),
    ],
)
def test_is_supported(text: str | None, ok: bool) -> None:
    assert is_supported(text) is ok


def test_executable_prefix_drops_mode_switch() -> None:
    # resolve_pi_argv 给的是 ["/path/pi", "--mode", "rpc"]，探版本时必须砍掉开关段，
    # 否则会变成 `pi --mode rpc --version`：真实 pi 会先按 rpc 模式起来。
    assert executable_prefix(["/usr/local/bin/pi", "--mode", "rpc"]) == ["/usr/local/bin/pi"]
    assert executable_prefix(["/usr/bin/python3", "/tmp/fake_pi.py", "--mode", "rpc"]) == [
        "/usr/bin/python3",
        "/tmp/fake_pi.py",
    ]
    assert executable_prefix(["--mode", "rpc"]) == []


def test_requirement_is_human_readable() -> None:
    assert "0.74" in requirement()


def test_probe_version_reads_fake_pi_output(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("FAKE_PI_VERSION", "0.80.1 (test)")
    # fake_pi 是 .py，没有可执行位；和 resolve_pi_argv 一样用当前解释器跑
    version = probe_version([sys.executable, fake_pi_path(), "--mode", "rpc"])
    assert version is not None and version.startswith("0.80.1")


def test_ensure_supported_rejects_old_version(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("FAKE_PI_VERSION", "0.10.0")
    with pytest.raises(PimacError) as excinfo:
        ensure_supported([sys.executable, fake_pi_path(), "--mode", "rpc"])
    error = excinfo.value
    assert error.code is ErrorCode.PI_VERSION_UNSUPPORTED
    assert error.http_status == 503
    assert error.details["version"] == "0.10.0"
    assert "0.74" in error.details["requirement"]


def test_ensure_supported_accepts_supported_version(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("FAKE_PI_VERSION", "0.74.2")
    assert ensure_supported([sys.executable, fake_pi_path(), "--mode", "rpc"]) == "0.74.2"


def test_ensure_supported_passes_through_when_probe_fails() -> None:
    # 探不到版本（pi 不存在 / --version 非零）不算版本问题：交给
    # PI_NOT_FOUND / PI_SPAWN_FAILED 报，门禁不越权。
    assert ensure_supported(["/nonexistent/pi-binary", "--mode", "rpc"], timeout=1.0) is None


# --------------------------------------------------------------------------
# 端到端：真的会在 spawn 之前拦住
# --------------------------------------------------------------------------
def test_supervisor_start_rejects_old_pi(
    env: dict[str, Path],
    dirs: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("FAKE_PI_VERSION", "0.10.0")
    from picore.app import Engine

    engine = Engine(Settings.from_env())
    engine.start()
    try:
        runtime = engine.supervisor.register(dirs["project"])
        with pytest.raises(PimacError) as excinfo:
            runtime.start()
        assert excinfo.value.code is ErrorCode.PI_VERSION_UNSUPPORTED
        # 拒绝之后状态要能让客户端读到原因，而不是停在 starting
        assert runtime.last_error == ErrorCode.PI_VERSION_UNSUPPORTED.value
        assert runtime.started is False
        assert runtime.spawn_count == 0, "门禁必须在 spawn 之前，不能先起进程再判版本"
        rejects = [e for e in engine.audit.tail(limit=50) if e.get("action") == "pi.version.reject"]
        assert rejects, "拒绝启动必须留审计，否则线上只看到 503 查不到原因"
        assert rejects[0].get("result") == "error"
    finally:
        engine.stop()


def test_supervisor_start_accepts_supported_pi(env: dict[str, Path], dirs: dict[str, Path]) -> None:
    from picore.app import Engine

    engine = Engine(Settings.from_env())
    engine.start()
    try:
        runtime = engine.supervisor.register(dirs["project"])
        runtime.start()
        try:
            assert runtime.started is True
            assert runtime.pi_version is not None
            assert is_supported(runtime.pi_version)
        finally:
            runtime.stop()
    finally:
        engine.stop()
