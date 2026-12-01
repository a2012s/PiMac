#!/usr/bin/env node
/**
 * 基线棘轮守卫：基线条目只许减少，不许增加（零依赖）
 *
 * 为什么需要这个：check-arch 的 --write-baseline 谁都能跑。跑一次，新增违规
 * 就从"新增"变成"存量"，门禁立刻变绿，而债一点没还。检查本身没问题，
 * 漏洞在"录基线这个动作没有第二道锁"。
 *
 * 做法：把工作区的基线文件和 git HEAD 里的版本比对，总数变大就失败。
 * 想真的加基线（只应该发生在项目初始化时），在 PR 里删掉这一步并写明理由。
 *
 * 用法：
 *   node scripts/check-baseline-growth.mjs
 *   node scripts/check-baseline-growth.mjs --baseline scripts/arch-baseline.json
 *   node scripts/check-baseline-growth.mjs --base HEAD~1
 */
import fs from 'node:fs'
import { execSync } from 'node:child_process'

const ROOT = execSync('git rev-parse --show-toplevel', { encoding: 'utf8' }).trim()
process.chdir(ROOT)

const argv = process.argv.slice(2)
const getArg = (n, d) => {
  const i = argv.indexOf(n)
  return i >= 0 ? argv[i + 1] : d
}
const BASELINE = getArg('--baseline', 'scripts/arch-baseline.json')
const BASE = getArg('--base', 'HEAD')

function readFromGit(ref) {
  try {
    const text = execSync(`git show ${ref}:${BASELINE}`, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })
    return JSON.parse(text)
  } catch {
    // 基线在 base 里不存在（首次引入）→ 当作空基线，任何非空都算新增
    return {}
  }
}

function readWorktree() {
  if (!fs.existsSync(BASELINE)) return {}
  try {
    return JSON.parse(fs.readFileSync(BASELINE, 'utf8'))
  } catch {
    console.error(`${BASELINE} 不是合法 JSON，基线已损坏`)
    process.exit(2)
  }
}

const total = (o) => Object.values(o).reduce((n, v) => n + (typeof v === 'number' ? v : 0), 0)

const before = readFromGit(BASE)
const after = readWorktree()

const grew = Object.keys(after).filter((k) => {
  const a = typeof after[k] === 'number' ? after[k] : 0
  const b = typeof before[k] === 'number' ? before[k] : 0
  return a > b
})

if (grew.length === 0) {
  console.log(`基线未增长（${total(before)} → ${total(after)} 处）。`)
  if (total(before) > total(after)) console.log('基线已收紧，好样的。')
  process.exit(0)
}

console.error(`基线被放宽了：${total(before)} → ${total(after)} 处，以下键变大：\n`)
for (const k of grew) {
  console.error(`  ✗ ${k}  ${before[k] ?? 0} → ${after[k]}`)
}
console.error('')
console.error('改法：把违规修掉，不要往基线里加。确需新增基线（仅限项目初始化）时，')
console.error('在 PR 描述里写清"新增 X 条存量债及其清理计划"，并从 CI 里临时移除本检查。')
process.exit(1)
