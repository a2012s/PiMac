#!/usr/bin/env bash
# L0 自检闭环：每次 commit 之后自动跑全量门禁，没全绿就把这次提交软回滚。
#
# 为什么需要这一层：pre-commit 只做秒级检查（版本号一致性 + 架构 diff + 本次改到的
# web 单测），全量回归（pytest / swift test / tsc / vitest / semgrep / 协议 fixtures）
# 一直是"人记得就去跑一次"。而 agent 提交时最容易漏的恰恰就是这一步，漏了也没人拦，
# 直到 CI 或真机联调才炸。这里把"跑全量"从人的自觉变成一定会发生的动作。
#
# 失败为什么用软回滚（git reset --soft HEAD~1）：post-commit 阶段提交已经落地，
# 退出码拦不住它，不撤掉引用就没法"重试"。软回滚只撤提交引用，改动全部留在暂存区，
# 一行代码都不丢；修好重新 commit 会自动再跑一遍，这就是闭环。
#
# 跳过：PIMAC_SKIP_L0=1 git commit -m "..."（应急用，输出里会留痕，不是"通过"）
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"

# 门禁流程里若夹带提交动作，别让 hook 自己套自己
[ "${PIMAC_L0_RUNNING:-}" = "1" ] && exit 0

if [ "${PIMAC_SKIP_L0:-}" = "1" ]; then
  echo "⚠ PIMAC_SKIP_L0=1 —— 本次提交跳过 L0 全量门禁，等于「未验证」，不是「已验证」"
  exit 0
fi

head_sha=$(git rev-parse --short HEAD)
log="${TMPDIR:-/tmp}/pimac-l0-$(date +%Y%m%d-%H%M%S)-${head_sha}.log"

# 变量一律写 ${}：后面紧邻全角标点时 $log 会被 bash 当成变量名的一部分，
# 现场就是 "log）: unbound variable"，跟 check-all.sh 里同一个坑。
echo "== L0 自检：commit 后全量门禁（约 45s，日志 ${log}） =="
if PIMAC_L0_RUNNING=1 bash scripts/check-all.sh >"$log" 2>&1; then
  echo "✓ L0 通过：$head_sha"
  exit 0
fi

# —— 失败：先报现场，再决定能不能动 HEAD ——
echo "✗ L0 失败：全量门禁没全绿"
grep -E "^== |✗|✘|FAILED|failed|失败|Traceback|error TS" "$log" | tail -20

# 两种情况下 HEAD 不归 L0 管，动了会把别的操作搞乱，只报错不自动回滚：

# 1) rebase 进行中：post-commit 时 rebase-merge / rebase-apply 仍在，HEAD 归 rebase 管
for marker in rebase-merge rebase-apply; do
  if [ -e "$(git rev-parse --git-path "${marker}")" ]; then
    echo "！ 检测到 ${marker}（rebase 进行中），不做自动回滚，先把 rebase 跑完或 abort 掉。"
    echo "  完整日志：${log}"
    exit 1
  fi
done

# 2) 合并提交：reset --soft HEAD~1 只沿第一个 parent 后退，合并结果会被拆散。
#    注意不能靠 MERGE_HEAD 判断——git 建完合并提交就把它删了，post-commit 阶段根本看不到，
#    只能直接数提交对象的 parent。
parent_words=$(git rev-list --parents -n 1 HEAD | wc -w | tr -d ' ')
if [ "${parent_words}" -gt 2 ]; then
  echo "！ 这次是合并提交（$((parent_words - 1)) 个 parent），不做自动回滚，请手动处理。"
  echo "  完整日志：${log}"
  exit 1
fi

if git rev-parse --verify -q HEAD~1 >/dev/null; then
  git reset --soft HEAD~1 || { echo "！ 自动回滚失败，请手动执行：git reset --soft HEAD~1"; exit 1; }
else
  # 仓库第一个提交没有 parent，reset 无处可退，只能删引用；内容同样留在暂存区
  git update-ref -d HEAD || { echo "！ 自动回滚失败，请手动执行：git update-ref -d HEAD"; exit 1; }
fi

echo "↩ 已软回滚 ${head_sha}：提交被撤掉，改动全在暂存区（git status 可见），代码没丢"
echo "  修好重新 commit 会自动再跑一次；完整日志：$log"
exit 1
