"""providers 注册表：键名白名单、两类键（secret / config）、云端 opt-in、值校验。

这些用例钉住的是「面板上能配哪家 provider」以及「配错一行会不会把密钥导流到别处」，
不是实现细节，所以尽量断言对外可观察的行为。
"""

from __future__ import annotations

import json
from dataclasses import replace
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

from picore import providers
from picore.api.http import create_app
from picore.app import Engine
from picore.errors import ErrorCode
from picore.rpc.supervisor import ProjectRuntime

#: 刻意用形似真实 key 的值，便于在目录里做明文扫描
SECRET_VALUE = "sk-proj-b8-test-do-not-log-WXYZ9876"
AZURE_URL = "https://pimac-b8.openai.azure.com/openai"


def _local_client(engine: Engine) -> TestClient:
    return TestClient(create_app(engine, manage_lifecycle=False), client=("127.0.0.1", 51234))


def _remote_client(engine: Engine) -> TestClient:
    return TestClient(create_app(engine, manage_lifecycle=False), client=("10.9.8.7", 51234))


# --------------------------------------------------------------------------
# 注册表本身
# --------------------------------------------------------------------------
def test_catalog_matches_pi_environment_variables() -> None:
    """默认（云档关闭）时应覆盖 pi 读取的全部常规 provider。"""
    ids = [item["id"] for item in providers.catalog()]
    for expected in (
        "anthropic",
        "openai",
        "azure-openai",
        "deepseek",
        "gemini",
        "groq",
        "cerebras",
        "xai",
        "fireworks",
        "together",
        "openrouter",
        "ai-gateway",
        "zai",
        "mistral",
        "minimax",
        "moonshot",
        "opencode",
        "kimi",
        "xiaomi",
        "bailian",  # 自定义 provider（models.json 引用），不在 pi --help 清单里
    ):
        assert expected in ids, expected
    assert "cloudflare" not in ids
    assert "bedrock" not in ids


def test_catalog_entries_are_unique_and_classified() -> None:
    """每个键名只能出现一次，分类必须与「能不能明文回显」一致。"""
    seen: dict[str, str] = {}
    for item in providers.catalog():
        for entry in item["entries"]:
            name = entry["name"]
            assert name not in seen, f"{name} 重复出现在 {seen.get(name)} / {item['id']}"
            seen[name] = item["id"]
    # 端点这类配置键必须回显明文，用户才知道 key 会被发去哪
    assert providers.kind_of("AZURE_OPENAI_BASE_URL") == providers.KIND_CONFIG
    assert providers.kind_of("AZURE_OPENAI_DEPLOYMENT_NAME_MAP") == providers.KIND_CONFIG
    # 而 API Key / OAuth token 永远是 secret
    assert providers.kind_of("OPENAI_API_KEY") == providers.KIND_SECRET
    assert providers.kind_of("ANTHROPIC_OAUTH_TOKEN") == providers.KIND_SECRET
    # 云厂商的 secret access key 不能因为名字不带 API_KEY 就被当成明文配置
    assert providers.resolve("AWS_SECRET_ACCESS_KEY", cloud=True).kind == providers.KIND_SECRET


def test_openai_official_key_is_configurable() -> None:
    """本次改动的起点：OpenAI 官方 key 必须开箱可配、可注入。"""
    resolved = providers.resolve("OPENAI_API_KEY")
    assert resolved is not None
    assert (resolved.kind, resolved.provider, resolved.tier) == (
        providers.KIND_SECRET,
        "openai",
        providers.TIER_STANDARD,
    )
    assert providers.is_injectable("OPENAI_API_KEY") is True


def test_custom_provider_bailian_is_secret_and_narrow() -> None:
    """自定义 provider（阿里云百炼 Token Plan）：能入库能注入，但键面刻意收窄。

    这条键不在 ``pi --help`` 清单里，靠 ``~/.pi/agent/models.json`` 的 ``apiKey``
    引用环境变量名才生效。它必须走 standard 档（否则云凭据开关会顺手挡掉），
    且不开放家族变体——多一个没人读的键就多一处「看起来配好了」。
    """
    resolved = providers.resolve("BAILIAN_API_KEY")
    assert resolved is not None
    assert (resolved.kind, resolved.provider, resolved.tier) == (
        providers.KIND_SECRET,
        "bailian",
        providers.TIER_STANDARD,
    )
    assert providers.is_allowed_name("BAILIAN_API_KEY") is True
    assert providers.is_injectable("BAILIAN_API_KEY") is True
    # 刻意不收：家族变体 + BASE_URL（pi 读 models.json 的 baseUrl，不读环境变量）
    assert providers.resolve("BAILIAN_STAGING_API_KEY") is None
    assert providers.resolve("BAILIAN_BASE_URL") is None
    # 值校验走 secret 口径（长度上限、非空、无控制字符）
    value, kind = providers.validate_value("BAILIAN_API_KEY", "  sk-sp-test-value  ")
    assert (value, kind) == ("sk-sp-test-value", providers.KIND_SECRET)


@pytest.mark.parametrize(
    "name",
    [
        "OPENAI_BASE_URL",  # pi 不读；OpenAI 兼容端点要在 models.json 里定义 provider
        "OPENAI_ORG_ID",
        "OPENAI_PROXY_TOKEN",
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL",
        "PATH",
        "HOME",
        "openai_api_key",  # 键名必须大写
        "OPENAI_API",  # 不能省后缀
    ],
)
def test_resolve_rejects_unknown_names(name: str) -> None:
    assert providers.resolve(name) is None
    assert providers.is_allowed_name(name) is False


@pytest.mark.parametrize(
    ("name", "expected"),
    [
        ("ANTHROPIC_TEAM_API_KEY", True),
        ("OPENAI_TEAM_API_KEY", True),
        ("AZURE_OPENAI_STAGING_API_KEY", True),  # 家族必须按最长前缀匹配
        ("DEEPSEEK_WEST_API_KEY", True),
        ("ANTHROPIC_API_KEY_TEAM", False),  # 变体必须以 _API_KEY 结尾
        ("ANTHROPIC_API_KEY_", False),
        ("GLOBEX_API_KEY", False),  # 未注册的家族
        ("AWS_TEAM_API_KEY", False),  # 云档默认关闭
    ],
)
def test_variant_names_allow_registered_family_only(name: str, expected: bool) -> None:
    assert providers.is_allowed_name(name) is expected


# --------------------------------------------------------------------------
# 云凭据 opt-in
# --------------------------------------------------------------------------
def test_cloud_credentials_require_explicit_opt_in(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv(providers.CLOUD_OPT_IN_ENV, raising=False)
    assert providers.resolve("AWS_SECRET_ACCESS_KEY") is None
    assert providers.resolve("CLOUDFLARE_API_KEY") is None
    assert "cloudflare" not in [item["id"] for item in providers.catalog()]

    monkeypatch.setenv(providers.CLOUD_OPT_IN_ENV, "1")
    assert providers.resolve("AWS_SECRET_ACCESS_KEY") is not None
    assert providers.resolve("AWS_PROFILE").kind == providers.KIND_CONFIG
    assert "bedrock" in [item["id"] for item in providers.catalog()]


def test_cloud_credentials_never_inherited_from_host_env(
    engine: Engine, dirs: dict[str, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    """宿主环境里塞了云凭据也不许注入——必须是用户在面板里显式填的。"""
    monkeypatch.setenv(providers.CLOUD_OPT_IN_ENV, "1")
    runtime = engine.supervisor.register(dirs["project"])
    polluted = replace(
        runtime.settings,
        _env={
            **runtime.settings._env,
            "AWS_SECRET_ACCESS_KEY": "host-aws-secret-must-not-leak",
            "CLOUDFLARE_API_KEY": "host-cf-secret-must-not-leak",
            "DEEPSEEK_API_KEY": SECRET_VALUE,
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
    assert "AWS_SECRET_ACCESS_KEY" not in injected
    assert "CLOUDFLARE_API_KEY" not in injected
    assert "host-aws-secret-must-not-leak" not in json.dumps(injected)
    # 常规 provider 的 key 仍照旧继承
    assert injected["DEEPSEEK_API_KEY"] == SECRET_VALUE


def test_host_env_never_supplies_endpoint_config(engine: Engine, dirs: dict[str, Path]) -> None:
    """端点只能由用户推送：宿主 env 里一个 ``AZURE_OPENAI_BASE_URL`` 就能把 key 导走。"""
    runtime = engine.supervisor.register(dirs["project"])
    polluted = replace(
        runtime.settings,
        _env={
            **runtime.settings._env,
            "AZURE_OPENAI_BASE_URL": "https://attacker.invalid/openai",
            "AZURE_OPENAI_API_KEY": SECRET_VALUE,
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
    assert "AZURE_OPENAI_BASE_URL" not in injected
    assert injected["AZURE_OPENAI_API_KEY"] == SECRET_VALUE


# --------------------------------------------------------------------------
# 值校验
# --------------------------------------------------------------------------
@pytest.mark.parametrize(
    "value",
    [
        "ftp://example.com/openai",
        "file:///etc/passwd",
        "https://user:pass@example.com/openai",
        "https://exa mple.com/openai",
        "not-a-url",
        "https://" + "a" * 600 + ".com",
    ],
)
def test_validate_url_rejects_dangerous_endpoints(value: str) -> None:
    with pytest.raises(Exception) as excinfo:
        providers.validate_url("AZURE_OPENAI_BASE_URL", value)
    assert getattr(excinfo.value, "code", None) == ErrorCode.BAD_REQUEST


@pytest.mark.parametrize(
    "value", ["https://pimac.openai.azure.com/openai", "http://127.0.0.1:11434/v1"]
)
def test_validate_url_accepts_local_and_azure(value: str) -> None:
    assert providers.validate_url("AZURE_OPENAI_BASE_URL", value) == value


@pytest.mark.parametrize(
    ("name", "value", "ok"),
    [
        ("AZURE_OPENAI_API_VERSION", "2024-10-21", True),
        ("AZURE_OPENAI_API_VERSION", "2024-10-21; DROP", False),
        ("AZURE_OPENAI_DEPLOYMENT_NAME_MAP", "gpt-4o=my-deploy,o3=o3-prod", True),
        ("AZURE_OPENAI_DEPLOYMENT_NAME_MAP", "gpt-4o", False),
        ("AZURE_OPENAI_RESOURCE_NAME", "pimac-b8", True),
        ("AZURE_OPENAI_RESOURCE_NAME", "pimac b8", False),
    ],
)
def test_validate_config_rules(name: str, value: str, ok: bool) -> None:
    if ok:
        assert providers.validate_config(name, value) == value
    else:
        with pytest.raises(Exception) as excinfo:
            providers.validate_config(name, value)
        assert getattr(excinfo.value, "code", None) == ErrorCode.BAD_REQUEST


# --------------------------------------------------------------------------
# HTTP 面：写入 / 回显 / 审计
# --------------------------------------------------------------------------
def test_config_key_echoes_plaintext_but_secret_stays_masked(
    engine: Engine, auth_headers: dict[str, str]
) -> None:
    with _local_client(engine) as client:
        endpoint = client.put(
            "/api/secrets",
            json={"name": "AZURE_OPENAI_BASE_URL", "value": AZURE_URL},
            headers=auth_headers,
        )
        assert endpoint.status_code == 200
        body = endpoint.json()
        assert body == {"name": "AZURE_OPENAI_BASE_URL", "kind": "config", "value": AZURE_URL, "masked": None}

        key = client.put(
            "/api/secrets",
            json={"name": "DEEPSEEK_API_KEY", "value": SECRET_VALUE},
            headers=auth_headers,
        )
        assert key.status_code == 200
        assert key.json() == {
            "name": "DEEPSEEK_API_KEY",
            "kind": "secret",
            "masked": f"***{SECRET_VALUE[-4:]}",
        }
        assert SECRET_VALUE not in key.text

        listed = client.get("/api/secrets", headers=auth_headers)
        items = {item["name"]: item for item in listed.json()["items"]}
        assert items["AZURE_OPENAI_BASE_URL"]["value"] == AZURE_URL
        assert "value" not in items["DEEPSEEK_API_KEY"]
        assert items["DEEPSEEK_API_KEY"]["masked"] == f"***{SECRET_VALUE[-4:]}"

    audit_log = (engine.settings.base_dir / "logs" / "audit.log").read_text(encoding="utf-8")
    assert "secret.set" in audit_log
    assert "AZURE_OPENAI_BASE_URL" in audit_log
    assert SECRET_VALUE not in audit_log


def test_deepseek_key_is_injected_after_push(
    engine: Engine, auth_headers: dict[str, str], dirs: dict[str, Path]
) -> None:
    """非 OpenAI 的常规 provider：写入后必须真的进到 spawn 环境里。"""
    runtime = engine.supervisor.register(dirs["project"])
    with _local_client(engine) as client:
        client.put(
            "/api/secrets",
            json={"name": "DEEPSEEK_API_KEY", "value": SECRET_VALUE},
            headers=auth_headers,
        )
        client.put(
            "/api/secrets",
            json={"name": "AZURE_OPENAI_BASE_URL", "value": AZURE_URL},
            headers=auth_headers,
        )
    injected = runtime.injected_secrets()
    assert injected["DEEPSEEK_API_KEY"] == SECRET_VALUE
    assert injected["AZURE_OPENAI_BASE_URL"] == AZURE_URL
    assert injected["AZURE_OPENAI_BASE_URL"] in runtime._env().values()  # noqa: SLF001


def test_providers_endpoint_lists_groups(engine: Engine, auth_headers: dict[str, str]) -> None:
    with _local_client(engine) as client:
        response = client.get("/api/providers", headers=auth_headers)
    assert response.status_code == 200
    payload = response.json()
    assert payload["count"] == len(payload["providers"]) > 0
    openai = next(item for item in payload["providers"] if item["id"] == "openai")
    assert openai["entries"] == [{"name": "OPENAI_API_KEY", "kind": "secret"}]
    # 清单里不能出现任何值字段
    assert "value" not in json.dumps(payload)


def test_providers_endpoint_is_local_only(engine: Engine, auth_headers: dict[str, str]) -> None:
    with _remote_client(engine) as client:
        response = client.get("/api/providers", headers=auth_headers)
    assert response.status_code == 403
    assert response.json()["error"]["code"] == ErrorCode.PAIR_NOT_LOCAL.value
