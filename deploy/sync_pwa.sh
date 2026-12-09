#!/usr/bin/env bash
# 把 web/ 的构建产物同步到 picore/picore/static/，让 PiCore 直接托管手机端 PWA
# =====================================================================
#
# 做的事：
#   1. （可选）跑 `npm run build` 产出 web/dist
#   2. 清空并重填 picore/picore/static/，只拷构建产物，跳过 .svg
#      （服务端 PRD FR-504 明确不渲染 svg，拷进去也只会 404）
#   3. 打印同步结果与手机访问入口
#
# 用法：
#   bash deploy/sync_pwa.sh                # 构建 + 同步
#   bash deploy/sync_pwa.sh --skip-build   # 复用已有 web/dist，只同步
#   bash deploy/sync_pwa.sh --clean        # 只删除 picore/picore/static/，回到内置自检页
#
# 安全边界：
#   - 只写 picore/picore/static/ 与 web/dist/ 两个目录，不触碰其他路径
#   - 不启动、不重启任何服务；生效需要重启 `python -m picore`

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WEB_DIR="$REPO_ROOT/web"
DIST_DIR="$WEB_DIR/dist"
STATIC_DIR="$REPO_ROOT/picore/picore/static"

SKIP_BUILD=0
CLEAN_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --skip-build) SKIP_BUILD=1 ;;
    --clean) CLEAN_ONLY=1 ;;
    --help|-h)
      sed -n '2,20p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "未知参数：$arg（试 --help）" >&2
      exit 2
      ;;
  esac
done

if [ "$CLEAN_ONLY" -eq 1 ]; then
  if [ -d "$STATIC_DIR" ]; then
    rm -rf "$STATIC_DIR"
    echo "已移除静态产物目录：$STATIC_DIR"
  else
    echo "静态产物目录本就不存在：$STATIC_DIR"
  fi
  echo "重启 picore 后 / 会回落到内置自检页。"
  exit 0
fi

if [ "$SKIP_BUILD" -eq 0 ]; then
  echo "=== 1/3 构建 Web PWA ==="
  cd "$WEB_DIR"
  if [ ! -d node_modules ]; then
    echo "node_modules 不存在，先 npm install"
    npm install
  fi
  npm run build
fi

if [ ! -f "$DIST_DIR/index.html" ]; then
  echo "构建产物缺失：$DIST_DIR/index.html" >&2
  echo "去掉 --skip-build 重跑，或先 cd web && npm run build" >&2
  exit 1
fi

echo "=== 2/3 同步到 picore/picore/static ==="
rm -rf "$STATIC_DIR"
mkdir -p "$STATIC_DIR"
# 排除 .map 与 .svg：前者是调试用大文件，后者服务端不渲染
rsync -a --exclude '*.map' --exclude '*.svg' "$DIST_DIR"/ "$STATIC_DIR"/

echo "=== 3/3 结果 ==="
COPIED=$(find "$STATIC_DIR" -type f | wc -l | tr -d ' ')
SIZE=$(du -sh "$STATIC_DIR" | cut -f1)
echo "文件数：${COPIED}，占用：${SIZE}"
echo "入口：/"
echo "静态：/static/*、/assets/*、/icons/*"
echo
echo "重启 picore 后生效（当前进程不会热加载）："
echo "  cd picore && .venv/bin/python -m picore --host 0.0.0.0 --port 8787 --pi-bin \$(which pi)"
echo "手机与 Mac 同 Wi-Fi 时，用 http://<Mac局域网IP>:8787/ 打开即可「添加到主屏幕」。"
