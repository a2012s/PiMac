"""Provider 连通性探活：回答"这个 key 现在能用吗"。

## 为什么不在后端直接跑一次对话

让 pi 真跑一轮对话最"权威"，但要起子进程、挑模型、花额度、等好几秒。用户点
"测试连接"想知道的是**网络通不通、key 认不认**，一次 ``GET /models`` 就能回答
绝大多数情况。所以这里做轻量探活；判定不了的场景明确回"判定不了"，不猜。

## 三条硬约束

1. **端点只来自本文件的常量表**，绝不接受客户端传 URL——没有输入就没有 SSRF。
2. **只允许 https 且禁止重定向**——否则一个 302 就能把带 key 的请求带去别处。
3. **只发 GET，不消耗模型额度**；密钥只进请求头或查询串，不进日志、不进返回值。

## 判定口径（``outcome``）

| outcome | 含义 | ok |
| --- | --- | --- |
| ``verified`` | 端点可达且密钥被接受 | True |
| ``rate_limited`` | 密钥有效，当前被限流（429） | True |
| ``no_models_api`` | 端点可达，但该 provider 没有模型列表接口，密钥有效性判定不了 | False |
| ``unauthorized`` | 密钥被拒（401 / 403） | False |
| ``blocked`` | 端点返回重定向，为防跳转已拒绝 | False |
| ``server_error`` | 上游 5xx 或其它非预期状态 | False |
| ``unreachable`` | DNS 失败 / 连不上 / 超时 | False |
| ``unsupported`` | 该 provider 没有固定公网端点，做不了轻量探活 | False |

端点表来源：本机 pi 的权威模型清单
（``@earendil-works/pi-ai`` 的 ``MODELS`` 里每个 provider 的 ``baseUrl``），
不是照文档抄的近似值。
"""

from __future__ import annotations

import json
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from typing import Any

from .providers import resolve

#: 单次探活总超时（秒）。探活是给人点的按钮，超过十秒没有意义。
DEFAULT_TIMEOUT = 8.0

#: 响应体只读到这个长度：``/models`` 全量清单可能有几百 KB，够判状态就行。
MAX_BODY_BYTES = 64 * 1024

#: Anthropic 系列必须带版本头，否则一律 400。
ANTHROPIC_VERSION = "2023-06-01"

USER_AGENT = "PiMac/probe"

FAMILY_ANTHROPIC = "anthropic"
FAMILY_OPENAI = "openai"
FAMILY_OPENROUTER = "openrouter"
FAMILY_GOOGLE = "google"
FAMILY_MISTRAL = "mistral"


@dataclass(frozen=True)
class ProbeTarget:
    """一个 provider 的探活端点。

    ``url`` 是**已经拼好 path** 的完整地址；``family`` 决定认证头怎么放。
    """

    url: str
    family: str
    note: str = ""


#: provider id → 探活端点。provider id 与 ``providers.PROVIDERS`` 保持一致。
PROBE_TARGETS: dict[str, ProbeTarget] = {
    "anthropic": ProbeTarget(
        url="https://api.anthropic.com/v1/models",
        family=FAMILY_ANTHROPIC,
        note="Anthropic 原生端点，认 x-api-key 头。",
    ),
    "openai": ProbeTarget(
        url="https://api.openai.com/v1/models",
        family=FAMILY_OPENAI,
    ),
    "deepseek": ProbeTarget(
        url="https://api.deepseek.com/models",
        family=FAMILY_OPENAI,
        note="DeepSeek 的 base 就带版本语义，模型列表在 /models 而非 /v1/models。",
    ),
    "groq": ProbeTarget(
        url="https://api.groq.com/openai/v1/models",
        family=FAMILY_OPENAI,
    ),
    "cerebras": ProbeTarget(
        url="https://api.cerebras.ai/v1/models",
        family=FAMILY_OPENAI,
    ),
    "xai": ProbeTarget(
        url="https://api.x.ai/v1/models",
        family=FAMILY_OPENAI,
    ),
    "together": ProbeTarget(
        url="https://api.together.ai/v1/models",
        family=FAMILY_OPENAI,
    ),
    "fireworks": ProbeTarget(
        url="https://api.fireworks.ai/inference/v1/models",
        family=FAMILY_OPENAI,
        note="推理端点走 openai 兼容外形，与对话用的 anthropic 外形不同。",
    ),
    "mistral": ProbeTarget(
        url="https://api.mistral.ai/v1/models",
        family=FAMILY_MISTRAL,
    ),
    "openrouter": ProbeTarget(
        # OpenRouter 的 /models 是公开接口、不校验 key，用它测等于永远"通过"。
        # /key 才是查当前 key 额度的接口，401 才说明 key 真的无效。
        url="https://openrouter.ai/api/v1/key",
        family=FAMILY_OPENROUTER,
        note="用 /key 而不是公开的 /models，否则测不出密钥有效性。",
    ),
    "gemini": ProbeTarget(
        url="https://generativelanguage.googleapis.com/v1beta/models",
        family=FAMILY_GOOGLE,
        note="Google 只认 ?key= 查询参数，不放认证头。",
    ),
    "moonshot": ProbeTarget(
        url="https://api.moonshot.cn/v1/models",
        family=FAMILY_OPENAI,
        note="默认探国内端点；配了 MOONSHOT_BASE_URL 走国际站的在对话里实测更准。",
    ),
    "zai": ProbeTarget(
        url="https://api.z.ai/api/coding/paas/v4/models",
        family=FAMILY_OPENAI,
    ),
    "minimax": ProbeTarget(
        url="https://api.minimax.io/anthropic/v1/models",
        family=FAMILY_ANTHROPIC,
    ),
    "xiaomi": ProbeTarget(
        url="https://api.xiaomimimo.com/anthropic/v1/models",
        family=FAMILY_ANTHROPIC,
    ),
    "kimi": ProbeTarget(
        url="https://api.kimi.com/coding/v1/models",
        family=FAMILY_ANTHROPIC,
    ),
    "opencode": ProbeTarget(
        url="https://opencode.ai/zen/v1/models",
        family=FAMILY_OPENAI,
    ),
    "ai-gateway": ProbeTarget(
        url="https://ai-gateway.vercel.sh/v1/models",
        family=FAMILY_ANTHROPIC,
        note="Vercel AI Gateway 主推 anthropic 外形。",
    ),
    "bailian": ProbeTarget(
        # 自定义 provider：端点抄的是百炼 Token Plan 控制台给出的 OpenAI 兼容 base，
        # 与其他区域的差异只体现在主机名上，因此这里固定打北京站。
        url="https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/models",
        family=FAMILY_OPENAI,
        note=(
            "百炼 Token Plan 的专属 OpenAI 兼容端点（非 dashscope.aliyuncs.com 通用站）；"
            "固定探北京站，若 models.json 里 baseUrl 指向其它区域，探活结果仅供参考。"
        ),
    ),
}

#: 做不了轻量探活的 provider 与原因（前端会原样展示，用户才知道下一步怎么办）。
SKIPPED: dict[str, str] = {
    "azure-openai": "端点由 AZURE_OPENAI_BASE_URL 决定，不是固定公网地址，轻量探活无从下手；请保存后在对话里发一句话实测。",
    "cloudflare": "需要 CLOUDFLARE_ACCOUNT_ID 与网关 ID 拼出端点，缺任一项都定位不到；请保存后在对话里实测。",
    "bedrock": "AWS Bedrock 走 SigV4 签名，不存在可 GET 的探活端点；请保存后在对话里实测。",
}


class _RedirectBlocked(urllib.request.HTTPRedirectHandler):
    """把重定向直接掐掉。

    urllib 默认会跟随 302 并把 Authorization 头一起带过去，等于把 key 交给
    下一个域名。返回 ``None`` 会让 urllib 抛 ``HTTPError``，由调用方归类。
    """

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: ANN001, D102
        return None


def _elapsed_ms(started: float) -> int:
    return int((time.monotonic() - started) * 1000)


def _result(
    *,
    name: str,
    provider: str,
    outcome: str,
    message: str,
    ok: bool = False,
    status: int | None = None,
    latency_ms: int = 0,
    key_verified: bool = False,
    endpoint: str = "",
    note: str = "",
) -> dict[str, Any]:
    """归一化返回。字段名与 macOS 侧 ``SecretProbeResult`` 一一对应。"""
    return {
        "name": name,
        "provider": provider,
        "outcome": outcome,
        "ok": ok,
        "status": status,
        "latencyMs": latency_ms,
        "keyVerified": key_verified,
        "endpoint": endpoint,
        "message": message,
        "note": note,
    }


def _count_models(body: bytes) -> int | None:
    """从响应体里数模型条数，纯粹为了给一句更好的提示。

    解析失败不报错——状态码已经说明问题了。
    """
    if not body:
        return None
    try:
        payload = json.loads(body.decode("utf-8", errors="replace"))
    except (ValueError, UnicodeDecodeError):
        return None
    if isinstance(payload, dict):
        for key in ("data", "models"):
            items = payload.get(key)
            if isinstance(items, list):
                return len(items)
        return None
    if isinstance(payload, list):
        return len(payload)
    return None


def _build_request(target: ProbeTarget, api_key: str) -> urllib.request.Request:
    """按 family 决定把 key 放在哪。"""
    url = target.url
    headers = {"Accept": "application/json", "User-Agent": USER_AGENT}
    if target.family == FAMILY_ANTHROPIC:
        headers["x-api-key"] = api_key
        headers["anthropic-version"] = ANTHROPIC_VERSION
    elif target.family == FAMILY_GOOGLE:
        # Google 的 key 只能进查询串。注意：对外回报的 endpoint 用 target.url，
        # 不带查询串，避免把 key 泄露给客户端日志。
        url = f"{url}?key={urllib.parse.quote(api_key, safe='')}"
    else:
        headers["Authorization"] = f"Bearer {api_key}"
    return urllib.request.Request(url, headers=headers, method="GET")


def target_for(provider_id: str) -> ProbeTarget | None:
    return PROBE_TARGETS.get(provider_id)


def run_probe(name: str, api_key: str, *, timeout: float = DEFAULT_TIMEOUT) -> dict[str, Any]:
    """探活一个键值。同步阻塞，调用方负责丢进 ``asyncio.to_thread``。

    ``api_key`` 由调用方决定来源：输入框里还没保存的明文，或内存里已存的值。
    """
    started = time.monotonic()
    key_name = (name or "").strip()

    resolved = resolve(key_name)
    if resolved is None:
        return _result(
            name=key_name,
            provider="",
            outcome="unsupported",
            message="键名不在 provider 注册表内，无法定位端点。",
            latency_ms=_elapsed_ms(started),
        )

    provider_id = resolved.provider
    if resolved.kind != "secret":
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="unsupported",
            message="这是配置型键（如 BASE_URL / 模型名），不是密钥，不需要探活。",
            latency_ms=_elapsed_ms(started),
        )

    target = PROBE_TARGETS.get(provider_id)
    if target is None:
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="unsupported",
            message=SKIPPED.get(provider_id, "该 provider 未登记探活端点。"),
            latency_ms=_elapsed_ms(started),
        )

    if not api_key:
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="unsupported",
            message="没有可测试的密钥值。",
            endpoint=target.url,
            note=target.note,
            latency_ms=_elapsed_ms(started),
        )

    request = _build_request(target, api_key)
    opener = urllib.request.build_opener(_RedirectBlocked())
    status: int | None = None
    body = b""
    try:
        with opener.open(request, timeout=timeout) as response:
            status = int(response.status)
            body = response.read(MAX_BODY_BYTES)
    except urllib.error.HTTPError as exc:
        # 4xx / 5xx / 被掐掉的重定向都会走到这里，body 不要（可能含敏感回显）。
        status = int(exc.code)
    except (urllib.error.URLError, socket.timeout, TimeoutError, OSError) as exc:
        reason = getattr(exc, "reason", exc)
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="unreachable",
            message=f"连不上 {target.url}：{reason}。检查网络或代理后重试。",
            endpoint=target.url,
            note=target.note,
            latency_ms=_elapsed_ms(started),
        )

    latency = _elapsed_ms(started)

    if 200 <= status < 300:
        count = _count_models(body)
        suffix = f"该端点列出 {count} 个模型。" if count is not None else "端点已接受这个密钥。"
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="verified",
            ok=True,
            status=status,
            key_verified=True,
            latency_ms=latency,
            endpoint=target.url,
            message=f"连接成功，密钥有效（{latency} ms）。{suffix}",
            note=target.note,
        )

    if status in (401, 403):
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="unauthorized",
            status=status,
            latency_ms=latency,
            endpoint=target.url,
            message=f"端点拒绝了该密钥（HTTP {status}）。确认 key 没贴错、没过期、没有多余空格。",
            note=target.note,
        )

    if status == 429:
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="rate_limited",
            ok=True,
            status=status,
            key_verified=True,
            latency_ms=latency,
            endpoint=target.url,
            message=f"密钥有效，但当前被限流（HTTP 429，{latency} ms）。稍后重试或检查额度。",
            note=target.note,
        )

    if 300 <= status < 400:
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="blocked",
            status=status,
            latency_ms=latency,
            endpoint=target.url,
            message=f"端点返回重定向（HTTP {status}），为防把密钥带去别的域名已拒绝跟随。",
            note=target.note,
        )

    if status in (400, 404, 405, 422):
        return _result(
            name=key_name,
            provider=provider_id,
            outcome="no_models_api",
            status=status,
            latency_ms=latency,
            endpoint=target.url,
            message=(
                f"端点可达（HTTP {status}，{latency} ms），但该 provider 没有可用的模型列表接口，"
                "密钥有效性这次判定不了。保存后发一句话实测更准。"
            ),
            note=target.note,
        )

    return _result(
        name=key_name,
        provider=provider_id,
        outcome="server_error",
        status=status,
        latency_ms=latency,
        endpoint=target.url,
        message=f"上游返回 HTTP {status}（{latency} ms）。多半是对方服务异常，稍后重试。",
        note=target.note,
    )


__all__ = [
    "DEFAULT_TIMEOUT",
    "MAX_BODY_BYTES",
    "PROBE_TARGETS",
    "SKIPPED",
    "ProbeTarget",
    "run_probe",
    "target_for",
]
