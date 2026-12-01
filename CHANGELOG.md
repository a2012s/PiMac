# 更新日志

本文件记录 PiMac 的重要变更。格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

说明：PiMac 在首次公开前以私有仓库开发，历史提交集中在同一天完成，因此首个条目按能力域归类，而不是逐条列出提交。`picore` 版本记录在其 `pyproject.toml`，`pimac-web` 版本记录在其 `package.json`，两者独立演进。

## [Unreleased]

### 计划中

- 补齐三端协议一致性的自动交叉校验（目前只有 Python 侧 `test_schema.py` 在守）。
- 提升 Web 组件层测试覆盖，并引入覆盖率门槛。
- 评估签名 / 公证 / DMG 打包，改善「下载即用」体验。

## [0.3.1] - 2026-12-02

### 新增

- **token 用量展示（对齐 pi TUI footer）**：新增 `usage.message` / `usage.session` 两帧。每条 assistant 消息头部显示 `↑输入 ↓输出 R缓存读 W缓存写 $成本` 与模型名；输入框下方状态行显示会话累计与上下文占用（形如 `↑13k ↓77 · 上下文 13k/131k（10.1%）`）。数据直接取 pi 的 `message.usage`，不做二次换算；`contextTokens` 取最近一次请求的 prompt 体量，不是历史累加。
- **自定义 provider：阿里云百炼 Token Plan**（注册表第 22 家）。键名 `BAILIAN_API_KEY` 由 `~/.pi/agent/models.json` 的 `apiKey` 引用环境变量生效，PiMac 只负责注入；探活打 `token-plan.cn-beijing.maas.aliyuncs.com` 的 OpenAI 兼容端点。刻意不收 `BAILIAN_BASE_URL`（pi 读 models.json 的 `baseUrl`，不读环境变量）。
- **错误信息可复制**：统一 `ErrorNotice` 组件，错误文本可选中，并提供「复制」按钮；覆盖对话区、输入框上方与设置页同步失败三处。
- **Enter 即发送**（Shift+Enter 换行），输入框占位文案同步更新。
- 状态行显示本轮进度：`pi 正在思考…（已 12s）` / `正在输出…（已 12s）` / `pi 正在思考或执行工具…（已 20s · 静默 9s）`。

### 修复

- **真实 pi 联调的三处缺口**（此前测试全部跑在 `fake_pi` 替身上，真实 `pi --mode rpc` 从未联调）：
  - **就绪握手**：pi 的 rpc 模式启动后不主动输出任何帧，PiCore 只等 stdout，双方互等到 `spawn_timeout` 后误报 `PL_SPAWN_FAILED: pi 在 20s 内未就绪`。改为 spawn 后主动发一条只读 `get_state`，响应在 `PiProcess` 内部消费（`rpc/process.py`）。
  - **`prompt` / `steer` 字段名**：pi 协议要求 `message`，PiCore 发的是 `text`（`rpc/commands.py`）。
  - **turn 收尾与增量外形**：pi 的末尾是 `turn_end → agent_end`（没有 `agent_settled`，那是 `fake_pi` 自造的），增量在 `assistantMessageEvent.delta` 而不是 `delta`（`rpc/supervisor.py`、`rpc/events.py`）。
- **多轮消息被整段丢弃**：真实 pi 的事件不带 message id，此前统一落成 `message-unknown`；而 `seq` 每轮从 1 重算，客户端按 messageId 记录 `highestSeq` 去重，于是第二轮起的所有增量都被判为重复丢掉（现象：第一条能回，之后发什么都没反应）。改为按轮次生成 `<turnId>-assistant`。
- **界面不刷新的根因**：`AppModel` 只广播自己的 `objectWillChange`，`SessionStore` / `WorkspaceStore` 的变更没有转发，流式增量进了 store 但 SwiftUI 从不重绘（现象：消息发出去了、日志里也有回复，界面静止不动）。`AppModel` 现订阅两个子 store 并转发。
- **流式渲染卡顿**：流式期间不再逐帧做 Markdown 全量解析（原为 O(n²)）、折叠的思考内容不参与布局、自动贴底改为 150ms 节流且不带动画（原实现每帧一次 `withAnimation`，动画在主线程排队叠加）。
- **保存密钥误报「密钥值格式不受支持」**：客户端要求"值必须等于裁剪后的值"，从控制台复制的 key 带尾随换行就被判 `errSecParam`，而服务端本就会 `strip()` 后收下。改为先裁剪再入库，并拒绝内部含控制字符的值。
- 断线恢复后清除过期错误提示，不再出现「已连接」与「连不上」并存。
- provider 探活端点表补充百炼，`PROVIDERS` 由 21 家增至 22 家（文档、README、测试同步）。

### 变更

- `docs/PROTOCOL.md` 与 `protocol/bridge.schema.json` 补充 `usage` 消息族（`usage.message`、`usage.session`）。
- `.gitignore` 收录本机临时产物目录 `temp/`。

## [0.3.0] - 2026-12-01

### 新增

- **测试连接（探活）**：设置面板「API Key」输入框下方新增「测试连接」按钮。输入框有值就用输入值验一次（不写钥匙串），为空则测 PiCore 内存里已存的那个；结果按 `verified` / `rate_limited` / `unauthorized` / `no_models_api` / `unsupported` 等结论分色渲染，并附端点、HTTP 状态码与耗时。
  - 后端：`POST /api/secrets/probe`（`picore/picore/api/http.py`、`app.py` 的 `probe_secret`），由 `picore/picore/probes.py` 覆盖 18 家 provider 的模型列表端点；8 秒超时、响应体截断 64 KiB，不跟随重定向，**只验密钥、不产生模型调用费用**。
  - 判定口径：`verified` / `rate_limited` 视为可用；`unauthorized` / `server_error` / `unreachable` / `blocked` 为失败；`no_models_api` / `unsupported` 明说「判定不了、不等于密钥无效」，不做无证据的结论。
  - 安全：明文只出现在请求体与出站请求头，不进响应体、日志与审计（审计只记键名、结论、状态码）；新增 `SecretStore.probe_value` 只服务于探活，与面向 UI 的 `plain_value` 分工。
  - 客户端：`PiCoreHTTPClient.probeSecret(name:value:)`、`AppModel.probeAPIKey(name:value:)`、`SettingsView` 结果行；输入一改即作废旧结论。
- **测试**：`picore/tests/test_probe.py`（22 项，端点表完整性、各 outcome 判定、认证头摆放、三闸门、明文不落盘）、`macos/Tests/PiMacKitTests/SecretProbeTests.swift`（回执解码 6 项）。
- **文档**：`docs/PROVIDERS.md` 新增「6. 测试连接（探活）」；`README.md` 端点表与安全表补齐 `POST /api/secrets/probe`。

## [0.2.0] - 2026-12-01

首个公开快照。

### 新增

- **PiCore 桥接服务**：把 `pi --mode rpc` 封装成带认证的本地 HTTP + WebSocket 服务，提供会话管理、流式对话、权限审批与文件只读浏览。
- **Provider 注册表**：按 provider 声明区分密钥型与配置型，密钥注入由注册表驱动，新增 provider 不再改散落的判断分支。
- **macOS 原生客户端**：SwiftUI 窗口、会话列表、流式渲染、权限卡片、Diff 查看、设置面板按 provider 注册表渲染、登录项开关、应用图标接入打包链路。
- **手机端 PWA**：连接 PiCore、会话切换、流式对话、权限审批、Diff 与文件只读浏览。
- **协议单一真源**：`protocol/bridge.schema.json` 定义全部消息与字段，三端共用。
- **质量门禁**：`scripts/check-all.sh` 一键跑架构约束、基线增长、重复代码、文档符号引用、安全规则与三端测试。
- **文档**：需求与实现计划、协议说明、Provider 说明、复核清单、人类验收清单。

### 安全

- 子进程环境改为白名单透传，不再整份继承宿主环境变量。
- 令牌按整串比对，不做前缀匹配。
- 会话路径加固，钉住软链逃逸与目录穿越。
- Markdown 链接走协议白名单，补 XSS fixture。
- 配对流程改为按码计数并回收对象，抑制暴力尝试。
- 文件操作走 `_trash` 并统计容量，不做不可逆直删。
- 配置写入原子替换并保留 `.bak`。

### 变更

- 文档中的代码位置引用由行号改为符号名，避免代码改动后锚点失效。
- 仓库移除被误跟踪的 Python 打包生成物，补充 `.gitignore` 规则。

### 已知限制

- 无代码签名与公证，分发产物为 ad-hoc 签名，他人下载后会被 Gatekeeper 拦截，需要手动放行。
- `web/` 单测侧重 `lib/` 与 `state/` 纯逻辑，React 组件覆盖有限且无覆盖率门槛。
- Swift 侧无静态安全规则（semgrep 对 Swift 支持有限），依赖 `swift test` 与架构检查。
- 依赖 `pi` 二进制的存在，需自行安装并确保可执行。
