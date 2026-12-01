"""B8 补充：key 录入后的"测试连接"（探活）。

覆盖四件事：
1. 状态码 → 结论的映射（200 / 401 / 429 / 404 / 5xx / 网络不通）；
2. 密钥只出现在请求里，不出现在返回体、审计、日志文件里；
3. 端点只来自常量表 —— 客户端塞 URL 进来也无效（无 SSRF 面）；
4. HTTP 层三闸门：token、本机直连、只读模式。

所有网络请求都打桩，测试不真的联网。
"""

from __future__ import annotations

import urllib.error
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from conftest import TOKEN
from picore.api.http import create_app
from picore.app import Engine
from picore.config import Settings
from picore.probes import PROBE_TARGETS, SKIPPED, run_probe
from picore.providers import PROVIDERS

#: 形似真实 key，便于在返回体与数据目录里做明文扫描
PROBE_KEY = "sk-ant-api03-b8-probe-do-not-log-WXYZ9876"


class _FakeResponse:
    """最小 HTTP 响应替身。"""

    def __init__(self, status: int, body: bytes = b"") -> None:
        self.status = status
        self._body = body

    def read(self, size: int | None = None) -> bytes:
        return self._body

    def __enter__(self) -> "_FakeResponse":
        return self

    def __exit__(self, *exc: object) -> bool:
        return False


class _FakeOpener:
    """替身 opener：记录请求，按预设抛错或返回响应。"""

    def __init__(self, *, status: int = 200, body: bytes = b"", error: Exception | None = None) -> None:
        self._status = status
        self._body = body
        self._error = error
        self.requests: list[Any] = []

    def open(self, request: Any, timeout: float | None = None) -> _FakeResponse:
        self.requests.append(request)
        if self._error is not None:
            raise self._error
        return _FakeResponse(self._status, self._body)


@pytest.fixture()
def opener(monkeypatch: pytest.MonkeyPatch):
    """把 ``probes`` 里的 opener 工厂换成可编排的替身。"""

    state: dict[str, Any] = {"current": _FakeOpener()}

    def _build() -> _FakeOpener:
        return state["current"]

    def _install(**kwargs: Any) -> _FakeOpener:
        state["current"] = _FakeOpener(**kwargs)
        return state["current"]

    monkeypatch.setattr("picore.probes.urllib.request.build_opener", lambda *a, **k: _build())
    return _install


# --------------------------------------------------------------------------
# 端点表
# --------------------------------------------------------------------------
def test_every_provider_is_either_probed_or_explained() -> None:
    """22 个 provider 一个都不能漏：要么有探活端点，要么写明为什么没有。"""
    ids = {provider.id for provider in PROVIDERS}
    unexplained = [pid for pid in ids if pid not in PROBE_TARGETS and pid not in SKIPPED]
    assert unexplained == []


def test_probe_targets_are_https_and_belong_to_registry() -> None:
    ids = {provider.id for provider in PROVIDERS}
    for provider_id, target in PROBE_TARGETS.items():
        assert provider_id in ids, f"{provider_id} 不在 provider 注册表里"
        assert target.url.startswith("https://"), f"{provider_id} 的端点不是 https"


def test_probe_targets_have_no_placeholder() -> None:
    """端点里不许留 {ACCOUNT_ID} 这类占位符，否则请求必错。"""
    for provider_id, target in PROBE_TARGETS.items():
        assert "{" not in target.url and "}" not in target.url, provider_id


# --------------------------------------------------------------------------
# 判定口径
# --------------------------------------------------------------------------
def test_probe_verified_on_200(opener) -> None:
    opener(status=200, body=b'{"data": [{"id": "a"}, {"id": "b"}]}')
    result = run_probe("OPENAI_API_KEY", PROBE_KEY)
    assert result["outcome"] == "verified"
    assert result["ok"] is True
    assert result["keyVerified"] is True
    assert result["status"] == 200
    assert "2 个模型" in result["message"]
    assert result["provider"] == "openai"


def test_probe_unauthorized_on_401(opener) -> None:
    opener(error=urllib.error.HTTPError("https://api.openai.com/v1/models", 401, "Unauthorized", {}, None))
    result = run_probe("OPENAI_API_KEY", PROBE_KEY)
    assert result["outcome"] == "unauthorized"
    assert result["ok"] is False
    assert result["keyVerified"] is False
    assert "401" in result["message"]


def test_probe_rate_limited_on_429(opener) -> None:
    opener(error=urllib.error.HTTPError("https://api.openai.com/v1/models", 429, "Too Many", {}, None))
    result = run_probe("OPENAI_API_KEY", PROBE_KEY)
    assert result["outcome"] == "rate_limited"
    # 429 说明认证已经过了，key 本身是有效的
    assert result["keyVerified"] is True
    assert result["ok"] is True


def test_probe_no_models_api_on_404(opener) -> None:
    opener(error=urllib.error.HTTPError("https://api.moonshot.cn/v1/models", 404, "Not Found", {}, None))
    result = run_probe("MOONSHOT_API_KEY", PROBE_KEY)
    assert result["outcome"] == "no_models_api"
    assert result["keyVerified"] is False
    assert "判定不了" in result["message"]


def test_probe_server_error_on_500(opener) -> None:
    opener(error=urllib.error.HTTPError("https://api.openai.com/v1/models", 500, "Boom", {}, None))
    result = run_probe("OPENAI_API_KEY", PROBE_KEY)
    assert result["outcome"] == "server_error"
    assert result["ok"] is False


def test_probe_unreachable_on_urlerror(opener) -> None:
    opener(error=urllib.error.URLError("nodename nor servname provided"))
    result = run_probe("OPENAI_API_KEY", PROBE_KEY)
    assert result["outcome"] == "unreachable"
    assert result["ok"] is False
    assert "连不上" in result["message"]


def test_probe_blocked_on_redirect(opener) -> None:
    """重定向必须被掐掉，不能带着 Authorization 头跟过去。"""
    opener(error=urllib.error.HTTPError("https://api.openai.com/v1/models", 302, "Found", {}, None))
    result = run_probe("OPENAI_API_KEY", PROBE_KEY)
    assert result["outcome"] == "blocked"
    assert result["ok"] is False


def test_probe_unsupported_providers_explained() -> None:
    for name in ("AZURE_OPENAI_API_KEY", "CLOUDFLARE_API_TOKEN", "AWS_PROFILE"):
        result = run_probe(name, PROBE_KEY)
        assert result["outcome"] == "unsupported"
        assert result["message"], name


# --------------------------------------------------------------------------
# 认证头的摆放方式
# --------------------------------------------------------------------------
def test_anthropic_key_goes_into_header_with_version(opener) -> None:
    fake = opener(status=200)
    run_probe("ANTHROPIC_API_KEY", PROBE_KEY)
    request = fake.requests[0]
    headers = {key.lower(): value for key, value in request.header_items()}
    assert headers["x-api-key"] == PROBE_KEY
    assert headers["anthropic-version"]
    assert "authorization" not in headers


def test_openai_key_goes_into_bearer_header(opener) -> None:
    fake = opener(status=200)
    run_probe("OPENAI_API_KEY", PROBE_KEY)
    headers = {key.lower(): value for key, value in fake.requests[0].header_items()}
    assert headers["authorization"] == f"Bearer {PROBE_KEY}"


def test_gemini_key_goes_into_query_without_leaking(opener) -> None:
    fake = opener(status=200)
    result = run_probe("GEMINI_API_KEY", PROBE_KEY)
    assert PROBE_KEY in fake.requests[0].full_url
    # 回报给客户端的 endpoint 必须是干净地址
    assert PROBE_KEY not in result["endpoint"]
    assert result["endpoint"] == "https://generativelanguage.googleapis.com/v1beta/models"


def test_openrouter_probes_key_endpoint_not_public_models() -> None:
    """OpenRouter 的 /models 是公开的，用它探活测不出密钥有效性。"""
    assert PROBE_TARGETS["openrouter"].url.endswith("/key")


# --------------------------------------------------------------------------
# HTTP 端点
# --------------------------------------------------------------------------
def _local_client(engine: Engine) -> TestClient:
    return TestClient(create_app(engine, manage_lifecycle=False), client=("127.0.0.1", 51234))


def _remote_client(engine: Engine) -> TestClient:
    return TestClient(create_app(engine, manage_lifecycle=False), client=("10.9.8.7", 51234))


def test_probe_endpoint_requires_token(engine: Engine) -> None:
    with _local_client(engine) as client:
        response = client.post("/api/secrets/probe", json={"name": "OPENAI_API_KEY", "value": PROBE_KEY})
    assert response.status_code == 401
    assert PROBE_KEY not in response.text


def test_probe_endpoint_rejects_remote(engine: Engine, opener) -> None:
    opener(status=200)
    with _remote_client(engine) as client:
        response = client.post(
            "/api/secrets/probe",
            json={"name": "OPENAI_API_KEY", "value": PROBE_KEY},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    assert response.status_code in (401, 403)
    assert PROBE_KEY not in response.text


def test_probe_endpoint_rejects_readonly(engine: Engine, opener, env: dict[str, Path], monkeypatch: pytest.MonkeyPatch) -> None:
    """只读模式（PI_WEB_TOKEN=off）下不给探活：它会主动外联。"""
    opener(status=200)
    monkeypatch.setenv("PI_WEB_TOKEN", "off")
    readonly_engine = Engine(Settings.from_env())
    assert readonly_engine.settings.readonly is True
    with _local_client(readonly_engine) as client:
        response = client.post(
            "/api/secrets/probe",
            json={"name": "OPENAI_API_KEY", "value": PROBE_KEY},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "READ_ONLY_MODE"


def test_probe_endpoint_returns_normalised_result(engine: Engine, opener) -> None:
    opener(status=200, body=b'{"data": [{"id": "gpt-5"}]}')
    with _local_client(engine) as client:
        response = client.post(
            "/api/secrets/probe",
            json={"name": "OPENAI_API_KEY", "value": PROBE_KEY},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    assert response.status_code == 200
    payload = response.json()
    assert payload["outcome"] == "verified"
    assert payload["ok"] is True
    assert payload["provider"] == "openai"
    assert payload["source"] == "input"
    # 回执里绝不能出现明文
    assert PROBE_KEY not in response.text


def test_probe_endpoint_falls_back_to_stored_value(engine: Engine, opener) -> None:
    """输入框空着时，测内存里已存的那个。"""
    openai_stub = opener(status=200, body=b'{"data": []}')
    with _local_client(engine) as client:
        client.put(
            "/api/secrets",
            json={"name": "OPENAI_API_KEY", "value": PROBE_KEY},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        response = client.post(
            "/api/secrets/probe",
            json={"name": "OPENAI_API_KEY", "value": ""},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    assert response.status_code == 200
    assert response.json()["source"] == "stored"
    headers = {key.lower(): value for key, value in openai_stub.requests[0].header_items()}
    assert headers["authorization"] == f"Bearer {PROBE_KEY}"


def test_probe_endpoint_400_when_nothing_to_test(engine: Engine, opener) -> None:
    opener(status=200)
    with _local_client(engine) as client:
        response = client.post(
            "/api/secrets/probe",
            json={"name": "OPENAI_API_KEY", "value": ""},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    assert response.status_code == 400
    assert response.json()["error"]["code"] == "BAD_REQUEST"


def test_probe_never_leaks_key_to_disk(engine: Engine, opener, env: dict[str, Path]) -> None:
    """探活后整棵数据目录里不能出现明文。"""
    opener(status=200)
    with _local_client(engine) as client:
        client.post(
            "/api/secrets/probe",
            json={"name": "OPENAI_API_KEY", "value": PROBE_KEY},
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
    hits: list[str] = []
    for path in sorted(env["base"].rglob("*")):
        if path.is_file():
            try:
                if PROBE_KEY in path.read_text(encoding="utf-8", errors="ignore"):
                    hits.append(str(path))
            except OSError:
                continue
    assert hits == []
