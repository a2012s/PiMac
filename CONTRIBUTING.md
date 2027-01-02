# 参与贡献

感谢你有兴趣改进 PiMac。本文件说明怎么把改动跑起来、跑绿、交上来。

## 1. 先理解项目形状

PiMac 是三端一体的本地 Agent 桥：

| 端 | 目录 | 语言 / 栈 | 职责 |
| --- | --- | --- | --- |
| 核心桥接 | `picore/` | Python 3.11+ / FastAPI + uvicorn | 把 `pi --mode rpc` 包成带认证的本地 HTTP/WebSocket 服务，管进程、会话、路径校验、权限审批 |
| macOS 客户端 | `macos/` | Swift / SwiftUI（SwiftPM） | 原生窗口、会话列表、流式对话、权限卡片、Diff 查看 |
| 手机端 PWA | `web/` | TypeScript / React + Vite | 连接 PiCore、会话切换、流式渲染、审批与文件只读浏览 |

三端只通过 `protocol/bridge.schema.json` 通信。**新增消息或字段先改 schema，再改三端**，不要在 Swift / TS / Python 里各写一份字段名。

架构约束（视图层不碰进程、Kit 不碰 UI、核心不碰 HTTP 框架、`lib` 是叶子等）以 [`AGENTS.md`](./AGENTS.md) 为唯一真源，每一条都对应一条会失败的机器检查。

## 2. 环境准备

```bash
# Python 核心：venv 必须用系统解释器建，不要复用任何工具链内置的 python
cd picore
/opt/homebrew/bin/python3.11 -m venv .venv
./.venv/bin/python -m pip install -e '.[dev]'

# macOS 客户端：Xcode command line tools 即可
cd ../macos && swift build

# Web：必须是真实 node（Homebrew 版本），不要用 IDE / 宿主内嵌的 node 运行时
cd ../web && npm install
```

`web/` 的测试会加载 rollup 原生二进制，内嵌 node 运行时会 `ERR_DLOPEN_FAILED`，因此门禁脚本会主动把 `/opt/homebrew/bin` 前置到 `PATH`。

## 3. 提交前必跑

全量门禁（三端 + 架构 + 协议 + 重复代码 + 安全规则）：

```bash
bash scripts/check-all.sh
```

只改了一端时，可以只跑对应检查，但仍建议至少跑一次全量：

```bash
node scripts/check-arch.mjs --diff         # 架构规则，只查本次改动与未跟踪文件
node scripts/check-baseline-growth.mjs     # 基线只许减少，不许新增
node scripts/check-dup.mjs --report-only   # 重复代码，只报告不拦人
semgrep --config semgrep/pi-guard.yml --severity ERROR --error --quiet

cd picore && .venv/bin/python -m pytest -q
cd macos && swift build && swift test
cd web && npx tsc --noEmit && npx vitest run
```

纪律：

- **不要为了变绿而放宽判据**。把规则降级成 WARNING、往 `scripts/arch-baseline.json` 里加条目、用 `--no-verify` 跳过钩子，都视为无效改动。
- 文档里的代码位置引用请用**符号名**而不是行号，行号会随代码漂移。
- 协议样例必须与 `protocol/bridge.schema.json` 同步，否则三端会一起「绿着错」。

## 4. 提交前自答四问

PR 描述里请回答，不要只写「已测试没问题」：

1. **复用**：这段逻辑仓库里是否已有现成实现？复用了哪个（写出路径），为什么不复用一个新抽象。
2. **架构假设**：你假设了谁负责什么？上游行为变化时这条假设会不会静默失效。
3. **破坏性变更**：签名、返回语义、错误码有没有变，调用点是否都改了（给 `grep` 证据）。
4. **最可能失败路径**：哪一步最容易在真实环境不成立（缺 `pi` 二进制、端口占用、TCC 权限、代理/内网限制），失败时用户看到什么。

## 5. 提交与 PR

- 分支从 `main` 切出，一个 PR 只做一件事。
- 提交信息用 Conventional Commits 前缀：`feat:` / `fix:` / `docs:` / `test:` / `chore:` / `refactor:`，作用域可加括号，例如 `fix(picore): 子进程环境改白名单透传`。
- PR 请说明动机、改动范围、验证方式，并附上 `scripts/check-all.sh` 的结果。涉及 UI 的改动请附截图。
- 命中高风险路径（协议、会话切换、路径校验、权限/密钥、三端传输、门禁/规则/CI 自身，见 [docs/REVIEW_POLICY.md](./docs/REVIEW_POLICY.md)）时，先跑 `node scripts/check-review-needed.mjs --base origin/main`，合并前按该文档的输入包与预算由另一个新上下文 Agent 完成独立复核，并把结论填进 PR 模板；普通改动不触发。
- 提 issue 前先搜一下是否已有同类问题；安全相关问题不要开公开 issue，见 [SECURITY.md](./SECURITY.md)。

## 6. 已知缺口（不要假装有覆盖）

- `web/` 单测只覆盖 `lib/` 与 `state/` 的纯逻辑，React 组件覆盖有限，也没有覆盖率门槛。
- Swift 侧没有 semgrep 规则（semgrep 对 Swift 支持有限），只有 `swift test` 与架构检查。
- 协议一致性只有 Python 侧 `test_schema.py` 在守，三端交叉校验尚未自动化。
- CI 配置在 `.github/workflows/quality.yml`，但本地门禁仍是主要把关手段。

补上这些缺口本身就是很好的贡献。

## 7. 许可证

本项目以 [MIT](./LICENSE) 发布。提交贡献即表示你同意你的贡献同样以 MIT 许可分发。
