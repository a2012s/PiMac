#!/usr/bin/env node
/**
 * 架构约束检查（PiMac 专用：Python / Swift / TS 三种语言一把扫）
 *
 * 规则不是凭空写的，逐条对应 docs/IMPLEMENTATION_PLAN.md 已经写明的意图：
 *   §2 铁律 1：视图层不得直接持有进程对象或 Pipe  → swift-app-no-process
 *   §1 目录说明：PiMacKit 是"无 UI 依赖"的共享层  → swift-kit-no-ui
 *   §1 目录说明：api/ 是 HTTP 外壳                 → py-core-no-fastapi
 *   web/src/state 是唯一的传输收口                  → web-ui-no-transport
 *   工具层必须是叶子（不被状态层反向依赖）           → web-lib-is-leaf
 *
 * 用法：
 *   node scripts/check-arch.mjs                    检查全部
 *   node scripts/check-arch.mjs --diff             只查 git 改动 + 未跟踪文件（pre-commit 用）
 *   node scripts/check-arch.mjs --strict           忽略基线，全量判死
 *   node scripts/check-arch.mjs --write-baseline   录当前违规为基线（只许在项目初始化时用）
 *
 * 基线语义（棘轮）：scripts/arch-baseline.json 按 (规则, 文件, 违例文本) 记次数。
 * 存量不阻断，新增立即失败；配合 scripts/check-baseline-growth.mjs 防止有人把新违规录进基线。
 */
import fs from 'node:fs'
import path from 'node:path'
import { execSync } from 'node:child_process'

const ROOT = execSync('git rev-parse --show-toplevel', { encoding: 'utf8' }).trim()
process.chdir(ROOT)

const BASELINE_PATH = 'scripts/arch-baseline.json'
const args = process.argv.slice(2)
const DIFF_ONLY = args.includes('--diff')
const STRICT = args.includes('--strict')
const WRITE_BASELINE = args.includes('--write-baseline')

// ---------------------------------------------------------------------------
// 规则表：改规则只改这里
// ---------------------------------------------------------------------------
const RULES = [
  {
    id: 'swift-kit-no-ui',
    include: /^macos\/Sources\/PiMacKit\//,
    ext: /\.swift$/,
    text: [{ re: /^\s*import\s+(SwiftUI|AppKit)\s*$/gm, why: 'PiMacKit 必须能在命令行 swift test 里跑，引入 UI 框架后单测要起窗口' }],
  },
  {
    id: 'swift-app-no-process',
    include: /^macos\/Sources\/PiMacApp\//,
    ext: /\.swift$/,
    text: [
      { re: /\bProcess\s*\(/g, why: '视图层不得持有进程对象（IMPLEMENTATION_PLAN §2 铁律 1），走 PiMacKit 的领域层' },
      { re: /\bPipe\s*\(/g, why: '同上：Pipe 只能在 Kit/Transport 里' },
      { re: /\bkillpg\b/g, why: '进程组终止属于服务端职责，UI 不得直接调用' },
    ],
  },
  {
    id: 'py-core-no-fastapi',
    include: /^picore\/picore\//,
    exclude: /^picore\/picore\/(api\/|app\.py$|__main__\.py$)/,
    ext: /\.py$/,
    text: [
      { re: /^\s*(?:from|import)\s+fastapi\b/gm, why: '核心逻辑不得依赖 HTTP 框架；fastapi 只允许出现在 api/ 与组合根 app.py' },
      { re: /^\s*from\s+[.\w]*\bapi\s+import\b/gm, why: '核心模块不得反向 import api/（依赖方向只能是 api → core）' },
    ],
  },
  {
    id: 'web-ui-no-transport',
    include: /^web\/src\/(components|hooks)\//,
    ext: /\.(ts|tsx)$/,
    importDeny: [
      { test: (s) => s.includes('bridge/'), why: 'UI 不得直接持有 BridgeClient；协议交互统一经 state/model' },
      { test: (s) => /\blib\/http$/.test(s), why: 'UI 不直接发 HTTP，网络错误归一化在 state 层做' },
    ],
  },
  {
    id: 'web-lib-is-leaf',
    include: /^web\/src\/lib\//,
    ext: /\.(ts|tsx)$/,
    importDeny: [
      { test: (s) => /\/(state|hooks|components)\//.test(s) || /^\.\.\/(state|hooks|components)/.test(s), why: 'lib 是叶子工具层，被状态层依赖，不能反向依赖' },
    ],
  },
]

// ---------------------------------------------------------------------------
// 扫描
// ---------------------------------------------------------------------------
const IMPORT_RE = /(?:^|\n)\s*(?:import|export)\s+(?:type\s+)?[^'"]*?from\s*['"]([^'"]+)['"]/g

function walk(dir, out = []) {
  if (!fs.existsSync(dir)) return out
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (entry.name.startsWith('.') || entry.name === 'node_modules' || entry.name === '.venv' || entry.name === '.build') continue
    const full = path.join(dir, entry.name)
    const rel = full.split(path.sep).join('/')
    if (entry.isDirectory()) walk(full, out)
    else out.push(rel)
  }
  return out
}

const ALL_ROOTS = ['macos/Sources', 'picore/picore', 'web/src']

function allFiles() {
  return ALL_ROOTS.flatMap((d) => walk(d))
}

function collectFiles() {
  if (!DIFF_ONLY) return allFiles()
  let out = ''
  let untracked = ''
  try {
    out = execSync('git -c core.quotePath=false diff --name-only --diff-filter=ACMR HEAD', { encoding: 'utf8' })
  } catch {
    return allFiles() // 无 HEAD 时退回全量
  }
  // --diff 必须含未跟踪文件：新文件正是跨层依赖最常出现的地方
  try {
    untracked = execSync('git -c core.quotePath=false ls-files --others --exclude-standard', { encoding: 'utf8' })
  } catch { untracked = '' }
  const set = new Set(
    [...out.split('\n'), ...untracked.split('\n')].map((f) => f.trim()).filter(Boolean),
  )
  return allFiles().filter((f) => set.has(f))
}

const RULE_IDS = RULES.map((r) => r.id)
const FILES = collectFiles()

// --diff 下没有改动文件时别说"通过"：那会被读成"扫过且没问题"
if (DIFF_ONLY && FILES.length === 0) {
  console.log('本次改动不涉及受检范围（macos/Sources、picore/picore、web/src），跳过。')
  process.exit(0)
}
const violations = []

for (const rel of FILES) {
  for (const rule of RULES) {
    if (!rule.include.test(rel)) continue
    if (rule.exclude && rule.exclude.test(rel)) continue
    if (rule.ext && !rule.ext.test(rel)) continue
    const text = fs.readFileSync(rel, 'utf8')
    const lineOf = (idx) => text.slice(0, idx).split('\n').length

    for (const d of rule.text ?? []) {
      for (const m of text.matchAll(d.re)) {
        violations.push({ rule: rule.id, file: rel, line: lineOf(m.index), hit: m[0].trim(), why: d.why })
      }
    }

    if (rule.importDeny) {
      for (const m of text.matchAll(IMPORT_RE)) {
        const spec = m[1]
        if (!spec) continue
        const lead = m[0].search(/import|export/)
        const line = lineOf(m.index + Math.max(lead, 0))
        for (const d of rule.importDeny) {
          if (!d.test(spec)) continue
          violations.push({ rule: rule.id, file: rel, line, hit: spec, why: d.why })
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// 基线（棘轮）
// ---------------------------------------------------------------------------
let baseline = {}
if (fs.existsSync(BASELINE_PATH)) {
  try { baseline = JSON.parse(fs.readFileSync(BASELINE_PATH, 'utf8')) } catch { baseline = {} }
}

const keyOf = (v) => `${v.rule}|${v.file}|${v.hit}`

if (WRITE_BASELINE) {
  const counts = {}
  for (const v of violations) counts[keyOf(v)] = (counts[keyOf(v)] ?? 0) + 1
  const sorted = Object.fromEntries(Object.entries(counts).sort())
  fs.writeFileSync(BASELINE_PATH, JSON.stringify(sorted, null, 2) + '\n')
  console.log(`已写入基线 ${BASELINE_PATH}：${Object.keys(sorted).length} 组，共 ${violations.length} 处`)
  process.exit(0)
}

const byKey = new Map()
for (const v of violations) {
  if (!byKey.has(keyOf(v))) byKey.set(keyOf(v), [])
  byKey.get(keyOf(v)).push(v)
}

const fresh = []
const legacy = []
for (const [key, list] of byKey) {
  const allowed = STRICT ? 0 : (baseline[key] ?? 0)
  list.slice(0, allowed).forEach((v) => legacy.push(v))
  list.slice(allowed).forEach((v) => fresh.push(v))
}

if (legacy.length) {
  const byRule = new Map()
  for (const v of legacy) byRule.set(v.rule, (byRule.get(v.rule) ?? 0) + 1)
  console.log(`存量违规 ${legacy.length} 处（已进基线，不阻断，但只许减少）：`)
  for (const [r, c] of byRule) console.log(`  ${r}: ${c}`)
  console.log('')
}

if (fresh.length) {
  console.error(`新增违规 ${fresh.length} 处：\n`)
  for (const v of fresh) {
    console.error(`  ✗ ${v.rule}  ${v.file}:${v.line}  →  ${v.hit}`)
    console.error(`     ${v.why}\n`)
  }
  console.error('改法：把依赖换成注入的端口/接口，或把共享逻辑下沉。确需例外就改 IMPLEMENTATION_PLAN.md 与 AGENTS.md，不要加豁免。')
  process.exit(1)
}

console.log(`架构检查通过（扫描 ${FILES.length} 个文件，规则 ${RULE_IDS.length} 条，新增违规 0 处）。`)
