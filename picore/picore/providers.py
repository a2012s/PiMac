"""pi provider 环境变量注册表（P1：把"前缀拍脑袋"换成"清单驱动"）。

## 为什么要这张表

改造前 PiMac 的白名单是两条前缀：``ANTHROPIC_`` / ``OPENAI_`` + ``_API_KEY`` 后缀。
而 ``pi`` 实际认的 provider 有二十多家（权威清单来自本机 ``pi --help`` 的
Environment Variables 段，见 ``dist/cli/args.js``）：

- ``AZURE_OPENAI_*``（Azure OpenAI，含 base URL / api version / 部署名映射）
- ``DEEPSEEK_API_KEY``、``GEMINI_API_KEY``、``GROQ_API_KEY``、``OPENROUTER_API_KEY`` …
- ``ANTHROPIC_OAUTH_TOKEN``（不是 ``_API_KEY`` 结尾，旧规则直接拒绝）

这些键在旧白名单下**一个都进不去**，面板实际只能配 2 个键。本模块把它们收成
一张受控的注册表，作为 PiCore 侧的唯一事实来源。

## 两类键

- ``secret``：真正的密钥。对外只回 ``***`` + 尾 4 位，值上限 ``MAX_SECRET_LENGTH``。
- ``config``：**非敏感**的端点与参数（如 ``AZURE_OPENAI_BASE_URL``）。为了能核对
  "我的 key 到底被发到哪个域名"，config 类在 ``GET /api/secrets`` 里明文回显；
  但入库前必须过格式校验（``validate_config``），拒绝把任意文本塞进子进程。

## 两档风险

- ``standard``：默认放行。
- ``cloud``：云账号凭据（AWS Bedrock / Cloudflare）。默认**关闭**，须显式
  ``PIMAC_ALLOW_CLOUD_CREDENTIALS=1``；并且这类键**永不从宿主环境继承**，只能由
  客户端显式推送（见 ``secrets.collect_from_env`` 与 ``rpc/supervisor.py``）。

## 刻意不收的键

``OPENAI_BASE_URL`` / ``ANTHROPIC_BASE_URL`` / ``OPENAI_ORG_ID`` /
``OPENAI_PROXY_TOKEN`` 均**不在**注册表内：本机 ``pi`` 的 ``--help`` 与产物代码里
``OPENAI_BASE_URL`` 独立出现 0 次（只有 ``AZURE_OPENAI_BASE_URL``）、
``ANTHROPIC_BASE_URL`` 为 0 次。注册表只收 pi 真会读的键——放一个 pi 不读的键，
只会平白扩大"把密钥指向第三方网关"的攻击面。

## 自定义 provider（第二类来源）

``pi --help`` 不是唯一来源。``pi`` 允许在 ``~/.pi/agent/models.json`` 里定义任意
OpenAI 兼容 provider，其 ``apiKey`` 字段可以写**环境变量名**——此时 ``pi`` 用它去
``process.env`` 取值（``dist/core/model-registry.js`` 的 ``resolveConfigValueUncached``）。
所以键名只要满足两点就能端到端生效：由 PiMac 注入子进程环境变量 + 被 models.json
的 ``apiKey`` 引用。当前登记的是阿里云百炼 Token Plan（``BAILIAN_API_KEY``），它
没有官方 ``--help`` 条目，属于这条路。

刻意**不收** ``BAILIAN_BASE_URL``：``pi`` 读的是 models.json 里的 ``baseUrl``，不读这个
环境变量；收了等于让人以为改了环境变量就能换端点（同 ``OPENAI_BASE_URL`` 的坑）。
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass
from typing import Mapping
from urllib.parse import urlsplit

from .errors import ErrorCode, PimacError

# ---- 常量 ----------------------------------------------------------------

KIND_SECRET = "secret"
KIND_CONFIG = "config"

TIER_STANDARD = "standard"
TIER_CLOUD = "cloud"

#: 密钥值长度上限（防止把大块内容塞进环境变量）
MAX_SECRET_LENGTH = 4096

#: 配置类值长度上限
MAX_CONFIG_LENGTH = 1024

#: base URL 长度上限（正常端点远达不到）
MAX_URL_LENGTH = 512

#: 打开云凭据档的环境变量名（值为 ``1`` / ``true`` / ``yes`` 时生效）
CLOUD_OPT_IN_ENV = "PIMAC_ALLOW_CLOUD_CREDENTIALS"

#: 键名合法性：大写字母开头，仅大写字母/数字/下划线
NAME_PATTERN = re.compile(r"^[A-Z][A-Z0-9_]{0,63}$")

#: 变体键名统一后缀
VARIANT_SUFFIX = "_API_KEY"

_API_VERSION_PATTERN = re.compile(r"^[A-Za-z0-9._-]{1,32}$")
_DEPLOYMENT_MAP_PATTERN = re.compile(r"^[A-Za-z0-9._-]+=[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+=[A-Za-z0-9._-]+)*$")
_CLOUDFLARE_ID_PATTERN = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
_AWS_REGION_PATTERN = re.compile(r"^[a-z]{2}(-gov)?-[a-z]+-\d$")
_AWS_PROFILE_PATTERN = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
_RESOURCE_NAME_PATTERN = re.compile(r"^[A-Za-z0-9-]{1,64}$")


# ---- 数据结构 ------------------------------------------------------------


@dataclass(frozen=True)
class Provider:
    """一个 provider 在 pi 环境变量层面的声明。"""

    id: str
    label: str
    #: 密钥型键名（``kind="secret"``）
    secrets: tuple[str, ...] = ()
    #: 配置型键名（``kind="config"``）
    configs: tuple[str, ...] = ()
    tier: str = TIER_STANDARD
    #: 变体家族名（用于 ``<FAMILY>_<X>_API_KEY`` 自定义变体）；为空表示不收变体
    families: tuple[str, ...] = ()
    note: str = ""


@dataclass(frozen=True)
class Resolved:
    """一个键名的解析结果。"""

    name: str
    kind: str
    provider: str
    tier: str
    #: 是否为 ``<FAMILY>_<X>_API_KEY`` 变体
    variant: bool = False


# ---- 注册表 --------------------------------------------------------------

#: 与 ``pi --help`` 的 Environment Variables 段逐条对齐（顺序按厂商分组）。
PROVIDERS: tuple[Provider, ...] = (
    Provider(
        id="anthropic",
        label="Anthropic Claude",
        secrets=("ANTHROPIC_API_KEY", "ANTHROPIC_OAUTH_TOKEN"),
        families=("ANTHROPIC",),
        note="API Key 与 OAuth token 二选一",
    ),
    Provider(
        id="openai",
        label="OpenAI",
        secrets=("OPENAI_API_KEY",),
        families=("OPENAI",),
        note="官方端点；pi 不读 OPENAI_BASE_URL，第三方兼容端点需在 models.json 定义 provider",
    ),
    Provider(
        id="azure-openai",
        label="Azure OpenAI",
        secrets=("AZURE_OPENAI_API_KEY",),
        configs=(
            "AZURE_OPENAI_BASE_URL",
            "AZURE_OPENAI_RESOURCE_NAME",
            "AZURE_OPENAI_API_VERSION",
            "AZURE_OPENAI_DEPLOYMENT_NAME_MAP",
        ),
        families=("AZURE_OPENAI",),
        note="base URL 与 resource name 二选一；部署名映射形如 gpt-4o=my-deploy,o3=o3-prod",
    ),
    Provider(id="deepseek", label="DeepSeek", secrets=("DEEPSEEK_API_KEY",), families=("DEEPSEEK",)),
    Provider(id="gemini", label="Google Gemini", secrets=("GEMINI_API_KEY",), families=("GEMINI",)),
    Provider(id="groq", label="Groq", secrets=("GROQ_API_KEY",), families=("GROQ",)),
    Provider(id="cerebras", label="Cerebras", secrets=("CEREBRAS_API_KEY",), families=("CEREBRAS",)),
    Provider(id="xai", label="xAI Grok", secrets=("XAI_API_KEY",), families=("XAI",)),
    Provider(id="fireworks", label="Fireworks", secrets=("FIREWORKS_API_KEY",), families=("FIREWORKS",)),
    Provider(id="together", label="Together AI", secrets=("TOGETHER_API_KEY",), families=("TOGETHER",)),
    Provider(id="openrouter", label="OpenRouter", secrets=("OPENROUTER_API_KEY",), families=("OPENROUTER",)),
    Provider(
        id="ai-gateway",
        label="Vercel AI Gateway",
        secrets=("AI_GATEWAY_API_KEY",),
        families=("AI_GATEWAY",),
    ),
    Provider(id="zai", label="ZAI", secrets=("ZAI_API_KEY",), families=("ZAI",)),
    Provider(id="mistral", label="Mistral", secrets=("MISTRAL_API_KEY",), families=("MISTRAL",)),
    Provider(id="minimax", label="MiniMax", secrets=("MINIMAX_API_KEY",), families=("MINIMAX",)),
    Provider(id="moonshot", label="Moonshot AI", secrets=("MOONSHOT_API_KEY",), families=("MOONSHOT",)),
    Provider(id="opencode", label="OpenCode Zen", secrets=("OPENCODE_API_KEY",), families=("OPENCODE",)),
    Provider(id="kimi", label="Kimi For Coding", secrets=("KIMI_API_KEY",), families=("KIMI",)),
    Provider(
        id="xiaomi",
        label="Xiaomi MiMo",
        secrets=(
            "XIAOMI_API_KEY",
            "XIAOMI_TOKEN_PLAN_CN_API_KEY",
            "XIAOMI_TOKEN_PLAN_AMS_API_KEY",
            "XIAOMI_TOKEN_PLAN_SGP_API_KEY",
        ),
        families=("XIAOMI",),
        note="Token Plan 分中国 / 阿姆斯特丹 / 新加坡三个区域",
    ),
    Provider(
        id="cloudflare",
        label="Cloudflare Workers AI / AI Gateway",
        secrets=("CLOUDFLARE_API_KEY",),
        configs=("CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_GATEWAY_ID"),
        tier=TIER_CLOUD,
        families=("CLOUDFLARE",),
        note="云账号凭据，默认关闭；account id 与 gateway id 都是必填配套项",
    ),
    Provider(
        id="bedrock",
        label="Amazon Bedrock",
        secrets=("AWS_BEARER_TOKEN_BEDROCK", "AWS_SECRET_ACCESS_KEY"),
        configs=("AWS_PROFILE", "AWS_ACCESS_KEY_ID", "AWS_REGION"),
        tier=TIER_CLOUD,
        families=("AWS",),
        note="云账号凭据，默认关闭；优先用 bearer token，其次 profile / 静态密钥",
    ),
    # ---- 自定义 provider（不在 pi --help 清单内，靠 models.json 的 apiKey 引用）----
    Provider(
        id="bailian",
        label="阿里云百炼 Token Plan",
        secrets=("BAILIAN_API_KEY",),
        # 刻意不收变体：这套键名只服务 models.json 里的一个 provider 定义，
        # 放开 <FAMILY>_<X>_API_KEY 只会多出一堆没人读的键。
        families=(),
        note=(
            "自定义 provider：pi 内置清单不含百炼，需在 ~/.pi/agent/models.json 里定义 "
            "provider（baseUrl 指向 OpenAI 兼容端点），并把 apiKey 写成 “BAILIAN_API_KEY” "
            "引用本环境变量，PiMac 才能把钥匙串里的 key 注入 pi 子进程"
        ),
    ),
)


# ---- 派生索引 ------------------------------------------------------------


def _build_index() -> dict[str, tuple[str, str, str]]:
    """``键名 -> (provider_id, kind, tier)``；精确键名。"""
    index: dict[str, tuple[str, str, str]] = {}
    for provider in PROVIDERS:
        for name in provider.secrets:
            index[name] = (provider.id, KIND_SECRET, provider.tier)
        for name in provider.configs:
            index[name] = (provider.id, KIND_CONFIG, provider.tier)
    return index


_INDEX: Mapping[str, tuple[str, str, str]] = _build_index()

#: ``family -> (provider_id, tier)``，供变体键名解析
_FAMILIES: Mapping[str, tuple[str, str]] = {
    family: (provider.id, provider.tier) for provider in PROVIDERS for family in provider.families
}

#: 精确允许的键名集合（**不含**云凭据档；云档的同名键要靠 ``PIMAC_ALLOW_CREDENTIALS`` 打开，
#: 判断在 :func:`resolve` 里做，这里只是给测试与文档一个「默认开放」的静态集合）
ALLOWED_EXACT: frozenset[str] = frozenset(
    name for name, (_provider, _kind, tier) in _INDEX.items() if tier == TIER_STANDARD
)

#: 允许的变体家族前缀（如 ``ANTHROPIC_`` / ``AZURE_OPENAI_``）；
#: 含云档家族（``AWS`` / ``CLOUDFLARE``），云档是否放行同样由 :func:`resolve` 按环境判定
ALLOWED_FAMILIES: tuple[str, ...] = tuple(sorted(_FAMILIES))

#: 家族名按长度倒序排列（``AZURE_OPENAI`` 必须先于 ``AZURE`` 被尝试）
_FAMILIES_BY_LENGTH: tuple[str, ...] = tuple(sorted(_FAMILIES, key=len, reverse=True))


# ---- 云凭据开关 ----------------------------------------------------------


def cloud_enabled(environ: Mapping[str, str] | None = None) -> bool:
    """云凭据档是否已显式打开。"""
    env = os.environ if environ is None else environ
    return (env.get(CLOUD_OPT_IN_ENV) or "").strip().lower() in {"1", "true", "yes", "on"}


# ---- 解析 ----------------------------------------------------------------


def resolve(name: str, *, cloud: bool | None = None) -> Resolved | None:
    """解析键名；不在注册表内（或被云档规则挡下）返回 ``None``。

    ``cloud`` 传 ``None`` 时按当前进程环境判断 ``PIMAC_ALLOW_CLOUD_CREDENTIALS``。
    """
    if not isinstance(name, str):
        return None
    candidate = name.strip()
    if not candidate or not NAME_PATTERN.match(candidate):
        return None
    allow_cloud = cloud_enabled() if cloud is None else cloud

    hit = _INDEX.get(candidate)
    if hit is not None:
        provider_id, kind, tier = hit
        if tier == TIER_CLOUD and not allow_cloud:
            return None
        return Resolved(name=candidate, kind=kind, provider=provider_id, tier=tier)

    # 变体：<FAMILY>_..._API_KEY，家族必须在注册表内
    # 家族按长度倒序匹配，保证 ``AZURE_OPENAI_STAGING_API_KEY`` 先命中 AZURE_OPENAI
    for family in _FAMILIES_BY_LENGTH:
        prefix = f"{family}_"
        if not candidate.startswith(prefix) or not candidate.endswith(VARIANT_SUFFIX):
            continue
        middle = candidate[len(prefix) : len(candidate) - len(VARIANT_SUFFIX)]
        if not middle or middle.startswith("_"):
            continue
        provider_id, tier = _FAMILIES[family]
        if tier == TIER_CLOUD and not allow_cloud:
            return None
        return Resolved(name=candidate, kind=KIND_SECRET, provider=provider_id, tier=tier, variant=True)
    return None


def kind_of(name: str, *, cloud: bool | None = None) -> str | None:
    resolved = resolve(name, cloud=cloud)
    return None if resolved is None else resolved.kind


def is_allowed_name(name: str, *, cloud: bool | None = None) -> bool:
    """键名是否允许入库（secret 或 config 均算允许）。"""
    return resolve(name, cloud=cloud) is not None


def is_injectable(name: str, *, cloud: bool | None = None) -> bool:
    """键名是否允许注入 pi 子进程。"""
    return resolve(name, cloud=cloud) is not None


def secret_names(*, cloud: bool | None = None) -> list[str]:
    """注册表里的全部密钥型键名（按注册表顺序）。"""
    allow_cloud = cloud_enabled() if cloud is None else cloud
    out: list[str] = []
    for provider in PROVIDERS:
        if provider.tier == TIER_CLOUD and not allow_cloud:
            continue
        out.extend(provider.secrets)
    return out


def config_names(*, cloud: bool | None = None) -> list[str]:
    """注册表里的全部配置型键名（按注册表顺序）。"""
    allow_cloud = cloud_enabled() if cloud is None else cloud
    out: list[str] = []
    for provider in PROVIDERS:
        if provider.tier == TIER_CLOUD and not allow_cloud:
            continue
        out.extend(provider.configs)
    return out


def catalog() -> list[dict[str, object]]:
    """给客户端渲染用的 provider 清单（键名 + 分类，不含任何值）。"""
    allow_cloud = cloud_enabled()
    items: list[dict[str, object]] = []
    for provider in PROVIDERS:
        if provider.tier == TIER_CLOUD and not allow_cloud:
            continue
        entries: list[dict[str, str]] = []
        for name in provider.secrets:
            entries.append({"name": name, "kind": KIND_SECRET})
        for name in provider.configs:
            entries.append({"name": name, "kind": KIND_CONFIG})
        items.append(
            {
                "id": provider.id,
                "label": provider.label,
                "tier": provider.tier,
                "note": provider.note,
                "entries": entries,
            }
        )
    return items


# ---- 值校验 --------------------------------------------------------------


def _reject(message: str, name: str, **details: object) -> PimacError:
    payload = {"name": name[:64]}
    payload.update({key: value for key, value in details.items() if value is not None})
    return PimacError(ErrorCode.BAD_REQUEST, message, details=payload)


def _check_common(name: str, value: str, *, limit: int) -> str:
    if not isinstance(value, str):
        raise _reject("值必须是字符串。", name)
    candidate = value.strip()
    if not candidate:
        raise _reject("值为空，已拒绝。", name)
    if len(candidate) > limit:
        raise _reject("值过长，已拒绝。", name, maxLength=limit)
    if any(ord(char) < 0x20 or ord(char) == 0x7F for char in candidate):
        raise _reject("值包含控制字符，已拒绝。", name)
    return candidate


def validate_url(name: str, value: str) -> str:
    """校验 base URL：http(s)、必须有 host、禁 userinfo、禁空白。"""
    candidate = _check_common(name, value, limit=MAX_URL_LENGTH)
    if any(char.isspace() for char in candidate):
        raise _reject("URL 不得包含空白字符。", name)
    parts = urlsplit(candidate)
    if parts.scheme not in ("http", "https"):
        raise _reject("URL 只允许 http / https。", name, scheme=parts.scheme or "")
    if not parts.hostname:
        raise _reject("URL 缺少主机名。", name)
    if parts.username or parts.password or "@" in parts.netloc:
        # userinfo 可以夹带 token（https://user:token@host），一律拒绝
        raise _reject("URL 不得包含用户名 / 密码（userinfo）。", name)
    if parts.query or parts.fragment:
        raise _reject("URL 不得携带查询串或片段。", name)
    return candidate


def validate_config(name: str, value: str) -> str:
    """按键名分派配置类值校验。"""
    if name.endswith("_BASE_URL"):
        return validate_url(name, value)
    candidate = _check_common(name, value, limit=MAX_CONFIG_LENGTH)
    if name.endswith("_API_VERSION"):
        if not _API_VERSION_PATTERN.match(candidate):
            raise _reject("API version 只允许字母、数字、点、下划线、连字符。", name)
        return candidate
    if name.endswith("_DEPLOYMENT_NAME_MAP"):
        if not _DEPLOYMENT_MAP_PATTERN.match(candidate):
            raise _reject("部署名映射格式应为 model=deployment[,model=deployment]。", name)
        return candidate
    if name.endswith("_RESOURCE_NAME"):
        if not _RESOURCE_NAME_PATTERN.match(candidate):
            raise _reject("resource name 只允许字母、数字、连字符。", name)
        return candidate
    if name in ("CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_GATEWAY_ID"):
        if not _CLOUDFLARE_ID_PATTERN.match(candidate):
            raise _reject("Cloudflare id 只允许字母、数字、下划线、连字符。", name)
        return candidate
    if name == "AWS_REGION":
        if not _AWS_REGION_PATTERN.match(candidate):
            raise _reject("AWS region 格式形如 us-east-1。", name)
        return candidate
    if name == "AWS_PROFILE":
        if not _AWS_PROFILE_PATTERN.match(candidate):
            raise _reject("AWS profile 只允许字母、数字、点、下划线、连字符。", name)
        return candidate
    return candidate


def validate_value(name: str, value: str, *, cloud: bool | None = None) -> tuple[str, str]:
    """按注册表校验并规范化一个键值，返回 ``(规范化后的值, kind)``。

    键名非法直接抛 ``BAD_REQUEST``（错误信息只带键名，不带值）。
    """
    resolved = resolve(name, cloud=cloud)
    if resolved is None:
        raise PimacError(
            ErrorCode.BAD_REQUEST,
            "键名不在 pi provider 注册表内（见 GET /api/providers）。",
            details={"name": (name or "")[:64]},
        )
    if resolved.kind == KIND_CONFIG:
        return validate_config(resolved.name, value), KIND_CONFIG
    return _check_common(resolved.name, value, limit=MAX_SECRET_LENGTH), KIND_SECRET
