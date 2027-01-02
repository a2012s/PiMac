#!/usr/bin/env bash
# 周度巡检（纯确定性脚本，不调用任何模型 / Agent）。
# 输出 Markdown 报告；有检查失败时退出码 1，全通过退出码 0。
# 依赖版本、近期 CI 失败信号与 real-pi 结果由 .github/workflows/patrol.yml 追加到同一份报告。
set -uo pipefail
cd "$(dirname "$0")/.."

OUT=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)
      [ "$#" -ge 2 ] || { echo "--out 需要一个路径" >&2; exit 2; }
      OUT="$2"
      shift 2
      ;;
    -h|--help)
      cat <<'USAGE'
用法：bash scripts/weekly-patrol.sh [--out 报告.md]
只跑确定性脚本并输出 Markdown 报告；不调用模型、不修改仓库文件、不自动修复。
退出码：0 全部通过；1 有检查失败；2 参数错误。
USAGE
      exit 0
      ;;
    *)
      echo "未知参数：$1" >&2
      exit 2
      ;;
  esac
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pimac-patrol.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
REPORT="$TMP_DIR/report.md"
DETAILS="$TMP_DIR/details.md"
: > "$DETAILS"
OVERALL=0
ROWS=""
STEP_INDEX=0

run_step() {
  local name="$1"
  shift
  STEP_INDEX=$((STEP_INDEX + 1))
  local log="$TMP_DIR/step-${STEP_INDEX}.log"
  local status="PASS"
  if ! "$@" > "$log" 2>&1; then
    status="FAIL"
    OVERALL=1
  fi
  ROWS="${ROWS}| ${name} | ${status} |"$'\n'
  {
    echo "### ${name}（${status}）"
    echo
    echo '```text'
    tail -n 30 "$log"
    echo '```'
    echo
  } >> "$DETAILS"
}

run_step "版本号一致性" node scripts/check-version.mjs
run_step "架构约束（strict）" node scripts/check-arch.mjs --strict
run_step "协议样例与 schema 同步" node scripts/gen-protocol-fixtures.mjs --check
run_step "协议事件名 ↔ 三端实现" bash -c 'node scripts/check-event-coverage.mjs --self-test >/dev/null && node scripts/check-event-coverage.mjs'
run_step "文档引用（符号名 + 规则自检）" bash -c 'node scripts/check-doc-refs.mjs --self-test >/dev/null && node scripts/check-doc-refs.mjs'
run_step "独立复核路径规则（自检）" node scripts/check-review-needed.mjs --self-test
run_step "架构基线只许减少" node scripts/check-baseline-growth.mjs
run_step "测试缺口（仅报告）" node scripts/check-test-gap.mjs
run_step "重复代码（仅报告）" node scripts/check-dup.mjs --report-only

if command -v semgrep >/dev/null 2>&1; then
  run_step "安全规则（只拦 ERROR）" semgrep --config semgrep/pi-guard.yml --severity ERROR --error --quiet
else
  ROWS="${ROWS}| 安全规则（只拦 ERROR） | SKIP |"$'\n'
  {
    echo "### 安全规则（只拦 ERROR）（SKIP）"
    echo
    echo '未安装 semgrep（`brew install semgrep`）；这一层没有跑，不等于通过。'
    echo
  } >> "$DETAILS"
fi

{
  echo "# PiMac 周度巡检报告"
  echo
  echo "- 生成时间：\`$(date -u +%Y-%m-%dT%H:%M:%SZ)\`"
  echo "- 提交：\`$(git rev-parse --short HEAD 2>/dev/null || echo unknown)\`"
  echo "- 模式：只跑确定性脚本，不调用模型 / Agent，不自动修复"
  echo "- 结论：$([ "$OVERALL" -eq 0 ] && echo "全部通过" || echo "有检查失败")"
  echo
  echo "| 检查 | 结果 |"
  echo "|---|---|"
  echo "$ROWS"
  echo
  echo "## 检查输出（最近 30 行）"
  echo
  cat "$DETAILS"
} > "$REPORT"

if [ -n "$OUT" ]; then
  mkdir -p "$(dirname "$OUT")"
  cp "$REPORT" "$OUT"
  echo "巡检报告已写入：$OUT"
else
  cat "$REPORT"
fi
exit "$OVERALL"
