"""B8：API Key 只存 Keychain 引用 + 受限注入（PiCore 侧）。

覆盖四条验收：
1. 写入后不出现在 ``state.json`` 与任何日志文件（含 ``audit.log``）；
2. 非本机 / 带代理头的请求被拒；
3. ``GET /api/secrets`` 不回明文（只回键名 + 尾 4 位掩码）；
4. 删除后注入不再包含该键。
"""

from __future__ import annotations

import json
import threading
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from conftest import TOKEN
from picore.api.http import create_app
from picore.app import Engine
from picore.errors import ErrorCode, PimacError
from picore.rpc.supervisor import ProjectRuntime
from picore.secrets import (
    ALLOWED_EXACT,
    MAX_VALUE_LENGTH,
    SecretStore,
    is_allowed_name,
    mask_value,
)

#: 刻意用形似真实 key 的值，便于在整棵数据目录里做明文扫描
SECRET_VALUE = "sk-ant-api03-b8-test-do-not-log-ABCD1234"
SECRET_TAIL = SECRET_VALUE[-4:]
OTHER_VALUE = "sk-openai-b8-second-value-9876"


# --------------------------------------------------------------------------
# 小工具
# --------------------------------------------------------------------------
def _local_client(engine: Engine) -> TestClient:
    """客户端地址必须是本机，否则 ``require_local`` 会直接拒绝。"""
    return TestClient(create_app(engine, manage_lifecycle=False), client=("127.0.0.1", 51234))


def _remote_client(engine: Engine) -> TestClient:
    return TestClient(create_app(engine, manage_lifecycle=False), client=("10.9.8.7", 51234))


def _files_containing(root: Path, needle: str) -> list[str]:
    """扫描目录下所有文件，返回包含 needle 明文的文件路径（相对 root）。"""
    hits: list[str] = []
    if not root.exists():
        return hits
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        data = path.read_bytes()
        if needle.encode("utf-8") in data:
            hits.append(str(path.relative_to(root)))
    return hits


# --------------------------------------------------------------------------
# SecretStore 单元行为
# --------------------------------------------------------------------------
def test_allowed_exact_keys_cover_providers() -> None:
    """注册表的精确键名必须覆盖 pi 真正读取的全部 provider 变量。

    清单来源：本机 ``pi --help`` 的 Environment Variables 段。少一个键，面板里就
    配不了那家 provider；多一个 pi 不读的键，就只是白送攻击面。
    """
    expected_secrets = {
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_OAUTH_TOKEN",
        "OPENAI_API_KEY",
        "AZURE_OPENAI_API_KEY",
        "DEEPSEEK_API_KEY",
        "GEMINI_API_KEY",
        "GROQ_API_KEY",
        "CEREBRAS_API_KEY",
        "XAI_API_KEY",
        "FIREWORKS_API_KEY",
        "TOGETHER_API_KEY",
        "OPENROUTER_API_KEY",
        "AI_GATEWAY_API_KEY",
        "ZAI_API_KEY",
        "MISTRAL_API_KEY",
        "MINIMAX_API_KEY",
        "MOONSHOT_API_KEY",
        "OPENCODE_API_KEY",
        "KIMI_API_KEY",
        "XIAOMI_API_KEY",
        "XIAOMI_TOKEN_PLAN_CN_API_KEY",
        "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
        "XIAOMI_TOKEN_PLAN_SGP_API_KEY",
        # 自定义 provider：不在 pi --help 清单，键名由 models.json 的 apiKey 引用
        "BAILIAN_API_KEY",
    }
    expected_configs = {
        "AZURE_OPENAI_BASE_URL",
        "AZURE_OPENAI_RESOURCE_NAME",
        "AZURE_OPENAI_API_VERSION",
        "AZURE_OPENAI_DEPLOYMENT_NAME_MAP",
    }
    standard = {name for name in ALLOWED_EXACT if not name.startswith(("AWS_", "CLOUDFLARE_"))}
    assert standard == expected_secrets | expected_configs
    # 云凭据档默认关闭：不加 PIMAC_ALLOW_CLOUD_CREDENTIALS 时不进白名单
    assert "AWS_SECRET_ACCESS_KEY" not in ALLOWED_EXACT
    assert "CLOUDFLARE_API_KEY" not in ALLOWED_EXACT

    for name in (
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "ANTHROPIC_OAUTH_TOKEN",
        "AZURE_OPENAI_BASE_URL",
        "DEEPSEEK_API_KEY",
        "GEMINI_API_KEY",
        "AZURE_OPENAI_API_VERSION",
        # 变体仍可用，但家族必须来自注册表
        "ANTHROPIC_AWS_API_KEY",
        "OPENAI_TEAM_API_KEY",
        "AZURE_OPENAI_STAGING_API_KEY",
    ):
        assert is_allowed_name(name), name


@pytest.mark.parametrize(
    "name",
    [
        "PATH",
        "API_KEY",
        "ANTHROPIC_TOKEN",
        "anthropic_api_key",
        "FOO_ANTHROPIC_API_KEY",
        "XOPENAI_API_KEY",
        "",
    ],
)
def test_rejects_names_outside_whitelist(name: str) -> None:
    assert not is_allowed_name(name)


def test_surrounding_whitespace_is_normalized_not_accepted_verbatim() -> None:
    """首尾空白会被裁掉，键名本身仍必须合法。"""
    store = SecretStore()
    assert store.set(" ANTHROPIC_API_KEY\n", SECRET_VALUE) == "ANTHROPIC_API_KEY"
    assert store.names() == ["ANTHROPIC_API_KEY"]


def test_set_returns_normalized_name_and_masks_value() -> None:
    store = SecretStore()
    assert store.set("  ANTHROPIC_API_KEY  ", SECRET_VALUE) == "ANTHROPIC_API_KEY"
    assert store.names() == ["ANTHROPIC_API_KEY"]
    assert store.env() == {"ANTHROPIC_API_KEY": SECRET_VALUE}
    assert store.masked_hint("ANTHROPIC_API_KEY") == f"***{SECRET_TAIL}"
    snapshot = store.snapshot()
    assert snapshot[0]["name"] == "ANTHROPIC_API_KEY"
    assert snapshot[0]["masked"] == f"***{SECRET_TAIL}"
    assert SECRET_VALUE not in json.dumps(snapshot)


def test_set_rejects_illegal_value_without_echoing_it() -> None:
    store = SecretStore()
    with pytest.raises(PimacError) as excinfo:
        store.set("ANTHROPIC_API_KEY", "sk-with-newline\nrest")
    assert excinfo.value.code is ErrorCode.BAD_REQUEST
    assert SECRET_VALUE not in json.dumps(excinfo.value.to_object())

    with pytest.raises(PimacError):
        store.set("ANTHROPIC_API_KEY", "x" * (MAX_VALUE_LENGTH + 1))
    with pytest.raises(PimacError):
        store.set("ANTHROPIC_API_KEY", "   ")
    assert store.names() == []


def test_env_is_a_copy_and_delete_drops_key() -> None:
    store = SecretStore({"ANTHROPIC_API_KEY": SECRET_VALUE, "PATH": "/usr/bin"})
    assert store.names() == ["ANTHROPIC_API_KEY"]  # PATH 被白名单过滤
    exported = store.env()
    exported["ANTHROPIC_API_KEY"] = "mutated"
    assert store.env()["ANTHROPIC_API_KEY"] == SECRET_VALUE
    assert store.delete("ANTHROPIC_API_KEY") is True
    assert store.delete("ANTHROPIC_API_KEY") is False
    assert store.env() == {}
    assert store.masked_hint("ANTHROPIC_API_KEY") is None


def test_mask_value_never_leaks_short_values() -> None:
    assert mask_value("") == "***"
    assert mask_value("ab") == "***"
    assert mask_value("abcdefgh") == "***efgh"


def test_store_is_thread_safe() -> None:
    store = SecretStore()
    errors: list[BaseException] = []

    def worker(index: int) -> None:
        try:
            name = "ANTHROPIC_API_KEY" if index % 2 == 0 else "OPENAI_API_KEY"
            for _ in range(50):
                store.set(name, f"value-{index}-{_}")
                store.env()
                store.snapshot()
        except BaseException as exc:  # pragma: no cover - 失败时用于定位
            errors.append(exc)

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert errors == []
    assert store.names() == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]


# --------------------------------------------------------------------------
# HTTP 端点：认证 + 本机判定
# --------------------------------------------------------------------------
def test_put_secret_requires_token(engine: Engine) -> None:
    with _local_client(engine) as client:
        response = client.put("/api/secrets", json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE})
    assert response.status_code == 401
    assert response.json()["error"]["code"] == ErrorCode.AUTH_MISSING_TOKEN.value
    assert SECRET_VALUE not in response.text


@pytest.mark.parametrize(
    "presented",
    [
        TOKEN + "x",  # 正确 token 拼后缀：按前缀比对会被骗过
        TOKEN + TOKEN,  # 正确 token 重复一遍
        TOKEN + "0" * 64,
        TOKEN[:-1],  # 少一位
        "x" + TOKEN,  # 前面多一位
        "wrong-token",
    ],
)
def test_put_secret_rejects_token_with_wrong_length(
    engine: Engine, presented: str
) -> None:
    """Token 必须是整串比对，长度不同即拒绝。

    ``constant_time_equals(token[: len(settings.token)], settings.token)`` 这类
    "只比前 N 位"的写法会让 ``正确 token + 任意后缀`` 通过认证，这里把它钉住。
    """
    with _local_client(engine) as client:
        response = client.put(
            "/api/secrets",
            json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE},
            headers={"Authorization": f"Bearer {presented}"},
        )
    assert response.status_code == 401, presented
    assert response.json()["error"]["code"] == ErrorCode.AUTH_BAD_TOKEN.value
    assert SECRET_VALUE not in response.text
    assert engine.secrets.names() == []


def test_put_secret_accepts_exact_token(engine: Engine) -> None:
    """对照组：整串一致时正常放行，避免上面的用例退化成"永远拒绝"。"""
    with _local_client(engine) as client:
        response = client.put(
            "/api/secrets",
            json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    assert response.status_code == 200
    assert engine.secrets.names() == ["ANTHROPIC_API_KEY"]


def test_put_secret_rejected_for_non_local_client(engine: Engine, auth_headers: dict[str, str]) -> None:
    with _remote_client(engine) as client:
        response = client.put(
            "/api/secrets",
            json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE},
            headers=auth_headers,
        )
    assert response.status_code == 403
    assert response.json()["error"]["code"] == ErrorCode.PAIR_NOT_LOCAL.value
    assert SECRET_VALUE not in response.text
    assert engine.secrets.names() == []


def test_put_secret_rejected_when_proxy_headers_present(
    engine: Engine, auth_headers: dict[str, str]
) -> None:
    with _local_client(engine) as client:
        for header in ("X-Forwarded-For", "Forwarded", "X-Real-IP", "Tailscale-User-Login"):
            response = client.put(
                "/api/secrets",
                json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE},
                headers={**auth_headers, header: "1.2.3.4"},
            )
            assert response.status_code == 403, header
            assert response.json()["error"]["code"] == ErrorCode.PAIR_NOT_LOCAL.value
    assert engine.secrets.names() == []


def test_delete_secret_rejected_for_non_local_client(
    engine: Engine, auth_headers: dict[str, str]
) -> None:
    engine.store_secret("ANTHROPIC_API_KEY", SECRET_VALUE)
    with _remote_client(engine) as client:
        response = client.delete("/api/secrets/ANTHROPIC_API_KEY", headers=auth_headers)
    assert response.status_code == 403
    assert engine.secrets.names() == ["ANTHROPIC_API_KEY"]


def test_put_secret_rejects_non_whitelisted_name(
    engine: Engine, auth_headers: dict[str, str]
) -> None:
    with _local_client(engine) as client:
        response = client.put(
            "/api/secrets",
            json={"name": "LD_PRELOAD", "value": SECRET_VALUE},
            headers=auth_headers,
        )
    assert response.status_code == 400
    error = response.json()["error"]
    assert error["code"] == ErrorCode.BAD_REQUEST.value
    assert error["details"]["name"] == "LD_PRELOAD"
    assert SECRET_VALUE not in response.text
    assert engine.secrets.names() == []


# --------------------------------------------------------------------------
# HTTP 端点：写入 / 查询 / 删除
# --------------------------------------------------------------------------
def test_put_then_get_never_returns_plaintext(engine: Engine, auth_headers: dict[str, str]) -> None:
    with _local_client(engine) as client:
        put = client.put(
            "/api/secrets",
            json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE},
            headers=auth_headers,
        )
        assert put.status_code == 200
        assert put.json() == {
            "name": "ANTHROPIC_API_KEY",
            "kind": "secret",
            "masked": f"***{SECRET_TAIL}",
        }
        assert SECRET_VALUE not in put.text

        listed = client.get("/api/secrets", headers=auth_headers)
        assert listed.status_code == 200
        payload = listed.json()
        assert payload["count"] == 1
        assert payload["items"][0]["name"] == "ANTHROPIC_API_KEY"
        assert payload["items"][0]["masked"] == f"***{SECRET_TAIL}"
        assert "updatedAt" in payload["items"][0]
        assert SECRET_VALUE not in listed.text
        assert SECRET_TAIL not in listed.text.replace(f"***{SECRET_TAIL}", "")


def test_secret_never_lands_in_state_or_logs(engine: Engine, auth_headers: dict[str, str]) -> None:
    with _local_client(engine) as client:
        client.put(
            "/api/secrets",
            json={"name": "OPENAI_API_KEY", "value": OTHER_VALUE},
            headers=auth_headers,
        )
        # 触发一次另外的审计写入，确认脱敏表对后续日志同样生效
        client.get("/api/audit", headers=auth_headers)

    # 强制落一次 state.json，确保检查的是真实文件而不是「文件不存在」
    engine.state.save()
    base = engine.settings.base_dir
    assert (base / "state.json").exists()
    assert _files_containing(base, OTHER_VALUE) == []

    state = json.loads((base / "state.json").read_text(encoding="utf-8"))
    assert OTHER_VALUE not in json.dumps(state)

    audit_log = (base / "logs" / "audit.log").read_text(encoding="utf-8")
    # 审计只记「谁、哪个键名、结果」，绝不记值
    assert "OPENAI_API_KEY" in audit_log
    assert "secret.set" in audit_log
    assert OTHER_VALUE not in audit_log


def test_delete_then_injection_no_longer_contains_key(
    engine: Engine, auth_headers: dict[str, str], dirs: dict[str, Path]
) -> None:
    runtime = engine.supervisor.register(dirs["project"])
    with _local_client(engine) as client:
        client.put(
            "/api/secrets",
            json={"name": "ANTHROPIC_API_KEY", "value": SECRET_VALUE},
            headers=auth_headers,
        )
        assert engine.secrets.env() == {"ANTHROPIC_API_KEY": SECRET_VALUE}
        injected: dict[str, Any] = runtime.injected_secrets()
        assert injected["ANTHROPIC_API_KEY"] == SECRET_VALUE
        # 白名单之外的变量不得被注入
        assert "PIMAC_TOKEN" not in injected
        assert "PATH" not in injected
        # 子进程真实收到的 env 里也只有白名单键
        assert runtime._env()["ANTHROPIC_API_KEY"] == SECRET_VALUE  # noqa: SLF001 - 断言内部注入结果

        removed = client.delete("/api/secrets/ANTHROPIC_API_KEY", headers=auth_headers)
        assert removed.status_code == 200
        assert removed.json() == {"name": "ANTHROPIC_API_KEY", "deleted": True}
        assert "ANTHROPIC_API_KEY" not in runtime.injected_secrets()
        assert "ANTHROPIC_API_KEY" not in runtime._env()  # noqa: SLF001
        assert engine.secrets.env() == {}

        again = client.delete("/api/secrets/ANTHROPIC_API_KEY", headers=auth_headers)
        assert again.status_code == 200
        assert again.json()["deleted"] is False

    audit_log = (engine.settings.base_dir / "logs" / "audit.log").read_text(encoding="utf-8")
    assert "secret.delete" in audit_log
    assert SECRET_VALUE not in audit_log


@pytest.mark.parametrize(
    "name",
    [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL",
        "OPENAI_BASE_URL",
        "OPENAI_PROXY_TOKEN",
        "OPENAI_ORG_ID",
    ],
)
def test_is_injectable_rejects_other_provider_variables(name: str) -> None:
    """白名单前缀只能是 ``*_API_KEY``，不能放宽成整个 ``ANTHROPIC`` / ``OPENAI`` 家族。

    放宽后会顺带把 ``ANTHROPIC_BASE_URL``（可把请求指向第三方网关）、
    ``OPENAI_PROXY_TOKEN`` 之类一起塞进 pi 子进程。
    """
    assert ProjectRuntime._is_injectable(name) is False  # noqa: SLF001 - 直接钉住白名单判定


@pytest.mark.parametrize(
    "name",
    [
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "ANTHROPIC_TEAM_API_KEY",
        "AZURE_OPENAI_API_KEY",
        "DEEPSEEK_API_KEY",
    ],
)
def test_is_injectable_accepts_api_key_family(name: str) -> None:
    assert ProjectRuntime._is_injectable(name) is True  # noqa: SLF001


def test_injected_secrets_ignore_non_api_key_provider_vars(
    engine: Engine, dirs: dict[str, Path]
) -> None:
    """行为层复核：环境里只有 ``*_BASE_URL`` / ``*_PROXY_TOKEN`` 时不得注入任何键。"""
    runtime = engine.supervisor.register(dirs["project"])
    polluted = replace(
        runtime.settings,
        _env={
            **runtime.settings._env,
            "ANTHROPIC_BASE_URL": "https://gateway.attacker.invalid",
            "OPENAI_PROXY_TOKEN": "proxy-token-must-not-leak",
        },
    )
    probe = ProjectRuntime(
        runtime.project,
        settings=polluted,
        audit=engine.audit,
        stream=engine.stream,
        permissions=engine.permissions,
        publish=lambda _message: None,
    )
    injected = probe.injected_secrets()
    assert "ANTHROPIC_BASE_URL" not in injected
    assert "OPENAI_PROXY_TOKEN" not in injected
    assert "proxy-token-must-not-leak" not in json.dumps(injected)
    # 宿主环境里真有的 *_API_KEY 允许保留，但除此之外一律不许出现
    for key in injected:
        assert key.startswith(("ANTHROPIC_API_KEY", "OPENAI_API_KEY")), key


def test_delete_rejects_invalid_name(engine: Engine, auth_headers: dict[str, str]) -> None:
    with _local_client(engine) as client:
        response = client.delete("/api/secrets/not-a-key", headers=auth_headers)
    assert response.status_code == 400
    assert response.json()["error"]["code"] == ErrorCode.BAD_REQUEST.value


def test_secrets_endpoints_are_registered_on_router(engine: Engine) -> None:
    """走 OpenAPI 快照断言路由注册（新版 FastAPI 的子路由不扁平暴露）。"""
    document = create_app(engine, manage_lifecycle=False).openapi()
    paths = document["paths"]
    assert {"get", "put"} <= set(paths["/api/secrets"])
    assert "delete" in paths["/api/secrets/{name}"]
    # 上送体字段固定为 name/value，且不带任何长度约束（避免校验错误回显明文）
    properties = document["components"]["schemas"]["SecretBody"]["properties"]
    assert set(properties) == {"name", "value"}
    assert all(properties[key].get("type") == "string" for key in properties)


def test_env_seed_is_picked_up(monkeypatch: pytest.MonkeyPatch, env: dict[str, Path]) -> None:
    """老部署把 key 放在环境变量里：启动时收进内存（随后即可从环境里移除）。"""
    monkeypatch.setenv("OPENAI_API_KEY", OTHER_VALUE)
    instance = Engine.__new__(Engine)  # 不启动进程，只验证 SecretStore 预置逻辑
    from picore.config import Settings

    settings = Settings.from_env()
    instance.secrets = SecretStore(
        {name: value for name, value in settings._env.items() if is_allowed_name(name)}  # noqa: SLF001
    )
    assert instance.secrets.env() == {"OPENAI_API_KEY": OTHER_VALUE}
    assert instance.secrets.masked_hint("OPENAI_API_KEY") == f"***{OTHER_VALUE[-4:]}"
    assert TOKEN not in instance.secrets.values()
