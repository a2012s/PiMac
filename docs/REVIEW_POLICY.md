# 高风险改动独立复核策略

目标：让普通 PR 继续走作者自测 + CI，只在高风险改动上增加一次**另一个新上下文 Agent** 的独立复核。
复核不是多模型投票，也不替代门禁与人工验收；它只解决“作者自己写、自己看、自己说没问题”的盲区，同时用固定输入包和预算控制 token 消耗。

## 1. 什么时候触发

改动前或提交前运行路径分类脚本（纯确定性，0 模型 token）：

```bash
node scripts/check-review-needed.mjs --base origin/main
node scripts/check-review-needed.mjs --files protocol/bridge.schema.json
```

- 输出 `独立复核：需要` 并列出命中文件 → 合并前必须完成本策略的独立复核。
- 输出 `独立复核：不需要` → 按普通流程：作者自测 + 红→绿证据 + CI，不额外消耗复核 token。
- 同一 PR 只要命中任一高风险路径，整个 PR 都需要复核，不按 diff 行数或“只改一行”豁免。
- 普通测试、文档、UI 视图不命中；高风险路径的测试改动不单独触发，但应随对应实现一起送复核。
- 本策略自身、门禁脚本、CI workflow、PR/Issue 模板与工程约束入口也在高风险范围内（见第 2 节“门禁 / 规则 / CI 自身”），防止悄悄放宽判据或删掉自检。
- 分类规则由 `--self-test` 守住，`scripts/check-all.sh`、`.github/workflows/quality.yml` 的 `gates` 与周度巡检都会跑它，防止路径列表被删空后静默失效。

## 2. 高风险路径

下列路径与 `scripts/check-review-needed.mjs` 的规则一一对应；命中任意一项即高风险：

| 类别 | 路径（命中任意一条） | 为什么高风险 |
|---|---|---|
| 协议契约 | `protocol/**` | schema / fixtures 同时约束三端，字段、错误码、事件漂移会静默破坏兼容 |
| 会话切换与 RPC 子进程 | `picore/picore/sessions.py`、`picore/picore/rpc/**`、`picore/picore/tasks.py` | 会话归属与持久化、子进程生命周期、命令/事件顺序、后台任务取消 |
| 路径校验与文件 / Git 破坏性操作 | `picore/picore/paths.py`、`picore/picore/workspace.py` | 越界读写、符号链接绕过、checkout / revert 等不可逆工作区操作 |
| 权限 / 密钥 / 认证 / 配对 | `picore/picore/security.py`、`picore/picore/permissions.py`、`picore/picore/secrets.py`、`picore/picore/devices.py`、`picore/picore/pairing.py`、`picore/picore/envpolicy.py`、`picore/picore/config.py`、`picore/picore/share.py`、`picore/picore/api/auth.py`、`picore/picore/api/ws.py`、`picore/picore/api/http.py`、`macos/Sources/PiMacKit/Domain/PermissionCenter.swift`、`macos/Sources/PiMacKit/Support/KeychainStore.swift` | 令牌 / 配对 / 密钥、权限审批、只读模式与路径边界入口 |
| 三端传输与连接状态 | `web/src/bridge/**`、`web/src/state/model.ts`、`macos/Sources/PiMacKit/Transport/**`、`macos/Sources/PiMacKit/Support/WebSocketOpenCenter.swift` | 握手、重连、错误归一化、协议编解码，错了前端会静默失真 |
| 门禁 / 规则 / CI 自身 | `.github/**`、`AGENTS.md`、`docs/REVIEW_POLICY.md`、`docs/AI_QUALITY_RULES.md`、`scripts/check-all.sh`、`scripts/check-*.mjs`、`scripts/gate-*.sh`、`scripts/git-hooks/**`、`scripts/weekly-patrol.sh`、`scripts/arch-baseline.json`、`scripts/test-gap-allow.json` | 改动能放宽判据、扩大白名单或删掉自检；必须由作者之外的新上下文 Agent 复核 |

新增或重命名敏感模块时，同步更新本文档、分类脚本和它的 self-test。

## 3. 独立复核怎么做

复核者必须是**另一个新上下文 Agent**，不能由作者用原上下文复述“我已经检查过”；不要求更换模型供应商。
作者准备一个最小复核包（贴在 PR 或交给复核 Agent）：

1. 分支 / 基线与改动清单：`git diff --stat <base>...HEAD` 与完整 `git diff <base>...HEAD`（本轮未提交改动则给工作区 diff）。
2. 直接相关的被改文件全文（只限本 PR 改动及直接调用方，不附全仓）。
3. 红→绿证据：实现改坏时的 FAIL 输出（≤ 80 行）+ 修复后相关测试命令与输出摘要。
4. 作者自答四问里的“最可能失败路径”一条。

复核 Agent 的步骤：

1. **只读复核包**：不重读全仓、不翻无关文档、不看历史提交；按需最多读 2 个直接相关文件。
2. 按第 2 节命中类别逐项检查：协议前后向兼容、跨会话隔离、路径边界、认证与授权、不可逆操作保护、回归测试是否真能红。
3. 只跑与改动直接相关的最小确定性测试（单文件 pytest / `swift test --filter` / 单文件 vitest / 相关脚本）；**不跑 `real-pi-full`、不调用模型轮次**。涉及真实 pi 时只跑契约层或 `fake_pi`，并在结论里写明未覆盖模型轮次。
4. 不重跑完整 L0 / CI（作者和 CI 已经跑过）；只有怀疑环境问题时才请作者重跑。
5. 只输出结论，不自动改代码、不自动合并。

### 预算（控制 token）

- 输入范围：diff ≤ 800 行，复核包估算 ≤ 30k input tokens；超出先拆窄 PR，或只送关键文件 diff + 直接调用点。
- 复核 Agent：工具调用 ≤ 5 次，结论 1 轮，输出 ≤ 300 字。
- 作者修复复核指出的问题后，只补增量 diff 再确认，不重送整包。
- 普通 PR 不触发本流程（0 额外 token）；不自动开启多模型/多 Agent 并发复核。

### 复核结论格式

```text
独立复核结论：通过 / 有条件通过 / 阻塞
复核范围：diff（...）+ 文件（...）+ 命令（...）
发现风险：
1. [阻塞/建议] 问题 + 证据 + 建议
未验证项：（明确写出没跑真实模型轮次、没覆盖的环境等）
```

把复核 Agent 类型（新上下文）、复核命令与结论填进 PR 模板“独立复核（仅高风险）”一节；不能只写“已看过”。存在“阻塞”项时不得合并；“有条件通过”必须把条件落成后续 Issue 或任务卡。最终是否合并仍由人决定，独立复核不绕过分支保护与人工验收。

## 4. 边界

- 独立复核不替代 `scripts/check-all.sh`、CI、红→绿证据与 `docs/HUMAN-ACCEPTANCE.md` 人工签字。
- 不要求多模型、不引入自动修复 Agent；复核只读、只报告。
- 如果路径分类误报，先按高风险复核一次，再在后续改动中调整规则与 self-test，不要临场跳过。
