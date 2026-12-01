#!/usr/bin/env bash
# PiMac .app 打包脚本（评审 B7：把 macOS 产物打成可双击运行的应用包）
# =====================================================================
#
# 做的事（只有这一件事）：
#   1. 用 `swift build -c release --product PiMacApp` 产出可执行文件
#   2. 组装 bundle：
#        PiMac.app/Contents/MacOS/PiMac        可执行文件
#        PiMac.app/Contents/Resources/         资源目录（AppIcon.icns + 说明文本）
#        PiMac.app/Contents/Info.plist         CFBundleIdentifier=com.pimac.app 等
#   3. 用 `codesign --force --deep -s -` 做 ad-hoc 签名
#   4. 打印 .app 的绝对路径
#
# 为什么只能 ad-hoc 签名：
#   本机 `security find-identity -v -p codesigning` 为 0 个有效身份，没有 Developer ID，
#   因此既不能做正式签名，也不能 notarytool 公证、不能装订票据。ad-hoc 签名足够让
#   本机 `open PiMac.app` 正常启动、并在「系统设置 > 通用 > 登录项」里注册 SMAppService，
#   但产物**不可分发给其他机器**（macOS 会拦 Gatekeeper）。正式分发流程见 deploy/build.sh 末尾清单。
#
# 用法：
#   bash deploy/make_app_bundle.sh                  # 构建 + 打包；patch 自动 +0.0.1 并写回 __init__.py
#   bash deploy/make_app_bundle.sh --skip-build     # 复用已有 release 产物，只重新组装（版本仍自动 +1）
#   bash deploy/make_app_bundle.sh --output DIR     # 指定输出目录（默认 macos/.build/app）
#   bash deploy/make_app_bundle.sh --version 0.3.2  # 手动覆盖版本（不自动 +1，也不写回源文件）
#   bash deploy/make_app_bundle.sh --help           # 显示本帮助
#
# 幂等性与失败语义：
#   - 每次都在同级临时目录 `.PiMac.app.stage.$$` 里组装，校验（plutil + codesign）通过后
#     才替换旧 bundle；中途失败时旧 bundle 原样保留，不做半成品替换，退出码非零。
#   - 版本号默认取自 picore/picore/__init__.py 的 __version__：每次打包 patch +1 并写回，
#     因此连续打包得到 0.3.2 → 0.3.3 → …；显式 --version 时按给定值打包且不改源文件。
#
# 安全边界：
#   - 只写 `--output` 指定目录（默认在仓库内的 macos/.build 下），不写 ~/Library/LaunchAgents，
#     不改任何系统设置、不注册登录项（登录项由应用内 SMAppService 负责，见 SettingsView）。
#   - 只在输出目录内做替换操作，不触碰其他路径。

set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
REPO_ROOT="$(cd "$(dirname "${SCRIPT_PATH}")/.." && pwd)"
MACOS_DIR="${REPO_ROOT}/macos"
PICORE_INIT="${REPO_ROOT}/picore/picore/__init__.py"

# 与本机 node/swift 工具链的既有约定一致：Homebrew 装的工具优先
export PATH="/opt/homebrew/bin:${PATH}"

SKIP_BUILD=0
OUTPUT_DIR="${MACOS_DIR}/.build/app"
BUNDLE_VERSION=""

usage() {
    sed -n '2,/^set -euo pipefail$/p' "${SCRIPT_PATH}" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        --output)
            [ "$#" -ge 2 ] || { echo "错误：--output 需要一个目录参数" >&2; exit 2; }
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --version)
            [ "$#" -ge 2 ] || { echo "错误：--version 需要一个版本号参数" >&2; exit 2; }
            BUNDLE_VERSION="$2"
            shift 2
            ;;
        *)
            echo "未知参数：$1（用 --help 查看用法）" >&2
            exit 2
            ;;
    esac
done

step() {
    printf '\n=== %s ===\n' "$1"
}

fail() {
    echo "失败：$1" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# 版本号：读取 / 自增 / 写回（唯一真源 picore/picore/__init__.py 的 __version__）
# ---------------------------------------------------------------------------
read_version() {
    sed -n 's/^__version__ = "\([^"]*\)"$/\1/p' "${PICORE_INIT}" | head -1
}

bump_patch() {
    local version="$1"
    if [[ ! "${version}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        fail "无法自动递增版本号：__version__=\"${version}\" 不是 X.Y.Z 形式，请用 --version 指定"
    fi
    printf '%s.%s.%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$((BASH_REMATCH[3] + 1))"
}

write_version() {
    local version="$1" tmp
    tmp="$(mktemp "${PICORE_INIT}.XXXXXX")"
    sed "s/^__version__ = \"[^\"]*\"$/__version__ = \"${version}\"/" "${PICORE_INIT}" > "${tmp}"
    chmod 0644 "${tmp}"
    mv "${tmp}" "${PICORE_INIT}"
}

# ---------------------------------------------------------------------------
# 0. 前置检查：工具链与目录
# ---------------------------------------------------------------------------
step "0/5 前置检查"
command -v swift >/dev/null 2>&1 || fail "未找到 swift（需要 Xcode 或 CommandLineTools）"
command -v codesign >/dev/null 2>&1 || fail "未找到 codesign"
command -v plutil >/dev/null 2>&1 || fail "未找到 plutil"
[ -d "${MACOS_DIR}" ] || fail "找不到 macOS 源码目录：${MACOS_DIR}"

if [ -n "${BUNDLE_VERSION}" ]; then
    echo "版本号：${BUNDLE_VERSION}（--version 手动覆盖，不自动递增、不写回）"
elif [ -f "${PICORE_INIT}" ]; then
    CURRENT_VERSION="$(read_version || true)"
    [ -n "${CURRENT_VERSION}" ] || CURRENT_VERSION="0.1.0"
    BUNDLE_VERSION="$(bump_patch "${CURRENT_VERSION}")"
    write_version "${BUNDLE_VERSION}"
    echo "版本号：${CURRENT_VERSION} → ${BUNDLE_VERSION}（patch 自动 +1，已写回 ${PICORE_INIT}）"
else
    BUNDLE_VERSION="0.1.1"
    echo "版本号：${BUNDLE_VERSION}（未找到 ${PICORE_INIT}，仅用于本次打包）"
fi

echo "仓库根目录：${REPO_ROOT}"
echo "输出目录：${OUTPUT_DIR}"

# ---------------------------------------------------------------------------
# 1. 构建（release 产物）
# ---------------------------------------------------------------------------
if [ "${SKIP_BUILD}" -eq 0 ]; then
    step "1/5 swift build -c release"
    cd "${MACOS_DIR}"
    swift build -c release --product PiMacApp
else
    step "1/5 跳过构建（--skip-build），复用已有 release 产物"
    cd "${MACOS_DIR}"
fi

BIN_DIR="$(swift build -c release --show-bin-path)"
EXECUTABLE="${BIN_DIR}/PiMacApp"
# 应用图标源文件（design/logo/AppIcon.iconset --iconutil--> AppIcon.icns）
ICON_SRC="${REPO_ROOT}/design/logo/AppIcon.icns"
[ -f "${EXECUTABLE}" ] || fail "release 产物不存在：${EXECUTABLE}（去掉 --skip-build 重新构建）"
echo "可执行文件：${EXECUTABLE}"

# ---------------------------------------------------------------------------
# 2. 在临时目录组装 bundle（保证失败不留半成品）
# ---------------------------------------------------------------------------
step "2/5 组装 PiMac.app"
mkdir -p "${OUTPUT_DIR}"
APP="${OUTPUT_DIR}/PiMac.app"
STAGE="${OUTPUT_DIR}/.PiMac.app.stage.$$"

cleanup_stage() {
    if [ -d "${STAGE}" ]; then
        rm -rf "${STAGE}"
    fi
}
trap cleanup_stage EXIT

# 上一轮异常退出可能留下旧 stage 目录，仅清理本脚本自己的命名空间
for stale in "${OUTPUT_DIR}"/.PiMac.app.stage.*; do
    [ -d "${stale}" ] || continue
    [ "${stale}" = "${STAGE}" ] && continue
    rm -rf "${stale}"
done

rm -rf "${STAGE}"
mkdir -p "${STAGE}/Contents/MacOS" "${STAGE}/Contents/Resources"

install -m 0755 "${EXECUTABLE}" "${STAGE}/Contents/MacOS/PiMac"

# 应用图标：design/logo/AppIcon.icns 入库，装进 Resources 并让 Info.plist 指向它。
# 缺图标时硬失败——Dock / 访达里顶着默认空白图标，比报错更难发现。
if [ ! -f "${ICON_SRC}" ]; then
    fail "缺少应用图标 ${ICON_SRC}（由 design/logo/AppIcon.iconset 用 iconutil 生成）"
fi
install -m 0644 "${ICON_SRC}" "${STAGE}/Contents/Resources/AppIcon.icns"

# 占位资源：让 Contents/Resources 真实存在（后续图标 / web dist 可放这里）
cat > "${STAGE}/Contents/Resources/PiMacBundleInfo.txt" <<RESOURCE
PiMac.app bundle 由 deploy/make_app_bundle.sh 生成。
可执行文件：Contents/MacOS/PiMac（来自 swift build -c release --product PiMacApp）
签名方式：ad-hoc（codesign --force --deep -s -），本机无 Developer ID 身份，不可分发。
RESOURCE

cat > "${STAGE}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.pimac.app</string>
    <key>CFBundleExecutable</key>
    <string>PiMac</string>
    <key>CFBundleName</key>
    <string>PiMac</string>
    <key>CFBundleDisplayName</key>
    <string>PiMac</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleShortVersionString</key>
    <string>${BUNDLE_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUNDLE_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>NSHumanReadableCopyright</key>
    <string>PiMac local bridge client</string>
</dict>
</plist>
PLIST

echo "bundle 结构："
find "${STAGE}" -mindepth 1 -maxdepth 3 | sed "s#^${STAGE}#  PiMac.app#" | sort

# ---------------------------------------------------------------------------
# 3. 校验 Info.plist（不合法直接非零退出，不替换旧 bundle）
# ---------------------------------------------------------------------------
step "3/5 校验 Info.plist"
plutil -lint "${STAGE}/Contents/Info.plist"

bundle_value() {
    /usr/libexec/PlistBuddy -c "Print :$1" "${STAGE}/Contents/Info.plist" 2>/dev/null || true
}

[ "$(bundle_value CFBundleIdentifier)" = "com.pimac.app" ] || fail "Info.plist 的 CFBundleIdentifier 不是 com.pimac.app"
[ "$(bundle_value CFBundleExecutable)" = "PiMac" ] || fail "Info.plist 的 CFBundleExecutable 不是 PiMac"
[ -n "$(bundle_value LSMinimumSystemVersion)" ] || fail "Info.plist 缺少 LSMinimumSystemVersion"
[ "$(bundle_value NSHighResolutionCapable)" = "true" ] || fail "Info.plist 的 NSHighResolutionCapable 不是 true"
[ -n "$(bundle_value LSApplicationCategoryType)" ] || fail "Info.plist 缺少 LSApplicationCategoryType"
[ -x "${STAGE}/Contents/MacOS/PiMac" ] || fail "Contents/MacOS/PiMac 不存在或不可执行"
[ "$(bundle_value CFBundleIconFile)" = "AppIcon" ] || fail "Info.plist 的 CFBundleIconFile 不是 AppIcon"
[ -f "${STAGE}/Contents/Resources/AppIcon.icns" ] || fail "Contents/Resources/AppIcon.icns 缺失"
echo "Info.plist 关键字段校验通过"

# ---------------------------------------------------------------------------
# 4. ad-hoc 签名并校验（失败即非零退出）
# ---------------------------------------------------------------------------
step "4/5 ad-hoc 签名"
codesign --force --deep --sign - "${STAGE}" || fail "codesign 失败（ad-hoc 签名）"
codesign --verify --verbose=2 "${STAGE}" || fail "codesign --verify 校验失败"
codesign -dv "${STAGE}" 2>&1 | sed 's/^/  /'

# ---------------------------------------------------------------------------
# 5. 替换旧 bundle（幂等）并打印绝对路径
# ---------------------------------------------------------------------------
step "5/5 安装到输出目录"
if [ -e "${APP}" ]; then
    rm -rf "${APP}"
    echo "已移除旧 bundle：${APP}"
fi
mv "${STAGE}" "${APP}"
# trap 里再判断一次，避免误删刚装好的 bundle
trap - EXIT

plutil -lint "${APP}/Contents/Info.plist" >/dev/null || fail "安装后的 Info.plist 校验失败"
codesign --verify --verbose=1 "${APP}" || fail "安装后的签名校验失败"

APP_ABS="$(cd "$(dirname "${APP}")" && pwd)/$(basename "${APP}")"
echo
echo "打包完成：${APP_ABS}"
echo "启动方式：open \"${APP_ABS}\""
echo "登录项（B7）：打开应用 → 菜单「设置…」→「开机自动启动」，优先走 SMAppService；"
echo "              失败或需审批时界面会提示，并按 deploy/dev.pimac.core.plist 说明 launchd 兜底。"
