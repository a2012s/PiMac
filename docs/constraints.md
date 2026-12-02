# 质量约束（可执行）

本文件解释 `AGENTS.md` 里每条规则为什么存在、怎么被机械保证，以及哪些地方**还没有**保证。
规则真源仍是 `docs/IMPLEMENTATION_PLAN.md` §1/§2；这里只记录可机检的落地方式。

## 为什么需要它

三端（Python 服务端 / Swift 原生壳 / React PWA）之间靠 JSON 协议连接，最容易退化的地方不是语法错误，而是**分层被悄悄打穿**：

- SwiftUI 视图直接 `Process()` 起 pi，等于把进程生命周期复制到 UI 里；
- `PiMacKit` 一旦 import SwiftUI，`swift test` 就必须起窗口，纯逻辑用例的毫秒反馈会变成秒级；
- Python 核心模块反向 import `api/`，路径校验这类纯函数再也没法单独验证；
- 前端组件直接 new BridgeClient，重连与 seq 补发逻辑会散落到每个组件里。

这些不会让测试立刻红——测试还是绿的，等到要改协议或加第二个入口时才集中爆发。所以约束必须是检查，不能只是文档。

## 检查清单

| 层 | 命令 | 抓什么 | 阻断 |
|---|---|---|---|
| 架构 | `node scripts/check-arch.mjs --strict` | 5 条分层规则（Swift Kit 无 UI / 视图无进程 / Python 核心无 fastapi / 前端 UI 无传输 / lib 是叶子） | 是 |
| 基线 | `node scripts/check-baseline-growth.mjs` | 有人把新违规录进 `scripts/arch-baseline.json` 混成"存量" | 是 |
| 安全 | `semgrep --config semgrep/pi-guard.yml --severity ERROR --error --quiet` | 裸 except、except pass、shell=True、eval/exec、verify=False、明文 HTTP、硬编码密钥、空 catch、只有日志的 catch、凭据进 localStorage、innerHTML、eval | 是（只拦 ERROR） |
| 重复 | `node scripts/check-dup.mjs --report-only` | 12 行窗口的结构性重复（跨 ts/tsx/py/swift） | 否（观察期） |
| 回归 | `pytest`（133）/ `swift test`（38）/ `tsc` / `vitest`（31） | 三端各自 | 是 |

一键：`bash scripts/check-all.sh`

## 基线语义（棘轮）

`scripts/arch-baseline.json` 按 `规则|文件|违例文本` 记次数。存量不阻断、新增立即失败。
当前基线**为空**：三端对 5 条规则是 0 违规，所以 `--strict` 直接可用，不需要基线兜底。

## semgrep 的口径（实测，别照抄旧文档）

- 默认有命中也是 **exit 0**；
- `--error` 才是"任意严重度命中即 exit 1"；
- `--warning` **不是合法参数**（exit 2）；
- "只拦 ERROR" 必须 `--severity ERROR --error` 叠加；全量上报另跑一次不带 `--severity`。

所以 ERROR 是"无条件该修"，WARNING 是"必须逐条判定"。判 WARNING 不是免责。

### 当前 6 条 WARNING 的判定

| 位置 | 形态 | 结论 |
|---|---|---|
| `picore/picore/rpc/process.py` | `except queue.Full: pass` | 保留。STOP 信号塞不进队列时直接走 killpg，行为等价 |
| `picore/picore/rpc/process.py` | 日志写入 `except OSError: pass` | 保留。日志失败不该拖垮进程停止流程 |
| `web/src/bridge/client.ts` | 空 catch（注释：已关闭，忽略） | 保留 |
| `web/src/bridge/client.ts` | 空 catch（注释：忽略） | 保留 |
| `web/src/lib/connection.ts` | 空 catch（注释：隐私模式 localStorage 不可写） | 保留，且这是设计说明 |
| `web/src/lib/connection.ts` | 空 catch（注释：同上） | 保留 |

这 6 条全部落在"尽力而为"路径上，且都有注释说明后果。**新增一条落在核心链路上就是 bug。**

## 已验证过什么（反向验证，不是"跑通了"）

架构 5 条规则逐条注入违规，均精确变红：Kit 引 SwiftUI、RootView 加 `Process(`、sessions.py 加 `import fastapi`、ChatView 加 `bridge/client`、ledger 加 `../state/model`。

semgrep 12 条规则用正例/反例夹具验证（夹具必须是 git 仓库——`paths.include` 在非 git 目录会静默 0 命中）：

```
12 条规则命中正例 13 次（verify-false 正例含两种写法）/ 反例 0 次 / 解析错误 0
门禁口径注入验证：web/src 加 eval → exit 1；sessions.py 加远端 http:// → exit 1
```

其余：两段相同代码 → dup exit 1；往空基线录一条 → `基线被放宽了：0 → 1 处` exit 1；暂存违规后 pre-commit exit 1。

## web 单测覆盖了什么（2026-12-01 补上）

`web/` 之前零测试，这是最危险的一端（一次改动 `state/model.ts` 就有 +92 行）。现在 `npx vitest run` 跑 126 个用例 / 9 个文件，以纯逻辑为主，另含三处组件交互：

| 文件 | 覆盖点 |
|---|---|
| `tests/connection.test.ts` | 地址归一（空值回同源、`host:port` 补 http、裸域名补 https、去尾斜杠）、ws/http URL 拼装、token 转义、localStorage 读写与损坏 JSON |
| `tests/ledger.test.ts` | seq 去重、同 seq 覆盖、乱序按 seq 重建、kind 分段、缺口 offset、续传水位 |
| `tests/markdown.test.ts` | 标题/围栏代码/未闭合围栏降级/`$$` 公式降级/列表/CRLF 等价 |
| `tests/transcript.test.ts` | 字符串与数组 content、toolCall↔toolResult 配对、unparsed 转 system 提示、秒→毫秒、未知角色跳过 |

### 写测试时抓到的真 bug（已修）

`SeqLedger.lastSeqMap()` 取的是"最大 seq"，而 `picore/picore/stream.py` 的补发契约写的是"**连续到手**的最大 seq，`lastSeq < n` 即表示 `lastSeq+1..n` 全缺"。

后果：收到 seq 1 和 3（重连乱序/丢包很常见）时客户端上报 3，服务端认为 1..3 都到了，**seq 2 永远不会补发，正文静默缺一段**。

修法：从 1 起连续往上数（`while (bucket.has(seq + 1)) seq += 1`）。变异验证：把实现退回取最大值，`tests/ledger.test.ts` 精确红在"中间有洞不能算"，还原后 31/31 绿。

## 环境坑（真实发生过一次）

`picore/.venv/bin/python` 曾软链到 `MarvisAgent/Versions/1.0.0.10508/...`，agent 运行时升到 10521 后该目录消失，**pytest 直接 `No such file or directory`**，而门禁只会显得"这一步失败"，看不出是环境问题。

所以：venv 一律用系统解释器建，不要用 agent 运行时里的 python。

```bash
cd picore && /opt/homebrew/bin/python3.11 -m venv .venv && ./.venv/bin/python -m pip install -e '.[dev]'
```

`check-all.sh` 现在会先检查 `.venv` 可执行性，坏了直接给出重建命令，而不是让 pytest 报一句莫名错误。

## 已知缺口（不要假装有覆盖）

1. **web 没有覆盖率门槛**：126 个用例仍以 lib/state 纯逻辑为主，组件只覆盖 `Composer` / `PermissionCard` / Markdown 渲染三处，`ChatView` 等主体视图仍为零覆盖，也没有 changed-line coverage。下一步是接 `@vitest/coverage-v8` + 改动行门禁，但那要先把组件测试跑起来（jsdom + 交互），成本明显更高。
2. **Swift 无 semgrep**：semgrep 对 Swift 支持弱，靠 `swift test`（81 个用例）+ 架构检查兜底。
3. **协议一致性只有单侧**：`protocol/bridge.schema.json` 是三端真源，但有脚本校验的只是 `schema ↔ fixtures`（`scripts/gen-protocol-fixtures.mjs --check`）；Swift/TS/Python 的字段与消息类型是否跟 schema 对齐仍无交叉断言，`picore/tests/test_schema.py` 只守 Python 侧。
4. **CI 跑了但不拦人**：`.github/workflows/quality.yml` 有 arch/semgrep/picore/swift/web 五个 job，在 GitHub 上会跑，但没有分支保护与必需检查，直推 main 拦不住；本地仍靠 pre-commit + 手动 `check-all.sh`。
5. **`check-dup` 未阻断**：窗口 12 行在三端混合扫描下还没调阈值，先观察。
