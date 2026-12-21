# PiMac 三批效率能力验收报告

- 日期：2026-12-21
- 验收对象：commit `3d79123`（feat(workflow): 三批效率能力）
- 验收范围：`picore/`（Python 后端）、`macos/`（SwiftUI 客户端）、`web/`（PWA 手机端）
- 验收方式：阅读三端实现与协议定义，交叉核对调用链；运行全量测试与仓库门禁；对关键边界做静态推理。
- 行号说明：文中 `:123` 形式的行号锚点均对应 commit `3d79123`，仅用于本次验收定位；符号名引用与行号无关。
- 总体结论：**核心链路可用，但存在 3 个需要在下一个补丁修掉的实际 bug（其中 1 个跨项目串话影响两端），以及若干功能未闭环项。** 不建议在修掉 P1 之前把「崩溃自恢复 / 重试本轮」当作已验收通过。

---

## 1. 验收环境与结果

| 项目 | 命令 | 结果 |
|---|---|---|
| Python 核心 | `env -u BAILIAN_API_KEY .venv/bin/python -m pytest -q` | 375 passed / 4 skipped |
| macOS | `swift test --disable-sandbox` | 93 passed / 0 failed |
| Web | `npx tsc --noEmit && npx vitest run` | 140 passed（10 文件） |
| Web 构建 | `npm run build` | 成功 |
| 架构 / 基线 / 文档引用 | `check-arch --diff`、`check-baseline-growth`、`check-doc-refs` | 通过 |
| 版本 / 协议样例 | `check-version.mjs`、`gen-protocol-fixtures.mjs --check` | 通过（56 条样例） |
| 安全 | `semgrep --config semgrep/pi-guard.yml --severity ERROR --error --quiet` | 通过 |
| 提交后门禁 | `git commit` 触发的 L0 自检 | 通过 |

说明：pytest 必须 `env -u BAILIAN_API_KEY` 运行；宿主环境变量会污染 `tests/test_secrets.py`（15 failed），这是既有问题，与本次改动无关。

---

## 2. 三批需求逐项验收

| 批次 | 需求 | 状态 | 说明 |
|---|---|---|---|
| 1 | 崩溃自恢复 | **部分通过** | 服务端收尾完整；但两端「重试本轮」有跨项目串话（BUG-1），Web 发送失败无法重试（BUG-3） |
| 1 | 模型/思考选择 | 通过 | 三端均接入 `get_available_models` / `set_model` / `set_thinking_level`，有解码测试 |
| 1 | steer 追加 | **部分通过** | 服务端与 Web 可用；macOS 发送失败无用户可见反馈（BUG-2） |
| 1 | 系统通知 | **部分通过** | macOS 可用；Web 移动端因浏览器限制实际收不到（GAP-1） |
| 1 | 变更操作（打开/还原/提交） | 通过 | 三端接线完整，服务器路径校验与审计齐全；`git_commit(paths)` 有语义缺陷（BUG-5，当前 UI 未触发） |
| 2 | 检查点回退 | **部分通过** | 创建/列表/回退链路可用；服务端无未提交改动冲突保护（BUG-6） |
| 2 | 任务级 Plan 模式 | **部分通过** | 开关与前缀生效；`steer` 绕过前缀，且模型可能不遵守文本约束（GAP-2） |
| 2 | 上下文/成本治理 | 通过 | 三端解析 `usage.message` / `usage.session`，Web 有 ≥80% 预警与 `usage.test.ts` |
| 2 | 会话搜索 | 通过 | 三端接入关键词过滤；Web 并发请求有竞态（BUG-8） |
| 3 | worktree 并行工作台 | **部分通过** | macOS 可用；Web 端未实现（GAP-3）；服务端 path 参数无根校验（BUG-7） |
| 3 | 跨会话收件箱 | **部分通过** | macOS 仅显示数量；Web 未实现（GAP-3）；崩溃状态无清除入口（GAP-4） |
| 3 | 手机端补齐 | **部分通过** | 会话操作/变更/运行态控制已补；worktree、收件箱、通知未补齐（GAP-1/3） |

---

## 3. Bug 清单

### P1 —— 建议在下一个补丁修复

#### BUG-1：跨项目切换后「重试本轮」会发送上一个项目的 prompt（两端）

- **证据**
  - `macos/Sources/PiMacApp/AppModel.swift` 的 `AppModel` 私有属性 `lastPromptText`（在 `sendPrompt()` 中赋值） 定义 `lastPromptText`；`:964` 空闲分支赋值；`:903-920` `selectProject` 清理了 `sessionState/availableModels/planMode/canRetryLastTurn`，**没有清 `lastPromptText`**；`:244`、`:371` 又用 `lastPromptText != nil` 设置 `canRetryLastTurn`。
  - `web/src/state/model.ts` 的 `lastPromptText` 定义 `lastPromptText`；`:1002` 赋值；`:866-890` `selectProject` 的 `patch({...})` 同样遗漏；`:443`、`:660` 用它设置 `canRetryLastTurn`。
- **复现**：项目 A 发一轮 prompt → 切换到项目 B → 项目 B 的 pi 崩溃或本轮出错 → 出现「重试本轮」→ 点击，实际把 A 的 prompt 发给 B。
- **影响**：跨项目内容串话，可能把 A 项目的指令（含路径、密钥相关上下文）在 B 项目执行。
- **建议**：两端 `selectProject` 的清理分支都加上 `lastPromptText = nil` / `this.lastPromptText = null`；并为 `lastPromptText` 附带 `projectId`，重试时校验归属，双保险。

#### BUG-2：macOS 端 steer 发送失败后，输入被清空且没有任何反馈

- **证据**：`macos/Sources/PiMacApp/AppModel.swift` 的 `sendPrompt()`（steer 分支）——streaming 分支先 `composerText = ""`、`sessions.appendUserPrompt(text)`，随后 `bridge.steer` 失败只写 `lastError`，既不 `toast`、也不恢复输入或提供重试。对比同方法空闲分支（`:961-973`）有 `sessions.failTurn(...)` 和 `canRetryLastTurn = true`。
- **影响**：用户以为追加指令已发出，实际服务端没收到，界面表现为「消息发了没反应」。
- **建议**：失败时恢复 `composerText` 或移除刚追加的本地条目，并给出 `toast`；与 Web 端 `sendPrompt` 的 steer 失败分支（`:995-1001`）对齐。

#### BUG-3：Web 端 prompt/steer 发送失败后本地回显不撤销，且无法重试

- **证据**：`web/src/state/model.ts` 的 `sendPrompt()`——两个分支都先 `patch({ entries: [...entries, entry], sending: true })`，失败时只 `patch({ sending: false })` + toast；空闲分支失败时还保持 `canRetryLastTurn: false`（`:1008`）。
- **影响**：连接断开时用户看到一条“已发送”的用户消息，没有回应，也没有「重试本轮」入口，只能手动重新输入。
- **建议**：发送失败时移除刚追加的本地条目（按 `entry.key`），并设置 `canRetryLastTurn = true`；保留 `lastPromptText`。

### P2 —— 建议排期修复

#### BUG-4：崩溃时双通知 / 双错误提示

- **证据**：服务端 `_handle_exit` 先广播 `turn.ended{status:"error",reason:"pi-crashed"}` 再广播 `event:pi.exit`。Web 的 `turn.ended`（`:443-445`）和 `pi.exit`（`:652-664`）都调用 `toast` + `notify`；macOS 的 `.turnEnded`（`:244-248`）与 `handlePiExit`（`:364-375`）同样重复。
- **影响**：用户连续收到两条系统通知，降低可信度。
- **建议**：`pi.exit` 分支只补状态收尾，若 `reason == "pi-crashed"` 则跳过通知；或统一在 `turn.ended` 处理，`pi.exit` 只记录 `lastError`。

#### BUG-5：`git_commit(paths=...)` 会提交暂存区里的其他文件

- **证据**：`picore/picore/workspace.py` 的 `WorkspaceService.git_commit`，注释写「`paths` 非空时先只暂存这些路径再提交」，但实现是 `git add -A -- paths` 后直接 `git commit -m text`（不带 `-- paths` 或临时 index）。若暂存区已有其他文件（用户点过「暂存全部」），会被一并提交。
- **影响**：当前三端 UI 都不传 `paths`，所以暂不可达；但 API 契约与注释不符，后续加「只提交选中文件」时会直接踩坑。同时 `staged.get("count", 0) == 0` 判断用的是工作区改动数，不是暂存区改动数，检查不精确。
- **建议**：要么修正注释为「提交当前暂存区」，要么用临时 `GIT_INDEX_FILE` 只构建指定路径的树来提交；检查改用 `git diff --cached --quiet`。

#### BUG-6：检查点回退是破坏性操作，服务端无冲突保护

- **证据**：`picore/picore/workspace.py` 的 `WorkspaceService.checkpoint_restore` 直接 `git checkout <commit> -- .` 并 `git rm` 多余文件，会覆盖工作区已跟踪文件的未提交改动；只有 UI 层二次确认，HTTP API 直接调用无保护。
- **影响**：调用方绕过 UI 或 UI 确认失效时可能丢失未提交工作。
- **建议**：回退前检查 `git status --porcelain`，有未提交改动时要求显式 `force: true`，或自动先打一个「回退前」检查点再执行。

#### BUG-7：`worktree_add(path=...)` 未限制路径范围

- **证据**：`picore/picore/workspace.py` 的 `WorkspaceService.worktree_add` 只检查「不能落在主工作树内部」和「目标已存在」，用户可传任意路径（如 `/tmp/xxx` 或别的仓库目录）并在那里创建 worktree。
- **影响**：配合 `POST /api/git/worktrees` 可在非预期目录创建目录并登记为项目，属于越权写入面（虽仍需 token）。
- **建议**：默认路径固定为 `<项目父目录>/<项目名>-<分支>`；自定义路径时要求位于项目父目录之下并做 `realpath` 前缀校验。

#### BUG-8：Web 会话搜索存在并发覆盖

- **证据**：`web/src/state/model.ts` 的 `refreshSessions()` 的 `refreshSessions()` 无请求序号/取消机制；`SessionDrawer` 虽有 250ms 防抖，但慢网络下先发出的旧请求可能后返回并覆盖新关键词的结果。
- **影响**：搜索结果显示过期列表。
- **建议**：为 `refreshSessions` 加单调递增的 requestId，只接受最新响应；或复用 AbortController。

### P3 —— 体验/一致性问题

- **BUG-9**：`web/src/state/model.ts` 的 `setPlanMode()` 的 `setPlanMode` 乐观更新 `planMode`，但服务端在非只读拒绝（如非法 projectId）时只回 `error`，前端不会回滚开关。
- **BUG-10**：macOS `AppModel.setPlanMode`（`:473-481`）和 `cycleThinkingLevel`（`:450-458`）在 bridge 未连接时静默 return，无 toast；Web 端有明确提示。
- **BUG-11**：`picore/picore/rpc/supervisor.py` 的 `prompt()`（`first_line`） 检查点 label 取 prompt 首行前 80 字符，长标题在 `checkpoint_list` 的 `%(subject)` 中会被截断；UI 无完整 label 查看入口。
- **BUG-12**：`GET /api/inbox` 的 `count` 只含待确认权限和崩溃 runtime，不含 busy；UI 文案「N 项待处理」不会因正在运行的任务增加，口径需文档明确。

---

## 4. 待完善功能

### GAP-1：Web 手机端系统通知实际不生效

`web/src/state/model.ts` 的 `notify()` 用 `new Notification(...)`，而 iOS Safari / 多数移动浏览器要求 Service Worker 的 `registration.showNotification()`；代码在 catch 里静默吞掉。`App.tsx` 顶栏仍提供「开启通知」按钮，用户授权后依旧收不到。需要改用 Service Worker 通知通道，或在不支持时隐藏入口并给出说明。

### GAP-2：Plan 模式是 prompt 文本约束，不是 pi 原生模式

`picore/picore/rpc/supervisor.py` 的 `PLAN_MODE_PREFIX` 的 `PLAN_MODE_PREFIX` 只前置在 `prompt()` 里（`:360-361`），`steer()` 不带前缀；模型是否遵守完全取决于提示词遵循能力。任务级 Plan 模式若要做成强约束，需要 pi 侧原生支持或工具层白名单（Plan 期间拒绝写类工具）。

### GAP-3：第三批的 worktree 与收件箱没有 Web 端入口

- worktree：仅 macOS 有新建/移除/侧栏展示；Web 的 `lib/http.ts` 只有 `fetchGitStage/Commit/Revert/Reveal`，没有 worktree 端点封装，UI 也无入口。
- 收件箱：仅 macOS 侧栏显示数量；Web 未消费 `GET /api/inbox`。
- 这两项是「手机端补齐」的直接缺口。

### GAP-4：崩溃状态没有显式清除入口

pi 崩溃后 runtime 状态保持 `crashed`，直到下一轮 `prompt()` 触发 `ensure_started()` 才重启。`/api/inbox` 会一直显示该项，用户只能靠发消息来「清理」，没有「重启该 runtime」按钮。

### GAP-5：Plan 模式 / 模型与思考选择不持久化

三者都只存在 PiCore runtime 内存态（`set_plan_mode` 注释明确「不改 pi 配置」），PiCore 重启后回到默认。对「任务级」语义可接受，但若期望跨重启保留，需要落到项目级配置并走原子替换 + `.bak`（见 AGENTS.md 第 8 条）。

### GAP-6：测试覆盖缺口

- Web 新增的 `SessionDrawer`、`FilesScreen` 没有组件测试；新增的会话搜索/变更操作/检查点恢复只靠模型层与人工点击。
- Swift 侧新增的模型/思考/Plan/worktree/检查点 UI 没有自动化（只有 `WorkflowModelsTests` 6 例解码测试）；`AGENTS.md` 已把这一点列为已知缺口。
- 协议一致性仍只有单侧报警（schema ↔ fixtures 有硬门禁，schema ↔ 三端实现靠 Python 侧测试），新增 `set_plan_mode` 的三端逐字段一致性没有交叉断言。

---

## 5. 建议修复顺序

1. **BUG-1**（两端 `selectProject` 清 `lastPromptText`，并给重试加项目归属校验）—— 防止跨项目串话，影响面最大。
2. **BUG-2 / BUG-3**（发送失败的反馈与本地回显回滚）—— 直接影响「steer 追加」和「崩溃自恢复」的可用性。
3. **BUG-4**（崩溃双通知去重）—— 小改动，明显改善体验。
4. **BUG-5 / BUG-6 / BUG-7**（后端 git 与 worktree 边界）—— API 契约与安全面，可在下个迭代处理。
5. **GAP-1 / GAP-3**（手机端通知与 worktree/收件箱入口）—— 属于第三批未闭环范围，建议单独排期。
6. **GAP-6**（测试补齐）—— 随上述修复同步补测试，避免回归。

---

## 6. 验收结论

三批能力的**主干链路已经打通并有自动化测试支撑**：崩溃收尾、steer、模型/思考、变更操作、检查点、Plan 模式、用量与搜索、worktree 登记、收件箱汇总均能在三端找到完整调用链，门禁与 L0 自检全绿。

但「可用」不等于「可交付验收」：P1 的 3 个 bug 会导致跨项目串话和用户可见的“发了没反应”；第三批的手机端通知、worktree、收件箱仍未闭环。建议按第 5 节顺序修复 P1 后重新验收核心链路，再把 GAP-1/3 作为独立迭代完成。
