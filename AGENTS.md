# PiMac 工程约束

本文件是 agent 的入口规则，**不是文档**：里面每一条都对应一条会失败的检查。
违反约束时不要改规则、不要加豁免、不要 `--no-verify`，先看成败原因。

需求与目录意图的真源是 `docs/IMPLEMENTATION_PLAN.md`（尤其 §2「实现铁律」）。本文件只是把其中可机检的部分变成了脚本。

## 必须遵守

1. **视图层不碰进程**：`macos/Sources/PiMacApp/**` 不得出现 `Process(` / `Pipe(` / `killpg`。进程由 PiCore 侧管。
2. **PiMacKit 不碰 UI**：`macos/Sources/PiMacKit/**` 不得 `import SwiftUI` / `AppKit`。Kit 必须能靠 `swift test` 在无窗口环境下验证。
3. **核心逻辑不碰 HTTP 框架**：`picore/picore/**`（除 `api/`、`app.py`、`__main__.py`）不得 `import fastapi`，也不得反向 `from .api import ...`。依赖方向只能是 api → core。
4. **前端传输只在 state 层收口**：`web/src/components/**`、`web/src/hooks/**` 不得 import `bridge/*` 或 `lib/http`；网络错误归一化在 `state/model.ts` 之外不做。
5. **lib 是叶子**：`web/src/lib/**` 不得反向 import `state/` / `hooks/` / `components/`。
6. **协议字段只有一处定义**：`protocol/bridge.schema.json`。新增消息或字段先改 schema，再改三端；不得在 Swift/TS/Python 里各写一份字段名。
7. **路径校验在服务端**：前端只做辅助，`realpath` + 项目根前缀判定必须在 PiCore。
8. **配置写入走原子替换 + `.bak`**：直接覆盖 `state.json` 或 `~/.pi/agent/settings.json` 属于 bug。
9. **venv 只能用系统解释器建**：`picore/.venv` 曾软链到 agent 运行时的版本化目录（10508），运行时升级后整个目录消失，pytest 直接报 `No such file or directory`。重建用 `cd picore && /opt/homebrew/bin/python3.11 -m venv .venv && ./.venv/bin/python -m pip install -e '.[dev]'`。
10. **不得放宽基线**：`scripts/arch-baseline.json`（当前为空，全绿）只许减少。想加条目请先解释为什么不能改代码。

## 提交前必跑

```bash
node scripts/check-arch.mjs --diff        # 只查本次改动 + 未跟踪文件（秒级）
node scripts/check-baseline-growth.mjs    # 基线只许减少
node scripts/check-dup.mjs --report-only  # 重复代码（初期只报告）
semgrep --config semgrep/pi-guard.yml --severity ERROR --error --quiet   # 安全规则，只拦 ERROR
```

`--warning` 不是合法参数（exit 2），别用它来放宽。"只拦 ERROR" 只能是 `--severity ERROR --error`；想把规则调成 WARNING 来让门禁变绿，等于改判据，不允许。

按语言各跑一次，改哪端跑哪端（三端都动就都跑）：

```bash
cd picore && .venv/bin/python -m pytest -q          # 101 现有用例
cd macos && swift build && swift test               # 22 现有用例
cd web && npx tsc --noEmit && npx vitest run        # 31 个单测（lib/state 纯逻辑，组件无覆盖）
```

## 答四问

改完必须回答，不要写「已检查没问题」这种空话：

1. **复用**：这段逻辑仓库里有没有现成的？复用了哪个（写路径），没有为什么不复用一个新抽象。
2. **架构假设**：你假设了谁负责什么？如果上游行为变了，这条假设会不会静默失效。
3. **破坏性变更**：签名/返回语义/错误码有没有变，调用点都改了吗（`grep` 证据）。
4. **最可能失败路径**：哪一步最容易在真实环境不成立（缺 pi 二进制、tailscale、TCC、端口占用……），失败时用户看到什么。

## 已知缺口（不要假装有覆盖）

- `web/` 有 31 个单测，但只覆盖 `lib/` 与 `state/` 的纯逻辑；React 组件零覆盖，也没有覆盖率门槛。
- Swift 侧没有 semgrep 规则（semgrep 对 Swift 支持差），只有 `swift test`（38 用例）+ 架构检查。
- 协议一致性（`protocol/bridge.schema.json` ↔ 三端实现）**没有自动校验**，只有 Python 侧 `test_schema.py`。
- 没有 CI 远端（`.github/workflows/quality.yml` 已写好），实际靠 pre-commit + `bash scripts/check-all.sh`。
