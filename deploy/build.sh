#!/usr/bin/env bash
# PiMac 构建脚本
# ==============
# 目标：用一条命令串起三端的构建，产物可复现；签名 / 公证 / DMG 明确标为待完成。
#
# 用法：
#   bash deploy/build.sh              # 只构建三端（默认）
#   bash deploy/build.sh --skip-web   # 跳过 web
#   bash deploy/build.sh --skip-macos # 跳过 macOS
#
# 本脚本只做构建，不做安装、不改系统设置、不写 ~/Library/LaunchAgents。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PICORE_DIR="${REPO_ROOT}/picore"
MACOS_DIR="${REPO_ROOT}/macos"
WEB_DIR="${REPO_ROOT}/web"
PYTHON_BIN="${PYTHON_BIN:-python3}"

SKIP_WEB=0
SKIP_MACOS=0
for arg in "$@"; do
    case "${arg}" in
        --skip-web) SKIP_WEB=1 ;;
        --skip-macos) SKIP_MACOS=1 ;;
        -h|--help)
            sed -n '2,14p' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        *)
            echo "未知参数：${arg}" >&2
            exit 2
            ;;
    esac
done

step() {
    printf '\n=== %s ===\n' "$1"
}

echo "仓库根目录：${REPO_ROOT}"

# ---------------------------------------------------------------------------
# 1. picore：Python 虚拟环境 + 依赖
# ---------------------------------------------------------------------------
step "1/3 picore 虚拟环境与依赖"
cd "${PICORE_DIR}"

if [ ! -x "${PICORE_DIR}/.venv/bin/python" ]; then
    echo "创建虚拟环境：${PICORE_DIR}/.venv"
    "${PYTHON_BIN}" -m venv .venv
else
    echo "复用已有虚拟环境：${PICORE_DIR}/.venv"
fi

.venv/bin/python -m pip install --upgrade pip >/dev/null
# 可编辑安装 + dev 附加依赖（pytest / httpx / jsonschema，见 pyproject.toml）
.venv/bin/python -m pip install -e ".[dev]" >/dev/null

echo -n "python 版本："
.venv/bin/python -V
echo -n "picore 版本："
.venv/bin/python -c "import picore; print(getattr(picore, '__version__', 'n/a'))" 2>/dev/null || echo "n/a"

# ---------------------------------------------------------------------------
# 2. macOS：swift build
# ---------------------------------------------------------------------------
if [ "${SKIP_MACOS}" -eq 0 ]; then
    step "2/3 macOS swift build"
    cd "${MACOS_DIR}"
    swift build -c release
    echo "产物：$(swift build -c release --show-bin-path)"
else
    step "2/3 macOS 已跳过（--skip-macos）"
fi

# ---------------------------------------------------------------------------
# 3. web：依赖 + 类型检查 + 打包
# ---------------------------------------------------------------------------
if [ "${SKIP_WEB}" -eq 0 ]; then
    step "3/3 web 依赖与打包"
    cd "${WEB_DIR}"
    if [ ! -d node_modules ]; then
        echo "安装前端依赖（package-lock.json 存在，用 npm ci）"
        npm ci --no-audit --no-fund
    else
        echo "复用已有 node_modules"
    fi
    # package.json 的 build 脚本 = tsc --noEmit && vite build
    npm run build
    echo "产物：${WEB_DIR}/dist"
else
    step "3/3 web 已跳过（--skip-web）"
fi

# ---------------------------------------------------------------------------
# 待完成：签名 / 公证 / DMG
# ---------------------------------------------------------------------------
step "待完成步骤（本脚本不执行）"
cat <<'TODO'
以下步骤尚未实现，需要在具备 Apple 开发者凭据的机器上补齐：

  [ ] 1. 代码签名    codesign --force --deep --options runtime \
                       --sign "Developer ID Application: <TEAM>" \
                       <PiMac.app>/Contents/MacOS/PiMac
  [ ] 2. 公证        xcrun notarytool submit <PiMac.dmg> --keychain-profile <PROFILE> --wait
  [ ] 3. 装订        xcrun stapler staple <PiMac.dmg>
  [ ] 4. DMG 打包    hdiutil create -volname PiMac -srcfolder <PiMac.app> -ov -format UDZO <PiMac.dmg>
  [ ] 5. 登录项注册  SMAppService（优先）/ deploy/dev.pimac.core.plist（兜底），见 docs/REVIEW_FIXES.md B7
  [ ] 6. 公证凭据    notarytool 的 keychain profile 由构建机预先配置，禁止写入仓库

原因：本仓库当前没有签名身份、没有 notarytool 凭据，也没有 .app bundle 打包步骤；
上述命令一旦硬编码进脚本会产出「看似可分发、实际未签名」的包，因此只留清单。
TODO

step "构建完成"
echo "三端产物：${PICORE_DIR}/.venv、${MACOS_DIR}/.build/release、${WEB_DIR}/dist"
echo "验收见 README.md「验收命令」章节。"
