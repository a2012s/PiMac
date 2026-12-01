# Provider 与凭据配置（OpenAI 及其他）

本文说明「PiMac 到底支持哪些 provider、每个 provider 要配哪些键、这些键怎么注入到 `pi` 子进程」。注册表只有一处定义：`picore/picore/providers.py` 的 `PROVIDERS`；客户端与文档都从它派生，禁止另建第二份白名单。

## 1. 为什么需要注册表

PiMac 不自己调模型，它只负责把凭据安全地交给 `pi` 子进程。所以「支持某个 provider」= 该 provider 需要的环境变量能穿过 PiCore 的白名单进入子进程环境，并且不污染其它进程、不落盘明文。注册表就是这张对照表：键名 → 是否敏感 → 属于哪个 provider → 什么 tier。

## 2. 配置 OpenAI（三步）

1. 菜单「设置…」（⌘,）→「API Key」→「录入 / 更新」。
2. 第一个下拉选 `OpenAI`，第二个下拉选 `OPENAI_API_KEY`。
3. 粘贴 `sk-...` → 点「保存并推送」。写入后界面只剩 `***后4位`，输入框立即清空。

命令行等价操作（token 见 `~/Library/Application Support/PiMac/token`）：

```bash
TOKEN=$(cat "$HOME/Library/Application Support/PiMac/token")
curl -s -X PUT http://127.0.0.1:8787/api/secrets \
  -H "X-PiMac-Token: $TOKEN" -H 'content-type: application/json' \
  -d '{"name":"OPENAI_API_KEY","value":"sk-..."}'
curl -s http://127.0.0.1:8787/api/secrets -H "X-PiMac-Token: $TOKEN"
```

配好之后启动的 `pi` 子进程环境里就有 `OPENAI_API_KEY`；`pi` 自身还需要选定 OpenAI 模型（模型名、provider 选择属于 `pi` 的配置，不在 PiMac 侧）。

## 3. 注册表全表

| provider | 可配置项 | 类型 | 说明 |
|---|---|---|---|
| Anthropic Claude（`anthropic`，standard） | `ANTHROPIC_API_KEY`（secret）<br>`ANTHROPIC_OAUTH_TOKEN`（secret） | secret | API Key 与 OAuth token 二选一 |
| OpenAI（`openai`，standard） | `OPENAI_API_KEY`（secret） | secret | 官方端点；pi 不读 OPENAI_BASE_URL，第三方兼容端点需在 models.json 定义 provider |
| Azure OpenAI（`azure-openai`，standard） | `AZURE_OPENAI_API_KEY`（secret）<br>`AZURE_OPENAI_BASE_URL`（config）<br>`AZURE_OPENAI_RESOURCE_NAME`（config）<br>`AZURE_OPENAI_API_VERSION`（config）<br>`AZURE_OPENAI_DEPLOYMENT_NAME_MAP`（config） | secret/config | base URL 与 resource name 二选一；部署名映射形如 gpt-4o=my-deploy,o3=o3-prod |
| DeepSeek（`deepseek`，standard） | `DEEPSEEK_API_KEY`（secret） | secret | — |
| Google Gemini（`gemini`，standard） | `GEMINI_API_KEY`（secret） | secret | — |
| Groq（`groq`，standard） | `GROQ_API_KEY`（secret） | secret | — |
| Cerebras（`cerebras`，standard） | `CEREBRAS_API_KEY`（secret） | secret | — |
| xAI Grok（`xai`，standard） | `XAI_API_KEY`（secret） | secret | — |
| Fireworks（`fireworks`，standard） | `FIREWORKS_API_KEY`（secret） | secret | — |
| Together AI（`together`，standard） | `TOGETHER_API_KEY`（secret） | secret | — |
| OpenRouter（`openrouter`，standard） | `OPENROUTER_API_KEY`（secret） | secret | — |
| Vercel AI Gateway（`ai-gateway`，standard） | `AI_GATEWAY_API_KEY`（secret） | secret | — |
| ZAI（`zai`，standard） | `ZAI_API_KEY`（secret） | secret | — |
| Mistral（`mistral`，standard） | `MISTRAL_API_KEY`（secret） | secret | — |
| MiniMax（`minimax`，standard） | `MINIMAX_API_KEY`（secret） | secret | — |
| Moonshot AI（`moonshot`，standard） | `MOONSHOT_API_KEY`（secret） | secret | — |
| OpenCode Zen（`opencode`，standard） | `OPENCODE_API_KEY`（secret） | secret | — |
| Kimi For Coding（`kimi`，standard） | `KIMI_API_KEY`（secret） | secret | — |
| Xiaomi MiMo（`xiaomi`，standard） | `XIAOMI_API_KEY`（secret）<br>`XIAOMI_TOKEN_PLAN_CN_API_KEY`（secret）<br>`XIAOMI_TOKEN_PLAN_AMS_API_KEY`（secret）<br>`XIAOMI_TOKEN_PLAN_SGP_API_KEY`（secret） | secret | Token Plan 分中国 / 阿姆斯特丹 / 新加坡三个区域 |
| Cloudflare Workers AI / AI Gateway（`cloudflare`，cloud） | `CLOUDFLARE_API_KEY`（secret）<br>`CLOUDFLARE_ACCOUNT_ID`（config）<br>`CLOUDFLARE_GATEWAY_ID`（config） | secret/config | 云账号凭据，默认关闭；account id 与 gateway id 都是必填配套项 |
| Amazon Bedrock（`bedrock`，cloud） | `AWS_BEARER_TOKEN_BEDROCK`（secret）<br>`AWS_SECRET_ACCESS_KEY`（secret）<br>`AWS_PROFILE`（config）<br>`AWS_ACCESS_KEY_ID`（config）<br>`AWS_REGION`（config） | secret/config | 云账号凭据，默认关闭；优先用 bearer token，其次 profile / 静态密钥 |
| 阿里云百炼 Token Plan（`bailian`，standard） | `BAILIAN_API_KEY`（secret） | secret | **自定义 provider**：pi 内置清单里没有百炼，键名靠 `models.json` 的 `apiKey` 引用生效（见 §5.1）；key 形如 `sk-sp-...`，由 Token Plan 控制台「我的订阅」生成 |

云凭据开关状态： 未开启（需要 PIMAC_ALLOW_CREDENTIALS=1 才会出现在清单里）

## 4. 注入规则

- 只有 spawn `pi` 子进程那一刻，注册表内的键才注入（`picore/picore/rpc/supervisor.py` 的 `injected_secrets`）；PiCore 自身进程环境不被修改，其它子进程也拿不到。
- `secret` 型：存 macOS 钥匙串（service `com.pimac.apikey`），`GET /api/secrets` 只回 `***` + 末 4 位，审计日志与状态文件不落明文。
- `config` 型：非敏感（base URL、region、部署名映射），`GET /api/secrets` 回明文，界面用普通输入框。
- `cloud` tier：Bedrock 一类需要显式开启——`PIMAC_ALLOW_CREDENTIALS=1` 启动 PiCore，否则该 provider 不出现在 `GET /api/providers` 清单里。
- 键名大小写敏感；同家族可用 `_API_KEY` 变体（例：`AZURE_OPENAI_STAGING_API_KEY`），家族前缀按长度倒序匹配。

## 5. 为什么 `OPENAI_BASE_URL` 不在清单里

真实 `pi` 不读 `OPENAI_BASE_URL`，收下它只会让人误以为「指向第三方兼容端点」生效了，属于典型的「看起来配好了、实际没生效」。要让 `pi` 走 OpenAI 兼容的第三方端点（vLLM、LiteLLM、各类中转），正确做法是在 `pi` 自己的 `models.json` 里定义 provider 并指向该端点；PiMac 侧只需要把该 provider 要求的 API Key 键名补进注册表，别在环境变量上打补丁。`pi` 的 `models.json` 具体字段以 `pi` 自身文档为准。

## 5.1 自定义 provider：阿里云百炼 Token Plan

`pi --help` 不是注册表的唯一来源。`pi` 的 `~/.pi/agent/models.json` 可以定义任意 OpenAI 兼容 provider，且其 `apiKey` 字段支持三种写法：字面密钥、`!命令`、以及**环境变量名**（此时 `pi` 用这个名字去 `process.env` 取值，走的是它自己模型注册表里的值解析函数）。最后一种就是 PiMac 能接管的形态：

```text
PiMac 钥匙串 ──注入子进程 env──▶ BAILIAN_API_KEY ──models.json 引用──▶ pi 请求百炼
```

`models.json` 侧写法（`apiKey` 写变量名，不写明文 key）：

```json
{
  "providers": {
    "bailian": {
      "name": "Aliyun Bailian Token Plan",
      "baseUrl": "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
      "api": "openai-completions",
      "apiKey": "BAILIAN_API_KEY",
      "models": [{ "id": "qwen3.8-flash", "name": "Qwen3.8 Flash" }]
    }
  }
}
```

要点：

- **端点**：Token Plan 用的是专属端点 `token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1`，不是百炼通用站 `dashscope.aliyuncs.com/compatible-mode/v1`，两者 key 不通用。
- **区域**：其他区域只换主机名（`token-plan.<region>.maas.aliyuncs.com`）；探活固定打北京站，改了区域时探活结果只能作参考。
- **只有 `BAILIAN_API_KEY` 进注册表**，刻意不收 `BAILIAN_BASE_URL`：`pi` 读 `models.json` 的 `baseUrl`，不读这个环境变量（同 §5 的坑）。
- **key 形态**：`sk-sp-...`，在 Token Plan 控制台「我的订阅」生成；探活走 `GET /compatible-mode/v1/models`，无 key 实测回 401，说明该端点会校验密钥。

## 6. 测试连接（探活）

设置面板的「测试连接」按钮，或直接调 `POST /api/secrets/probe`，只做一件事：拿这把 key 向目标 provider 的模型列表端点发一次 `GET`，看对方是放行、拒绝还是根本连不上。**不调模型、不计费**，用于「粘贴完 key 想先确认没贴错」。

```bash
TOKEN=$(cat "$HOME/Library/Application Support/PiMac/token")
# value 传明文：测「刚粘的这串」，此时不写钥匙串
curl -s -X POST http://127.0.0.1:8787/api/secrets/probe \
  -H "X-PiMac-Token: $TOKEN" -H 'content-type: application/json' \
  -d '{"name":"OPENAI_API_KEY","value":"sk-..."}'
# 省略 value：测 PiCore 内存里已存的那个（回执 source 为 "stored"）
curl -s -X POST http://127.0.0.1:8787/api/secrets/probe \
  -H "X-PiMac-Token: $TOKEN" -H 'content-type: application/json' \
  -d '{"name":"OPENAI_API_KEY"}'
```

回执字段：`name` / `provider` / `outcome` / `ok` / `status` / `latencyMs` / `keyVerified` / `endpoint` / `message` / `note` / `source`。判定口径（`picore/picore/probes.py` 的 `PROBE_TARGETS` 覆盖 19 家，另 3 家写明为什么探不了）：

| `outcome` | 含义 | 界面 |
| --- | --- | --- |
| `verified` | 200/有模型列表，密钥有效 | 绿 |
| `rate_limited` | 429：认证已过，只是此刻被限流，**仍算可用** | 橙 |
| `unauthorized` | 401/403：密钥无效、过期或贴错 | 红 |
| `server_error` | 5xx：对方服务端故障 | 红 |
| `unreachable` | DNS 失败 / 超时（8 秒）：网络或代理问题 | 红 |
| `blocked` | 3xx：不跟随重定向，防止明文被带去别处 | 红 |
| `no_models_api` | 400/404/405/422：对方没有可探的接口，**判定不了、不等于密钥无效** | 问号 |
| `unsupported` | 该键不适用：Azure（端点由 `*_BASE_URL` 决定）、Cloudflare、Bedrock 账号型凭据 | 问号 |

`unsupported` / `no_models_api` 这两种刻意不说成「失败」：拿不到证据就不下结论，只能保存后在对话里发一句话实测。明文只出现在请求体与出站请求头，不进响应、日志与审计（审计只记键名、结论、状态码）；客户端也不把它写进钥匙串。

## 7. 验证

```bash
TOKEN=$(cat "$HOME/Library/Application Support/PiMac/token")
curl -s http://127.0.0.1:8787/api/providers -H "X-PiMac-Token: $TOKEN"   # 清单：id/label/tier/note/entries[name,kind]
curl -s http://127.0.0.1:8787/api/secrets  -H "X-PiMac-Token: $TOKEN"   # secret 只回掩码，config 回明文
```

服务端行为由 `picore/tests/test_providers.py`（注册表、变体、tier、值校验）与 `picore/tests/test_secrets.py`（掩码、注入边界）钉住，探活由 `picore/tests/test_probe.py`（端点表、各 outcome 判定、三闸门、明文不落盘）钉住；客户端分类逻辑由 `macos/Tests/PiMacKitTests/KeychainStoreTests.swift` 的 `APIKeyNamesTests` 钉住，探活回执解析由 `macos/Tests/PiMacKitTests/SecretProbeTests.swift` 钉住。

## 8. 常见坑

- **`400 键名不在白名单`**：键名不在注册表。自定义变体只允许「注册表里已有的家族前缀 + `_API_KEY`」，不要随手编 `OPENAI_BASE_URL` 这类键。
- **`403`**：缺 token，或请求经过了代理（`require_local` 只接受本机直连）。
- **配了却没用**：PiCore 的密钥表是纯内存的，进程重启后需要客户端重连时重新推送；只写钥匙串、PiCore 未收到时会显示「PiCore 尚未收到任何密钥」。
- **钥匙串降级**：ad-hoc 签名下可能出现 `errSecMissingEntitlement` / `errSecInteractionNotAllowed`，界面会明确提示而不是静默失败。
