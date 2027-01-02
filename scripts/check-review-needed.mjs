#!/usr/bin/env node
/**
 * 高风险改动判定：判断一组改动文件是否需要按 docs/REVIEW_POLICY.md 做独立复核。
 *
 * 用法：
 *   node scripts/check-review-needed.mjs --base origin/main
 *   node scripts/check-review-needed.mjs --files protocol/bridge.schema.json
 *   node scripts/check-review-needed.mjs --self-test
 *
 * 退出码：0 输出分类结果（无论是否需要复核）；1 自检失败；2 用法/参数错误。
 * 注意：本脚本只做路径分类，不执行复核、不改代码、不调用模型。
 */
import path from 'node:path'
import { execFileSync } from 'node:child_process'

const ROOT = path.resolve(import.meta.dirname, '..')

// 与 docs/REVIEW_POLICY.md §2 的高风险路径表保持一致；改这里也必须改文档和 self-test。
const RULES = [
  {
    id: 'protocol',
    label: '协议契约（schema / fixtures）',
    match: (f) => f === 'protocol' || f.startsWith('protocol/'),
  },
  {
    id: 'session-rpc',
    label: '会话切换 / RPC 子进程 / 后台任务',
    match: (f) =>
      f === 'picore/picore/sessions.py' ||
      f.startsWith('picore/picore/rpc/') ||
      f === 'picore/picore/tasks.py',
  },
  {
    id: 'path-git',
    label: '路径校验 / 文件与 Git 破坏性操作',
    match: (f) => f === 'picore/picore/paths.py' || f === 'picore/picore/workspace.py',
  },
  {
    id: 'auth-perm',
    label: '权限 / 密钥 / 认证 / 配对',
    match: (f) =>
      [
        'picore/picore/security.py',
        'picore/picore/permissions.py',
        'picore/picore/secrets.py',
        'picore/picore/devices.py',
        'picore/picore/pairing.py',
        'picore/picore/envpolicy.py',
        'picore/picore/config.py',
        'picore/picore/share.py',
        'picore/picore/api/auth.py',
        'picore/picore/api/ws.py',
        'picore/picore/api/http.py',
        'macos/Sources/PiMacKit/Domain/PermissionCenter.swift',
        'macos/Sources/PiMacKit/Support/KeychainStore.swift',
      ].includes(f),
  },
  {
    id: 'transport',
    label: '三端传输 / 连接状态机',
    match: (f) =>
      f.startsWith('web/src/bridge/') ||
      f === 'web/src/state/model.ts' ||
      f.startsWith('macos/Sources/PiMacKit/Transport/') ||
      f === 'macos/Sources/PiMacKit/Support/WebSocketOpenCenter.swift',
  },
  {
    id: 'governance',
    label: '门禁 / 规则 / CI 与复核策略自身',
    match: (f) =>
      f.startsWith('.github/') ||
      f === 'AGENTS.md' ||
      f === 'docs/REVIEW_POLICY.md' ||
      f === 'docs/AI_QUALITY_RULES.md' ||
      f === 'scripts/check-all.sh' ||
      f === 'scripts/weekly-patrol.sh' ||
      f.startsWith('scripts/check-') ||
      f.startsWith('scripts/gate-') ||
      f.startsWith('scripts/git-hooks/') ||
      f === 'scripts/arch-baseline.json' ||
      f === 'scripts/test-gap-allow.json',
  },
]

function normalize(file) {
  let f = file.trim().replaceAll('\\', '/')
  if (path.isAbsolute(f)) f = path.relative(ROOT, f).split(path.sep).join('/')
  return f.replace(/^\.\//, '')
}

function classify(files) {
  const hits = []
  const seen = new Set()
  for (const raw of files) {
    const file = normalize(raw)
    if (!file || seen.has(file)) continue
    seen.add(file)
    for (const rule of RULES) {
      if (rule.match(file)) hits.push({ file, rule })
    }
  }
  return hits
}

const CASES = [
  // 高风险：每一类至少一例，防止规则被删空后静默失效
  { file: 'protocol/bridge.schema.json', high: true },
  { file: 'protocol/fixtures/messages.json', high: true },
  { file: 'picore/picore/sessions.py', high: true },
  { file: 'picore/picore/rpc/commands.py', high: true },
  { file: 'picore/picore/rpc/supervisor.py', high: true },
  { file: 'picore/picore/tasks.py', high: true },
  { file: 'picore/picore/paths.py', high: true },
  { file: 'picore/picore/workspace.py', high: true },
  { file: 'picore/picore/security.py', high: true },
  { file: 'picore/picore/permissions.py', high: true },
  { file: 'picore/picore/secrets.py', high: true },
  { file: 'picore/picore/api/auth.py', high: true },
  { file: 'picore/picore/api/ws.py', high: true },
  { file: 'picore/picore/api/http.py', high: true },
  { file: 'web/src/bridge/client.ts', high: true },
  { file: 'web/src/state/model.ts', high: true },
  { file: 'macos/Sources/PiMacKit/Transport/BridgeClient.swift', high: true },
  { file: 'macos/Sources/PiMacKit/Support/KeychainStore.swift', high: true },
  // 门禁 / 规则 / CI 自身：改这里能放宽判据或删掉自检，必须独立复核
  { file: '.github/workflows/quality.yml', high: true },
  { file: '.github/workflows/patrol.yml', high: true },
  { file: '.github/pull_request_template.md', high: true },
  { file: 'AGENTS.md', high: true },
  { file: 'docs/REVIEW_POLICY.md', high: true },
  { file: 'docs/AI_QUALITY_RULES.md', high: true },
  { file: 'scripts/check-all.sh', high: true },
  { file: 'scripts/check-review-needed.mjs', high: true },
  { file: 'scripts/gate-release.sh', high: true },
  { file: 'scripts/weekly-patrol.sh', high: true },
  { file: 'scripts/git-hooks/post-commit', high: true },
  { file: 'scripts/arch-baseline.json', high: true },
  { file: 'scripts/test-gap-allow.json', high: true },
  // 低/中风险：普通文档、UI 视图、测试不触发
  { file: 'README.md', high: false },
  { file: 'CONTRIBUTING.md', high: false },
  { file: 'docs/VERIFICATION.md', high: false },
  { file: 'CHANGELOG.md', high: false },
  { file: 'picore/tests/test_paths.py', high: false },
  { file: 'web/src/components/UsageScreen.tsx', high: false },
  { file: 'web/tests/model.usage.test.ts', high: false },
  { file: 'macos/Sources/PiMacApp/Views/UsageView.swift', high: false },
]

function selfTest() {
  const failures = []
  for (const c of CASES) {
    const got = classify([c.file]).length > 0
    if (got !== c.high) {
      failures.push(`期望 ${c.high ? '高风险' : '非高风险'}，实际相反：${c.file}`)
    }
  }
  if (failures.length > 0) {
    console.error('self-test 失败：路径规则与预期不一致，先修脚本/文档再谈复核')
    for (const f of failures) console.error(`  ${f}`)
    process.exit(1)
  }
  console.log(`self-test 通过（${CASES.length} 条用例，${RULES.length} 类高风险路径）`)
}

function git(args) {
  try {
    return execFileSync('git', args, {
      cwd: ROOT,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    })
      .split('\n')
      .map((s) => s.trim())
      .filter(Boolean)
  } catch {
    return null
  }
}

function printResult(files) {
  const hits = classify(files)
  if (hits.length === 0) {
    console.log('独立复核：不需要（未命中高风险路径）')
    return
  }
  console.log('独立复核：需要')
  for (const hit of hits) {
    console.log(`- [${hit.rule.label}] ${hit.file}`)
  }
  console.log('复核要求与预算见 docs/REVIEW_POLICY.md')
}

const args = process.argv.slice(2)
if (args.includes('--help') || args.includes('-h')) {
  console.log('用法：node scripts/check-review-needed.mjs [--base <ref>] [--files <file>...] [--self-test]')
  process.exit(0)
}
if (args.includes('--self-test')) {
  selfTest()
  process.exit(0)
}

let files = []
let base = null
let i = 0
while (i < args.length) {
  const a = args[i]
  if (a === '--files') {
    const rest = args.slice(i + 1)
    if (rest.length === 0) {
      console.error('--files 至少需要一个路径')
      process.exit(2)
    }
    files.push(...rest)
    break
  } else if (a === '--base') {
    if (i + 1 >= args.length) {
      console.error('--base 需要一个 git ref')
      process.exit(2)
    }
    base = args[i + 1]
    i += 2
  } else {
    console.error(`未知参数：${a}`)
    process.exit(2)
  }
}

if (files.length === 0) {
  if (base) {
    if (!git(['rev-parse', '--verify', '--quiet', `${base}^{commit}`])) {
      console.error(`找不到 git ref：${base}`)
      process.exit(2)
    }
  } else {
    for (const candidate of ['origin/main', 'main', 'HEAD~1']) {
      if (git(['rev-parse', '--verify', '--quiet', `${candidate}^{commit}`])) {
        base = candidate
        break
      }
    }
  }
  const collected = []
  if (base) {
    collected.push(...(git(['diff', '--name-only', `${base}...HEAD`]) || []))
  }
  collected.push(...(git(['diff', '--name-only', 'HEAD']) || []))
  collected.push(...(git(['ls-files', '--others', '--exclude-standard']) || []))
  files = [...new Set(collected)]
  if (files.length === 0) {
    console.log('独立复核：不需要（没有检测到改动文件）')
    process.exit(0)
  }
}

printResult(files)
