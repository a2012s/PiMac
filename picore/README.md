# PiCore

PiMac 的本地桥接守护进程：把 `pi --mode rpc` 包装成一个**带 Token 认证**的本地
HTTP + WebSocket 服务。Mac App、手机 PWA / 原生 App 都只跟 PiCore 说话，**视图层
永远不持有 pi 进程或管道**（`docs/IMPLEMENTATION_PLAN.md` 第 2 节铁律）。

- Python 3.11 + FastAPI + uvicorn
- 单实例（flock 锁文件），默认只监听 `127.0.0.1:8787`
- 协议定义见 `../protocol/bridge.schema.json`，说明见 `../docs/PROTOCOL.md`
- pi 侧能力核对表见 `../docs/PI_RPC.md`（哪些命令/事件已验证、哪些未验证）

## 安装与测试

```bash
cd picore
python3 -m venv .venv
source .venv/bin/activate
pip install -e ".[dev]"
pytest
```

## 启动

```bash
# 默认 127.0.0.1:8787，数据目录 ~/Library/Application Support/PiMac
python -m picore

# 指定 pi 路径（本机 pi 不在 PATH 时用，缺省会返回 PI_NOT_FOUND 引导）
PI_BIN=/opt/homebrew/bin/pi python -m picore

# 只读模式（等价 PI_WEB_TOKEN=off）：服务端拒绝 prompt/shell/打开项目
python -m picore --readonly

# 前台确认 token（默认日志里只打印前 6 位）
python -m picore --print-token
```

首次启动会在 `~/Library/Application Support/PiMac/token` 生成 32 字节随机 token
（文件权限 `0600`），**不写入 `state.json`、不进日志**（评审修正 B8）。

## 环境变量

| 变量 | 说明 |
| --- | --- |
| `PIMAC_BASE_DIR` | 数据目录，默认 `~/Library/Application Support/PiMac` |
| `PIMAC_HOST` / `PIMAC_PORT` | 监听地址与端口；非本机地址需要 `PIMAC_ALLOW_REMOTE_BIND=1` 才生效 |
| `PIMAC_TOKEN` | 直接指定 token（覆盖 token 文件） |
| `PI_WEB_TOKEN=off` | 降级为**只读模式**（服务端拒绝执行类请求） |
| `PI_BIN` | pi 可执行文件路径；`.py` 结尾时用当前解释器执行（开发用 `fake_pi`） |
| `PIMAC_SESSIONS_ROOT` | 会话 `.jsonl` 目录，默认 `~/.pi/agent/sessions` |
| `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` | 唯一允许透传给 pi 子进程的密钥变量（来源为 Keychain 注入） |

## curl 冒烟

```bash
# 1) 健康检查（无需 token）
curl -s http://127.0.0.1:8787/api/health | python3 -m json.tool

# 2) 带 token 的接口
TOKEN=$(cat ~/Library/Application\ Support/PiMac/token)
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8787/api/status | python3 -m json.tool

# 3) 登记项目（执行类，只读模式下会被拒）
curl -s -X POST http://127.0.0.1:8787/api/projects \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"path":"/Users/me/code/demo"}'

# 4) 命令翻译（FR-403 查表）
curl -s -X POST http://127.0.0.1:8787/api/translate \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"command":"rm -rf build"}'

# 5) 配对（B1 三段式，前两步必须来自本机直连）
curl -s -X POST http://127.0.0.1:8787/api/pair/new \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{}'
```

## 已知限制（v0.1）

- **数学公式**：客户端降级为等宽纯文本，`$...$` 原样显示；在接入 Swift 渲染器前
  不承诺 KaTeX（评审修正 B6）。
- **后台任务**：仅在探测到相应 pi 扩展时启用，事件契约未定型前不置 P0（B5）。
- **公网暴露（形态 C）**：代码中不提供配置入口，只支持本机或 Tailscale 内网（第 5 节）。
- pi 的命令/事件若与 `docs/PI_RPC.md` 中"未验证"项不符，运行期探测并降级，**不硬依赖**（B4）。
