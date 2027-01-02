#!/usr/bin/env bash
# Agent 验证技能的统一入口：把「跑哪条命令、看什么、怎么清理」收敛成一个脚本。
# 用法与每个模式对应的证据格式见 docs/VERIFICATION.md。
set -uo pipefail
cd "$(dirname "$0")/.."

usage() {
  cat <<'USAGE'
用法：bash scripts/verify.sh <模式> [透传参数]

模式：
  gate           三端全量门禁（scripts/check-all.sh），不调用模型
  probe          量化验收探针（acceptance-probe.py --md），不调用模型
  real-pi        真实 pi 契约层（不调用模型；需要 PIMAC_REAL_PI_BIN 或 PATH 里的 pi）
  real-pi-full   真实 pi 全量用例（可能调用模型，消耗 provider 配额/token）
  web-e2e        Web PWA 无头端到端冒烟（需 Chrome，会 build web/dist；可用 --work/--out/--only）

示例：
  bash scripts/verify.sh gate
  bash scripts/verify.sh probe
  PIMAC_REAL_PI_BIN=/opt/homebrew/bin/pi bash scripts/verify.sh real-pi
  bash scripts/verify.sh web-e2e --work /tmp/pimac-web-e2e --out /tmp/pimac-web-e2e/artifacts
USAGE
}

mode="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi

case "$mode" in
  gate)
    exec bash scripts/check-all.sh "$@"
    ;;
  probe)
    exec picore/.venv/bin/python scripts/acceptance-probe.py --md "$@"
    ;;
  real-pi|real-pi-full)
    pi_bin="${PIMAC_REAL_PI_BIN:-$(command -v pi 2>/dev/null || true)}"
    if [ -z "$pi_bin" ] || [ ! -x "$pi_bin" ]; then
      echo "SKIP：找不到可执行的真实 pi（请设置 PIMAC_REAL_PI_BIN 或安装 pi）——这一层没有跑，不等于通过。" >&2
      exit 2
    fi
    if [ "$mode" = "real-pi-full" ]; then
      echo "注意：real-pi-full 会跑模型轮次并使用 provider 配额/token。" >&2
      cd picore
      exec env PIMAC_REAL_PI_BIN="$pi_bin" .venv/bin/python -m pytest -o addopts="" -q tests/test_real_pi.py "$@"
    fi
    cd picore
    exec env PIMAC_REAL_PI_BIN="$pi_bin" .venv/bin/python -m pytest -o addopts="" -q tests/test_real_pi.py \
      -k "reaches_ready or get_messages or control_plane or picore_session or session_ops" "$@"
    ;;
  web-e2e)
    exec node web/scripts/e2e-smoke.mjs "$@"
    ;;
  -h|--help|help|"")
    usage
    [ -z "$mode" ] && exit 2
    exit 0
    ;;
  *)
    echo "未知模式：$mode" >&2
    usage >&2
    exit 2
    ;;
esac
