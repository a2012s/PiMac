"""安全原语与配置：路径 realpath 校验、代理头判定、Origin、脱敏、原子写。"""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from picore.config import Settings, StateStore, atomic_write_text
from picore.errors import ErrorCode, PimacError
from picore.security import (
    check_origin,
    constant_time_equals,
    enforce_origin,
    ensure_within,
    has_proxy_headers,
    is_local_host,
    redact,
    request_is_local,
    resolve_project_relative,
    to_posix_relative,
)

LOCAL_HOSTS = {"127.0.0.1", "::1", "localhost"}


# --------------------------------------------------------------------------
# 常数时间比较 / 脱敏
# --------------------------------------------------------------------------
def test_constant_time_equals() -> None:
    assert constant_time_equals("abc", "abc")
    assert not constant_time_equals("abc", "abd")
    assert not constant_time_equals(None, "abc")
    assert not constant_time_equals("", "abc")
    assert constant_time_equals("", "")


def test_redact_hides_secrets() -> None:
    token = "sk-super-secret-token"
    text = f"Authorization: Bearer {token} and {token}"
    cleaned = redact(text, [token])
    assert token not in cleaned
    assert "***" in cleaned


# --------------------------------------------------------------------------
# 本机与代理头（评审修正 B1）
# --------------------------------------------------------------------------
def test_is_local_host() -> None:
    assert is_local_host("127.0.0.1", LOCAL_HOSTS)
    assert is_local_host("::1", LOCAL_HOSTS)
    assert not is_local_host("192.168.1.9", LOCAL_HOSTS)
    assert not is_local_host(None, LOCAL_HOSTS)


@pytest.mark.parametrize(
    "header",
    [
        "x-forwarded-for",
        "forwarded",
        "x-real-ip",
        "tailscale-user-login",
        "X-Forwarded-For",
    ],
)
def test_proxy_headers_downgrade_to_remote(header: str) -> None:
    assert has_proxy_headers({header: "1.2.3.4"})
    # 即使来源地址是本机，只要带代理头就一律视为非本机
    assert not request_is_local("127.0.0.1", {header: "1.2.3.4"}, LOCAL_HOSTS)


def test_request_is_local_without_proxy_headers() -> None:
    assert request_is_local("127.0.0.1", {}, LOCAL_HOSTS)
    assert not request_is_local("10.0.0.7", {}, LOCAL_HOSTS)


# --------------------------------------------------------------------------
# Origin 校验
# --------------------------------------------------------------------------
def test_check_origin() -> None:
    assert check_origin(None) is True  # 非浏览器客户端没有 Origin
    assert check_origin("http://127.0.0.1:8787", port=8787) is True
    assert check_origin("http://localhost:8787", port=8787) is True
    assert check_origin("https://evil.example.com", port=8787) is False
    assert check_origin("http://127.0.0.1:9999", port=8787) is False
    assert check_origin("http://my-mac.tailnet.ts.net:8787", allowed=["my-mac.tailnet.ts.net"]) is True


def test_enforce_origin_raises() -> None:
    enforce_origin("http://127.0.0.1:8787", port=8787)
    with pytest.raises(PimacError) as excinfo:
        enforce_origin("https://evil.example.com", port=8787)
    assert excinfo.value.code is ErrorCode.ORIGIN_REJECTED


# --------------------------------------------------------------------------
# 路径 realpath 校验（FR-504）
# --------------------------------------------------------------------------
def test_ensure_within_accepts_inside(tmp_path: Path) -> None:
    root = (tmp_path / "project").resolve()
    root.mkdir()
    target = root / "src" / "main.py"
    target.parent.mkdir()
    target.write_text("print(1)", encoding="utf-8")
    assert ensure_within(root, target.resolve()) == target.resolve()


def test_ensure_within_rejects_outside(tmp_path: Path) -> None:
    root = (tmp_path / "project").resolve()
    root.mkdir()
    outside = (tmp_path / "outside.txt").resolve()
    outside.write_text("boom", encoding="utf-8")
    with pytest.raises(PimacError) as excinfo:
        ensure_within(root, outside)
    assert excinfo.value.code is ErrorCode.PATH_ESCAPE


def test_ensure_within_rejects_symlink_escape(tmp_path: Path) -> None:
    root = (tmp_path / "project").resolve()
    root.mkdir()
    secret = (tmp_path / "secret.txt").resolve()
    secret.write_text("top secret", encoding="utf-8")
    link = root / "link.txt"
    link.symlink_to(secret)
    with pytest.raises(PimacError) as excinfo:
        ensure_within(root, link.resolve())
    assert excinfo.value.code is ErrorCode.PATH_ESCAPE


@pytest.mark.parametrize("relative", ["../outside.txt", "..", "/etc/passwd", "src/../../x"])
def test_resolve_project_relative_rejects_escape(tmp_path: Path, relative: str) -> None:
    root = (tmp_path / "project").resolve()
    root.mkdir()
    with pytest.raises(PimacError) as excinfo:
        resolve_project_relative(root, relative)
    assert excinfo.value.code is ErrorCode.PATH_ESCAPE


def test_resolve_project_relative_and_posix_roundtrip(tmp_path: Path) -> None:
    root = (tmp_path / "project").resolve()
    (root / "pkg").mkdir(parents=True)
    (root / "pkg" / "a.py").write_text("x = 1\n", encoding="utf-8")
    resolved = resolve_project_relative(root, "pkg/a.py")
    assert resolved == (root / "pkg" / "a.py")
    assert to_posix_relative(root, resolved) == "pkg/a.py"


# --------------------------------------------------------------------------
# 配置
# --------------------------------------------------------------------------
def test_settings_from_env(env, dirs) -> None:
    settings = Settings.from_env()
    assert settings.host == "127.0.0.1"
    assert settings.port == 8787
    assert settings.token == "test-token-0123456789"
    assert settings.base_dir == dirs["base"]
    assert settings.effective_sessions_root == dirs["sessions"]
    assert settings.readonly is False


def test_settings_readonly_when_token_off(monkeypatch: pytest.MonkeyPatch, env) -> None:
    monkeypatch.setenv("PI_WEB_TOKEN", "off")
    settings = Settings.from_env()
    assert settings.readonly is True


def test_resolve_pi_argv_uses_pi_bin(env) -> None:
    settings = Settings.from_env()
    argv = settings.resolve_pi_argv()
    assert argv[-2:] == ["--mode", "rpc"]
    assert any(item.endswith("fake_pi.py") for item in argv)


def test_resolve_pi_argv_missing_bin(monkeypatch: pytest.MonkeyPatch, env, dirs) -> None:
    monkeypatch.setenv("PI_BIN", str(dirs["base"] / "no-such-pi"))
    monkeypatch.setenv("PATH", "/usr/bin:/bin")
    settings = Settings.from_env()
    with pytest.raises(PimacError) as excinfo:
        settings.resolve_pi_argv()
    assert excinfo.value.code is ErrorCode.PI_NOT_FOUND


def test_atomic_write_keeps_backup(tmp_path: Path) -> None:
    target = tmp_path / "settings.json"
    atomic_write_text(target, '{"a": 1}\n')
    atomic_write_text(target, '{"a": 2}\n')
    assert target.read_text(encoding="utf-8") == '{"a": 2}\n'
    backup = tmp_path / "settings.json.bak"
    assert backup.exists()
    assert backup.read_text(encoding="utf-8") == '{"a": 1}\n'
    assert oct(target.stat().st_mode & 0o777) == "0o600"


def test_state_store_never_persists_token(tmp_path: Path) -> None:
    store = StateStore(tmp_path / "state.json")
    store.update(lambda data: data.update({"token": "abc", "deviceToken": "x", "projects": []}))
    raw = (tmp_path / "state.json").read_text(encoding="utf-8")
    assert "abc" not in raw
    assert "deviceToken" not in raw
    assert os.stat(tmp_path / "state.json").st_mode & 0o777 == 0o600
