---
AIGC:
    Label: "1"
    ContentProducer: 001191440300708461136T1XGW3
    ProduceID: 52d7cbed3339caa07e492f0e7eefab0d_c6246493ed2611f1a20652540072b1e8
    ReservedCode1: PAruxSvHQ3a5n5L5CMXWynYbu4vebznAt42/gtG6/o7BhoerQAae/xqspZHGzBBayEJx3hzJ2kGDsSeIB2zxhKiQzmgWhFLXmWwN0PA5YauWmMIHd1/MyEYC5nztkHZdf1G7HK/aTnO9cW2DPy3Em92B5+K1oSylyJGgDH5knoYMCixYwqge5JVZlVM=
    ContentPropagator: 001191440300708461136T1XGW3
    PropagateID: 52d7cbed3339caa07e492f0e7eefab0d_c6246493ed2611f1a20652540072b1e8
    ReservedCode2: PAruxSvHQ3a5n5L5CMXWynYbu4vebznAt42/gtG6/o7BhoerQAae/xqspZHGzBBayEJx3hzJ2kGDsSeIB2zxhKiQzmgWhFLXmWwN0PA5YauWmMIHd1/MyEYC5nztkHZdf1G7HK/aTnO9cW2DPy3Em92B5+K1oSylyJGgDH5knoYMCixYwqge5JVZlVM=
---

# pi RPC / CLI 能力核对表

本表回答一件事：**PiMac 依赖的每一项 pi 能力，到底验证过没有、没验证的话降级成什么**。

评审 B4 指出"至少 7 处 FR 依赖未验证 pi RPC 能力"。本文逐条对齐，不写"应该能用"。

---

## 0. 验证前提（必须先看清这一节）

| 项目 | 事实 |
|---|---|
| 真实 `pi` 二进制 | **本机不可用**：`which pi` → `pi NOT FOUND` |
| 因此 | 本仓库全部 pi 交互结论，均来自 `picore/fake_pi/fake_pi.py`（423 行的 RPC 模拟器），**未对真实 pi 1.x 二进制做过一次实测** ；真机验证入口见 `picore/tests/test_real_pi.py`（`PIMAC_REAL_PI_BIN` 存在时才跑，默认 skip） |
| 探测机制 | `Engine.pi_version()`（`picore/picore/app.py:226`）执行 `pi --version`，5s 超时，取首行；失败返回 `None`，`/health` 的 `piAvailable` 为 `false` |
| 启动命令 | 固定 `pi --mode rpc`（`picore/picore/config.py:159`），`PI_BIN` 可覆盖；指向 `.py` 脚本时用当前解释器执行（`config.py:142`） |
| 就绪判定 | 首条合法 JSON 行或 `agent_ready`；20s 未就绪 → `PI_SPAWN_FAILED`（`picore/picore/rpc/process.py:1` 模块注释、`process.py:124` `wait_ready`） |

结论先说：**当前代码是"按 PRD 假设的 pi 协议"写的，不是"按实测的 pi 协议"写的**。真机接入前必须按 §6 逐项核对，任何一项对不上都会体现在命令/事件映射层。

---

## 1. 命令核对表（PiCore → pi）

七条命令 + 一条权限回传，全部在 `picore/picore/rpc/commands.py` 构造：

| 命令 | 构造位置 | 调用点 | 期望 pi 回应 | 等待方式 | 状态 |
|---|---|---|---|---|---|
| `prompt` | `commands.py:28` `build_prompt` | `supervisor.py:217` `ProjectRuntime.prompt` | 无同步响应，靠事件流（`agent_start` … `agent_settled`） | `rpc.fire`（不等响应，`commands.py:206`） | fake_pi 已验证；真实 pi **未验证** |
| `steer` | `commands.py:35` | `supervisor.py:260` | 同上，追加到进行中的 turn | `fire` | fake_pi 已验证；真实 pi **未验证** |
| `abort` | `commands.py:42` | `supervisor.py:279` | 以 `agent_settled` 收尾 | `fire` | fake_pi 已验证；真实 pi **未验证** |
| `get_messages` | `commands.py:46` | `supervisor.py:297` | 同步响应（`result` / `*_result`），内容含消息数组 | `rpc.request`（30s 超时，`commands.py:177`） | fake_pi 已验证；真实 pi **未验证** |
| `new_session` | `commands.py:50` | `supervisor.py:301` | 同步响应，需能从响应里挖出 `sessionId` | `request` | fake_pi 已验证；真实 pi **未验证** |
| `switch_session` | `commands.py:54`（带 `sessionId`） | `supervisor.py:317` | 同步响应 | `request` | fake_pi 已验证；真实 pi **未验证** |
| `compact` | `commands.py:58` | `supervisor.py:331` | 同步响应 | `request` | fake_pi 已验证；真实 pi **未验证** |
| `extension_ui_response` | `commands.py:62` `build_ui_response` | `supervisor.py:339` `deliver_permission` | 无同步响应 | `fire` | fake_pi 已验证；真实 pi **未验证** |

### 1.1 响应识别的兜底设计（因为没验证过）

`is_response`（`commands.py:87`）不依赖 pi 的单一响应类型名，而是三条并列判据：

1. `type ∈ RESPONSE_TYPES = {"result", "response", "reply", "ack"}`（`commands.py:71`）；
2. `type.endswith("_result")`；
3. 消息体里出现 `"result"` 字段。

并且 `type ∈ EVENT_TYPES`（`commands.py:72`）时一律**不算**响应，避免事件被误判成响应而提前唤醒等待者。`type == "error"` 且带 `id` 也算响应（`commands.py:87` 分支），使 `request` 能抛 `RPC_PARSE_ERROR` 而不是死等 30s。

这条兜底正是"未验证"的补偿：只要 pi 的响应能被上面三条击中任意一条，配对就能工作。

### 1.2 参数形态上的未验证点

| 未验证项 | 当前实现 | 若真实 pi 不接受的降级 |
|---|---|---|
| 图片字段名 | `images: [{mime, data, name?}]`（`commands.py:128` `prepare_images`） | 单张 >4MB 抛 `FILE_TOO_LARGE`；>2048px 只记 warning 不强缩（`commands.py:19`、`commands.py:20`）——若 pi 拒收大图，客户端先缩，服务端不兜底转码 |
| 单轮并发 | `prompt` 时已有 turn → `AGENT_BUSY`（`supervisor.py:217`） | 不支持并行多轮；只能 `steer` 追加或 `abort` |
| `sessionId` 字段位置 | `_extract_session_id`（`supervisor.py:565`）从响应多个候选键里找 | 找不到就保留原 `sessionId`，不影响主流程 |

---

## 2. 事件核对表（pi → PiCore）

`EVENT_TYPES`（`commands.py:72`）声明 11 个事件，实际消费情况：

| 事件 | 消费位置 | 转成 Bridge 消息 | 状态 |
|---|---|---|---|
| `agent_start` | `supervisor.py:399` | `event`（`event="agent_start"`），同时状态置 busy | fake_pi 已发过；真实 pi **未验证** |
| `message_update` | `supervisor.py:411` → `events.extract_delta`（`events.py:36`） | `stream.delta`（合批后） | fake_pi 已发过；真实 pi **未验证** |
| `tool_execution_start` / `_update` / `_end` | `supervisor.py:423`（`startswith("tool_execution")`） | `event`（`tool_execution_<phase>`，带 `toolCallId/name/args/result/error`） | fake_pi 已发过 start/end；**update 未验证** |
| `extension_ui_request` | `supervisor.py:494` `_open_permission` | `ui.request`（四类 payload）或 `event(ui.unsupported)` | fake_pi 已发过（四型可强制） |
| `session_created` | `supervisor.py:445` | `session.created` | fake_pi 已发过；真实 pi **未验证** |
| `session_switched` | `supervisor.py:445` | `session.switched` | fake_pi 已发过；真实 pi **未验证** |
| `agent_settled` | `supervisor.py:467` → `_finish_turn`（`supervisor.py:473`） | `turn.ended` | fake_pi 已发过；真实 pi **未验证** |
| `message_start` / `message_end` | **未显式消费**，落到 `events.normalize_event`（`events.py:157`）兜底成 `event` | `event` | 仅兜底，真实 pi **未验证** |

### 2.1 增量文本的提取假设

`extract_delta`（`events.py:36`）与 `DELTA_KIND_MAP`（`events.py:11`）假设：delta 的类型名可能是 `text_delta` / `text`（→ text）、`thinking_delta` / `thinking` / `reasoning`（→ thinking）、`tool_delta` / `tool`（→ tool）；messageId 缺失时用 `_message_id`（`events.py:24`）依次尝试 `messageId` / `message_id` / `id`。

- 若 pi 的增量类型名不在映射表：该条 `message_update` 被**丢弃**（`supervisor.py:411` `if delta is None: return`），前端表现为"这段没有流式输出，但 turn 会正常结束"。这是明确的降级行为，不是丢消息 bug。
- 若 pi 一次性给整段而非增量：`stream` 仍会按 24ms/20 字符切片（`config.py:82`、`config.py:83`），seq 语义不受影响。

### 2.2 turn 生命周期假设

- "一轮结束"只认 `agent_settled`（`supervisor.py:467`）。若 pi 不发该事件，turn 永不结束、`AGENT_BUSY` 会锁死后续 `prompt`，客户端只能 `abort`。这是**最高风险的未验证假设**，接入真机时优先核对。
- `abort` 不发 `agent_settled` 时同样只能依赖 `abort` 分支自身的状态处理。

---

## 3. 未验证项与降级策略（对应评审 B4 的 7 处依赖）

| # | 依赖的 FR / 能力 | 用到的 pi 能力 | 未验证点 | 当前降级 / 兜底 |
|---|---|---|---|---|
| 1 | FR-201 流式对话 | `message_update` 增量 | 增量字段名、增量粒度 | 类型名不匹配则该帧丢弃；整段也可被切片；`stream.ring_size`=8192 支持补发 |
| 2 | FR-202 中止 | `abort` + `agent_settled` | `abort` 后是否必发 `agent_settled` | 未发则 UI 停在"运行中"，用户可再次 abort；服务端不伪造 `turn.ended`（避免假结束） |
| 3 | FR-301 会话切换 | `new_session` / `switch_session` 同步响应 | 响应结构、`sessionId` 字段名 | `_extract_session_id` 多键兜底（`supervisor.py:565`）；取不到就沿用旧值 |
| 4 | FR-302 历史消息 | `get_messages` | 返回体结构（消息数组位置） | 原样透传给客户端 `messages.result`，不在服务端重组；前端按 schema 宽松解析 |
| 5 | FR-303 压缩 | `compact` | 是否存在该命令、响应形态 | 命令照发；若 pi 返回 `error`，`request` 抛 `RPC_PARSE_ERROR` 并把 pi 的错误文本透出 |
| 6 | FR-401~406 权限确认 | `extension_ui_request` / `extension_ui_response` | 事件字段名（`method`/`kind`/`uiType`）、回答字段名 | 三字段都试；四类 kind 归一化；无法归一化 → `event(ui.unsupported)` + 审计，不静默吞 |
| 7 | FR-501~504 文件与变更浏览 | **不依赖 pi**（PiCore 自实现 `/fs/*`、`/git/*`） | — | 无 pi 依赖，已由 pytest 覆盖；`git` 不可用时 `gitAvailable=false` |

除上表外，还有两项**已声明但未落地**：

| 项 | 事实 | 影响 |
|---|---|---|
| pi 版本门禁（PRD §11.3 要求锁定 1.x） | `PI_VERSION_UNSUPPORTED` 仅存在于 `picore/picore/errors.py:17` 与 `protocol/bridge.schema.json:201`，**全仓无抛出点**；`pi_version` 只用于 `/health` 与 `hello.ack` 展示 | 版本不匹配不会拒绝启动，只会显示版本号 |
| 后台任务（PRD 标 P0 的扩展契约） | 无对应 RPC 命令构造与事件消费 | 该能力当前不可用，详见 `docs/REVIEW_FIXES.md` |

---

## 4. fake_pi 覆盖范围

`picore/fake_pi/fake_pi.py`（423 行）是当前**唯一的 pi 替身**，pytest 通过 `picore/tests/conftest.py` 的 `PI_BIN` 指向它（`conftest.py` 中 `monkeypatch.setenv("PI_BIN", fake_pi_path())`）。

### 4.1 已覆盖的命令与事件

| 类别 | 覆盖内容 |
|---|---|
| 命令 | `prompt`（`fake_pi.py:186`）、`steer`（`:188`）、`abort`（`:198`）、`get_messages`（`:203`）、`new_session`（`:206`）、`switch_session`（`:214`）、`compact`（`:225`）、`extension_ui_response`（`:228`） |
| 事件 | `agent_start`、`message_update`（逐片）、`tool_execution_start/end`、`extension_ui_request`、`session_created`、`session_switched`、`agent_settled` |
| 对话框 | 四类可强制：`FAKE_PI_UI_METHOD=select\|confirm\|input\|editor`（`fake_pi.py:19`、分支 `:371`） |
| 会话落盘 | `FAKE_PI_SESSION_DIR`（`:15`），默认 `<cwd>/.fake-pi-sessions`，写 `.jsonl`（`:251`） |
| 版本 | `FAKE_PI_VERSION`（`:23`），默认 `fake-pi 1.0.0 (pi --mode rpc emulator)`（`:43`） |

### 4.2 故障注入（`FAKE_PI_MODE`）

| 模式 | 行为 | 用于验证 |
|---|---|---|
| `normal` | 正常跑完一轮 | 主链路、e2e |
| `crash` | 就绪前退出（`:145`） | `PI_SPAWN_FAILED` / `PI_CRASHED` 与重连提示 |
| `no_ready` | 保持沉默不就绪（`:162`） | 20s 就绪超时 |
| `garbage` | 输出非 JSON 行（`:148`） | `RPC_PARSE_ERROR` 与日志降噪 |
| `exit_mid_turn` | 收到 prompt 后中途崩（`:343`） | turn 中断、`turn.ended(status=error)` |
| `flood` | 大量帧冲击（`:308`） | 发送队列背压（`ClientConnection` maxsize=2048） |
| `hang_turn` | 永不 settle（`:288`） | `AGENT_BUSY`、客户端静默看门狗、`abort` 路径 |

### 4.3 fake_pi 未覆盖（因此完全无验证）

- `tool_execution_update`（中间更新帧）；
- `message_start` / `message_end`（只有 `message_update`）；
- 真实 pi 的错误响应结构（fake 的错误体是自造的）；
- 图片输入的真实处理（fake 只回显数量）；
- 真实 `.jsonl` 会话文件格式（fake 写的是简化结构）。

---

## 5. 依赖不满足时的整体降级

| 场景 | 表现 | 用户可见提示 |
|---|---|---|
| 未安装 pi（`PI_BIN` 无效） | `Engine` 启动时告警（`app.py:135`），`/health` `piAvailable=false` | 首页提示"未找到 pi 可执行文件（PI_BIN=...）"；建项目/对话返回 `PI_NOT_FOUND` |
| pi 启动失败 | `PI_SPAWN_FAILED`（503） | 提示检查 pi 安装与 `--mode rpc` 支持 |
| pi 中途崩溃 | `PI_CRASHED`（502），turn 以 `status=error` 结束 | 顶部横幅"pi 进程已退出"，可一键重试 |
| pi 不响应某请求 | `RPC_TIMEOUT`（504，默认 30s，`config.py` `rpc_timeout`） | 请求级错误提示，不影响其他会话 |
| 版本不匹配 | 仅展示版本号，不拦截 | 无提示（已知缺口） |

---

## 6. 真机接入前的核对清单

拿到真实 `pi` 1.x 后，按下面顺序核对，每步都有明确的"通过判据"，任何一条失败就在 §1/§2 表里把对应项标为"已证伪"并调整映射层：

1. `pi --version` 首行可解析 → `GET /health` 的 `piVersion` 非 `null`。
2. `pi --mode rpc` 启动后 20s 内输出首条合法 JSON 行 → `POST /projects` 后首轮对话不报 `PI_SPAWN_FAILED`。
3. 发 `prompt` 后依次收到 `agent_start` → 若干 `message_update` → `agent_settled` → 前端流式文本连续、`turn.ended` 出现。
4. 核对 `message_update` 的增量字段名是否落在 `DELTA_KIND_MAP`（`events.py:11`）内；不在就补映射，并同步 `protocol/bridge.schema.json`。
5. 发 `get_messages` / `new_session` / `switch_session` / `compact`，确认响应能被 `is_response`（`commands.py:87`）识别且 30s 内返回。
6. 触发一次权限询问，确认四类 kind 都能归一化（`events.py:106`），且回答后 pi 能继续执行。
7. 检查 `<sessions_root>/*.jsonl` 真实格式与 `picore/picore/sessions.py` 的读取假设是否一致。
8. 全部通过后，把本文件 §1、§2 的"未验证"逐项改为"已验证（pi x.y.z）"。

---

## 7. 与 PRD 的对应

| PRD 位置 | 本表对应 |
|---|---|
| §7.2 pi 命令集 | §1 命令核对表 |
| §7.3.2 消息族 | §2 事件核对表 |
| §8.4 权限确认中心 | §3 第 6 项 |
| §11.3 兼容性（pi 锁定 1.x） | §3 末表"pi 版本门禁未落地" |
| 评审 B4 | §3 全表；`docs/REVIEW_FIXES.md` B4 条目 |
| 评审附录 B | 本文件 |
*（内容由AI生成，仅供参考）*
