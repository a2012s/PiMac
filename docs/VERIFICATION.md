# 验证技能（Agent 可执行版）

这份文档把「界面和真实体验靠人工点」拆成 Agent 能直接执行的验证入口：先跑确定性脚本，
需要时再补截图 / 录屏；PR 里贴实跑证据，而不是只写“测试通过”。

- 需要人判断的清单仍是 [HUMAN-ACCEPTANCE.md](./HUMAN-ACCEPTANCE.md)（27 项动作组不因本文档自动签字）。
- 高风险改动的独立复核规则单独成文，见 [REVIEW_POLICY.md](./REVIEW_POLICY.md)。

## 1. 原则

1. **确定性优先**：HTTP/WS 状态码、文件落盘、日志关键字、退出码、脚本断言优先；截图/录屏是给人看的证据，不让 Agent 每步都靠视觉猜。
2. **证据可复现**：贴命令 + 关键输出 + 产物路径；失败给 FAIL 行或错误码，不要只贴“已通过”。
3. **不假装覆盖**：`fake_pi` 通过不等于真实 pi 通过；缺少真实 pi / Chrome / 真机时明确写 SKIP 与原因。
4. **跑完清理**：停止临时 `picore` / `vite preview`，确认端口已释放；临时目录用完删除，不把产物提交进仓库。
5. **省 token**：`gate` / `probe` / `real-pi` / `web-e2e` 都不调用模型；只有 `real-pi-full` 会消耗 provider 配额/token，仅在发版或明确需要时手动跑。

## 2. 统一入口

```bash
bash scripts/verify.sh --help
bash scripts/verify.sh gate        # 三端全量门禁，等价于 bash scripts/check-all.sh
bash scripts/verify.sh probe       # 量化验收探针（Markdown）
bash scripts/verify.sh real-pi     # 真实 pi 契约层（需 PIMAC_REAL_PI_BIN 或 PATH 里有 pi）
bash scripts/verify.sh real-pi-full # 真实 pi 全量（可能调用模型）
bash scripts/verify.sh web-e2e     # Web PWA 无头端到端冒烟（需 Chrome）
```

退出码约定：`0` 表示这一层通过；`1` 表示有检查失败；`2` 表示用法错误或缺少前置条件（明确 SKIP，不等于通过）。

## 3. 功能地图

| 功能面 | 启动 / 执行命令 | 操作步骤 | 观察点 | 失败关键字 | 清理 |
|---|---|---|---|---|---|
| 三端门禁 | `bash scripts/verify.sh gate` | 仓库根目录直接执行 | 末尾 `全部通过`；各步计数与基线比对 | `有步骤失败`、`✗`、`基线被放宽`、`FAILED` | 无临时进程；覆盖率日志在 `${TMPDIR:-/tmp}/pimac-vitest-coverage.log` |
| 量化验收探针 | `bash scripts/verify.sh probe` | 仓库根目录执行；可加 `--projects N` | Markdown 报告里的环境快照、冷启动中位数、并发 RSS、端口冲突报错质量 | `readable: 否`、`超时`、非 3 退出码、`启动中` 误报 | 探针自己删除临时目录；只做测量，不作判定 |
| 真实 pi 契约层 | `PIMAC_REAL_PI_BIN=$(command -v pi) bash scripts/verify.sh real-pi` | 需本机有 `pi`；用隔离 HOME 跑控制面与会话命令 | `passed` / `skipped` 汇总；失败时看 `_diag` 或断言消息 | `SKIP：找不到可执行的真实 pi`、`AssertionError`、`RPC_PARSE_ERROR` | 测试用 `tmp_path` 自动清理；不改本机 `~/.pi` 会话 |
| 真实 pi 全量 | `PIMAC_REAL_PI_BIN=$(command -v pi) bash scripts/verify.sh real-pi-full` | 仅发版前或明确需要时手动跑 | 握手、prompt 流式、权限往返等全量用例 | 同 `test_real_pi.py` 断言；缺模型凭据时用例 skip | 同上；注意会调用模型并产生配额消耗 |
| Web PWA 端到端 | `bash scripts/verify.sh web-e2e --work /tmp/pimac-web-e2e --out /tmp/pimac-web-e2e/artifacts` | 脚本自动 build `web/dist`、起 `picore` + fake_pi + `vite preview`，Chrome 375×812 无头跑场景 | `e2e-report.json` 里的 `assertions` 全为 `true`；检查 `scenarios` 与截图 | `等待 .* 就绪失败`、`端口 .* 已被占用`、任意 `assertions` 为 `false`、`Danger` | 脚本退出时 kill 子进程；确认端口释放后 `rm -rf /tmp/pimac-web-e2e` |
| PiCore HTTP / WS 手动探针 | `cd picore && PI_BIN="$(pwd)/fake_pi/fake_pi.py" .venv/bin/python -m picore --port 8787 --print-token` | 另开终端用 token 调 `/api/health`、`/api/status`、`POST /api/projects` 或连 `/api/ws` 发 `hello` | 健康检查 `status` / `serverVersion`；鉴权请求 200，未带 token 401 | `AUTH_BAD_TOKEN`、`PATH_ESCAPE`、`READ_ONLY_MODE`、端口占用英文 traceback | `Ctrl-C` 停服务；删除临时 `PIMAC_BASE_DIR` |
| macOS 客户端 | `cd macos && swift build && swift run PiMacApp`（或 `bash deploy/make_app_bundle.sh` 后 `open macos/.build/app/PiMac.app`） | 填入 base URL / token 连接本地 PiCore，按 HUMAN-ACCEPTANCE 对应项点验 | 状态栏连接态、会话列表、发送、权限卡、设置面板、变更页 | 连接失败、权限卡不出现、登录项提示异常、`swift test` 失败 | 退出 App；停掉本地 PiCore；不要提交 `macos/.build/` |
| 人工保留项 | 按 [HUMAN-ACCEPTANCE.md](./HUMAN-ACCEPTANCE.md) 勾选签字 | 仅人能判断的体验 / 真机 / 安全取舍 / 分发项 | 逐项勾选并补日期 | 未勾选却对外写“已验证” | 无 |

`scripts/acceptance-probe.py` 已覆盖 HUMAN-ACCEPTANCE 的 RC-01 / CT-04 / PF-01 与端口冲突报错质量；它用 `fake_pi` 起子进程，RSS 只代表 PiMac 包装层开销，不含模型推理。
`web/scripts/e2e-smoke.mjs` 覆盖 Web 的 token+prompt / pair / readonly / reconnect 四个场景，并写出 `e2e-report.json` 与截图；它需要本机 Chrome（可用 `PI_CHROME` 覆盖路径）。

## 4. 真实 pi 的边界

- `bash scripts/verify.sh real-pi` 跑免费契约层：握手、控制面同步命令、会话切换/分支、持久化会话上的会话操作；不调用模型。
- `bash scripts/verify.sh real-pi-full` 才会跑模型轮次（prompt 流式、权限往返等），可能产生费用；缺 `PI_PROVIDER_API_KEY` 时相关用例会 skip，不能把 skip 当成通过。
- 真实 pi 的字段/时序可能随版本漂移；失败时优先跑 `real-pi` 定位契约缺口，再决定是否改代码。
- GitHub Actions 的 `real-pi` 免费契约层入口见 `.github/workflows/real-pi.yml`（手动触发 `skip_model_turns=true`）。

## 5. PR 证据要求

每个 PR 的「验证证据」段落至少包含：

1. **红→绿**：新增/修改用例在实现改坏时的 FAIL 行（或说明为什么不适用，例如纯文档）。
2. **实跑命令与输出摘要**：例如 `bash scripts/verify.sh gate` 末尾、`real-pi` 的 `passed/skipped` 行、`web-e2e` 的 `assertions` 摘要。
3. **界面 / 真实环境证据**：截图或录屏文件路径、状态文件路径（如 `audit.log`、`e2e-report.json`）；没有写“不适用 + 原因”。
4. **清理确认**：临时进程/端口/临时目录已处理。

不要贴 token、API Key、本机用户名或绝对路径；截图与日志先脱敏。

## 6. 常见故障速查

- `SKIP：找不到可执行的真实 pi`：设置 `PIMAC_REAL_PI_BIN=/opt/homebrew/bin/pi` 或把 `pi` 放进 `PATH`。
- Web 冒烟报端口被占：先查 `lsof -ti :8787`、`:4173`–`:4176`，结束上次遗留进程再重跑。
- 真实 pi 用例 skip 过多：确认 `PIMAC_REAL_PI_BIN` 与测试隔离 HOME 所需的 `~/.pi/agent/models.json` 存在（契约层不要求模型 key，但隔离 HOME 会复制该配置）。
- 门禁失败被回滚：这是 L0 正常回路；照日志修好后重新提交，不要 `--no-verify` 或放宽基线。
