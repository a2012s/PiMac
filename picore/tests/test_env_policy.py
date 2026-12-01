"""P0-1：子进程环境白名单化。

评审意见的核心指控是：``process.py`` 里 ``env = {**os.environ, **self.env}``
让 pi 子进程原样继承宿主进程的全部环境变量，于是 PiCore 进程里的
``AWS_SECRET_ACCESS_KEY`` / ``GITHUB_TOKEN`` 会一路漏给 pi。

这里用三层测试把"漏"钉住：
1. 纯策略层：谁能过、谁被挡；
2. 组合层：显式注入（injected_secrets）与父环境白名单的优先级；
3. 真实子进程层：起一个真进程把自己的 environ 打出来，断言秘密确实不在里面。
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import pytest

from picore.envpolicy import build_child_env, describe_dropped, filter_parent_env, is_passthrough
from picore.rpc.process import PiProcess

SECRET_NAMES = [
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "GITHUB_TOKEN",
    "GH_TOKEN",
    "ANTHROPIC_API_KEY",
    "OPENAI_API_KEY",
    "DATABASE_URL",
    "npm_config__auth",
]

INJECTION_NAMES = [
    "NODE_OPTIONS",
    "PYTHONPATH",
    "PYTHONSTARTUP",
    "BASH_ENV",
    "LD_PRELOAD",
    "LD_LIBRARY_PATH",
    "DYLD_INSERT_LIBRARIES",
    "DYLD_LIBRARY_PATH",
]


# --------------------------------------------------------------------------
# 1. 策略层
# --------------------------------------------------------------------------
@pytest.mark.parametrize("name", ["PATH", "HOME", "SHELL", "USER", "TERM", "TMPDIR", "LANG"])
def test_passthrough_keeps_system_core(name: str) -> None:
    assert is_passthrough(name)


@pytest.mark.parametrize("name", ["LC_ALL", "LC_CTYPE", "XDG_CONFIG_HOME", "FAKE_PI_NO_UI"])
def test_passthrough_keeps_prefix_families(name: str) -> None:
    assert is_passthrough(name)


@pytest.mark.parametrize("name", SECRET_NAMES + INJECTION_NAMES)
def test_passthrough_blocks_secrets_and_injections(name: str) -> None:
    assert not is_passthrough(name)


def test_filter_reports_names_never_values() -> None:
    base = {
        "PATH": "/usr/bin:/bin",
        "HOME": "/Users/example",
        "GITHUB_TOKEN": "ghp_do_not_leak_me",
        "AWS_SECRET_ACCESS_KEY": "aws-do-not-leak-me",
    }
    kept, dropped = filter_parent_env(base)

    assert kept == {"PATH": "/usr/bin:/bin", "HOME": "/Users/example"}
    assert dropped == ["AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN"]
    # 日志里只能出现键名，值绝不能被序列化进任何输出
    assert "do-not-leak" not in json.dumps(kept) + json.dumps(dropped)
    assert "do-not-leak" not in describe_dropped(dropped)


def test_filter_reads_real_environ_by_default(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "from-real-environ")
    kept, dropped = filter_parent_env()
    assert "AWS_SECRET_ACCESS_KEY" not in kept
    assert "AWS_SECRET_ACCESS_KEY" in dropped


# --------------------------------------------------------------------------
# 2. 组合层：显式注入优先
# --------------------------------------------------------------------------
def test_explicit_injection_overrides_parent_blocklist() -> None:
    kept, dropped = build_child_env(
        {"ANTHROPIC_API_KEY": "sk-ant-injected-by-supervisor"},
        base={"PATH": "/bin", "ANTHROPIC_API_KEY": "sk-ant-parent-should-lose"},
    )
    # supervisor 通过 injected_secrets 显式给出的凭据必须放行，且覆盖父环境同名键
    assert kept["ANTHROPIC_API_KEY"] == "sk-ant-injected-by-supervisor"
    assert kept["PATH"] == "/bin"
    assert "ANTHROPIC_API_KEY" not in dropped


def test_overrides_cannot_reintroduce_blocked_parent_vars() -> None:
    kept, _ = build_child_env(
        {"PIMAC_PROJECT_PATH": "/tmp/project"},
        base={"PATH": "/bin", "NODE_OPTIONS": "--require /tmp/evil.js", "GITHUB_TOKEN": "ghp_x"},
    )
    assert kept == {"PATH": "/bin", "PIMAC_PROJECT_PATH": "/tmp/project"}


def test_describe_dropped_truncates_long_lists() -> None:
    names = [f"SECRET_{i}" for i in range(30)]
    text = describe_dropped(names, limit=5)
    assert "SECRET_0" in text
    assert "SECRET_29" not in text
    assert "+25" in text


# --------------------------------------------------------------------------
# 3. 真实子进程层：端到端证明不继承
# --------------------------------------------------------------------------
_SNAPSHOT = "import json, os; print(json.dumps(dict(os.environ)), flush=True)"


def _stderr(proc: PiProcess) -> str:
    tail = list(getattr(proc, "stderr_tail", []))[-20:]
    return "\n".join(tail)


def test_spawned_child_cannot_see_host_secrets(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "host-aws-secret-value")
    monkeypatch.setenv("GITHUB_TOKEN", "host-github-token-value")
    monkeypatch.setenv("NODE_OPTIONS", "--require /tmp/hijack.js")

    records: list[dict] = []
    proc = PiProcess(
        [sys.executable, "-c", _SNAPSHOT],
        cwd=tmp_path,
        env={"PIMAC_PROJECT_PATH": str(tmp_path)},
        ready_timeout=30.0,
        on_message=records.append,
    )
    proc.start()
    try:
        assert proc.wait_ready(timeout=30.0), _stderr(proc)
    finally:
        proc.stop()

    assert records, "子进程没有输出环境快照"
    child = records[0]
    assert isinstance(child, dict)

    # 显式注入的在
    assert child["PIMAC_PROJECT_PATH"] == str(tmp_path)
    # 系统必需的还在（否则 pi 自己也跑不起来）
    assert child.get("PATH"), "PATH 被误删，子进程将无法解析可执行文件"
    # 宿主的秘密一律不在
    for name in ("AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN", "NODE_OPTIONS"):
        assert name not in child, f"{name} 仍被继承给子进程"
    assert "host-aws-secret-value" not in json.dumps(child)
    assert "host-github-token-value" not in json.dumps(child)


def test_spawned_child_receives_whitelisted_overrides(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LC_MEASURE_KEEPS", "zz_ZZ.UTF-8")
    records: list[dict] = []
    proc = PiProcess(
        [sys.executable, "-c", _SNAPSHOT],
        cwd=tmp_path,
        env={"PIMAC_SERVER_VERSION": "0.2.0", "ANTHROPIC_API_KEY": "sk-ant-injected"},
        ready_timeout=30.0,
        on_message=records.append,
    )
    proc.start()
    try:
        assert proc.wait_ready(timeout=30.0), _stderr(proc)
    finally:
        proc.stop()

    child = records[0]
    assert child["PIMAC_SERVER_VERSION"] == "0.2.0"
    assert child["ANTHROPIC_API_KEY"] == "sk-ant-injected"
