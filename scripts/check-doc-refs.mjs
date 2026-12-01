#!/usr/bin/env node
/**
 * 文档引用检查（评审 P2：README 的行号锚点会随代码漂移）
 *
 * 问题现场：README 里写 `config.py:215` 这类行号锚点，代码一动就指到别的函数上，
 * 而且没人会去改它 —— 文档看起来还"有出处"，实际全是错的。
 * 对策：文档只许写**符号名**，不许写行号；写了符号名就顺手校验符号真存在。
 *
 * 两条规则：
 *   doc-ref-no-line   md 里出现 `文件.ext:行号` → 失败（改成符号名）
 *   doc-ref-symbol    `文件.ext` 后面紧跟的 `符号` 必须真的定义在该文件里 → 失败
 *
 * 用法：
 *   node scripts/check-doc-refs.mjs
 *   node scripts/check-doc-refs.mjs --verbose   打印每条通过项
 *
 * 退出码：0 通过，1 有违规。
 */
import fs from 'node:fs'
import path from 'node:path'

const VERBOSE = process.argv.includes('--verbose')
const ROOT = path.resolve(import.meta.dirname, '..')

const DOC_DIRS = ['.', 'docs']
const DOC_EXT = new Set(['.md'])

const SOURCE_EXT = new Set(['.py', '.swift', '.ts', '.tsx', '.mjs', '.js', '.sh'])
// 历史快照类文档：明确声明"行号以落盘时的仓库内容为准"，行号本身就是这份记录的证据。
// 强行改符号名会丢掉"当时是哪一行"的信息，所以只跳过 no-line 规则，符号校验照旧。
const ALLOW_LINE_REFS = new Set(['docs/REVIEW_FIXES.md'])

const SKIP_DIRS = new Set([
  'node_modules', '.git', '.venv', 'build', '.build', 'dist', 'coverage', '__pycache__',
])

// ---------------------------------------------------------------------------
// 扫描
// ---------------------------------------------------------------------------
function walk(dir, filter, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    if (SKIP_DIRS.has(entry.name)) continue
    const full = path.join(dir, entry.name)
    if (entry.isDirectory()) {
      walk(full, filter, out)
    } else if (filter(entry.name)) {
      out.push(full)
    }
  }
  return out
}

const docs = []
for (const dir of DOC_DIRS) {
  const abs = path.join(ROOT, dir)
  if (!fs.existsSync(abs)) continue
  for (const file of walk(abs, (name) => DOC_EXT.has(path.extname(name)))) {
    docs.push(file)
  }
}

const sources = walk(ROOT, (name) => SOURCE_EXT.has(path.extname(name)))

// basename / 相对后缀 → 源文件，支持文档里写 `auth.py` 也能定位到 picore/picore/api/auth.py
const byName = new Map()
for (const abs of sources) {
  const rel = path.relative(ROOT, abs).split(path.sep).join('/')
  const base = path.basename(rel)
  if (!byName.has(base)) byName.set(base, [])
  byName.get(base).push(rel)
}

function resolveSource(name) {
  const clean = name.replace(/^\.\//, '')
  // 先按路径后缀精确匹配（文档里写全路径的情况）
  const suffixHits = []
  for (const abs of sources) {
    const rel = path.relative(ROOT, abs).split(path.sep).join('/')
    if (rel === clean || rel.endsWith('/' + clean)) suffixHits.push(rel)
  }
  if (suffixHits.length === 1) return suffixHits[0]
  if (suffixHits.length > 1) return suffixHits.sort((a, b) => a.length - b.length)[0]
  const base = path.basename(clean)
  const hits = byName.get(base) || []
  return hits.length > 0 ? hits[0] : null
}

// 文件里定义的名字：def/class/func/struct/enum/protocol/let/const/var/typealias/export…
const DEFINE_RE = new RegExp(
  [
    String.raw`^\s*(?:async\s+)?def\s+([A-Za-z_]\w*)`,            // python def
    String.raw`^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+|open\s+|final\s+)*class\s+([A-Za-z_]\w*)`, // python / swift class（含 final / open 修饰）
    String.raw`^\s*(?:public\s+|private\s+|internal\s+|fileprivate\s+|static\s+|final\s+|override\s+|@\w+\s+)*func\s+([A-Za-z_]\w*)`, // swift func
    String.raw`^\s*(?:public\s+|private\s+|internal\s+)?(?:struct|enum|protocol|extension|actor)\s+([A-Za-z_]\w*)`, // swift 类型
    String.raw`^\s*(?:export\s+)?(?:async\s+)?function\s+([A-Za-z_$][\w$]*)`, // js/ts function
    String.raw`^\s*(?:export\s+)?(?:const|let|var)\s+([A-Za-z_$][\w$]*)`,     // js/ts 绑定
    String.raw`^\s*(?:export\s+)?(?:type|interface)\s+([A-Za-z_$][\w$]*)`,   // ts 类型
    String.raw`^\s*(?:public\s+|private\s+|internal\s+|static\s+)*let\s+([A-Za-z_]\w*)`, // swift let
    String.raw`^\s*([A-Z][A-Z0-9_]{2,})\s*[:=]`,                  // 模块级常量
    String.raw`^([A-Za-z_]\w*)\s*=\s*`,                           // 模块级赋值（用于 RISK_ORDER 之类）
    String.raw`^\s*(?:public\s+|private\s+)?([A-Za-z_]\w*)\s*:\s*[^=]+=`, // dataclass 字段 / 带注解赋值
  ].join('|'),
  'u',
)

const defCache = new Map()
function definitionsOf(rel) {
  if (defCache.has(rel)) return defCache.get(rel)
  const abs = path.join(ROOT, rel)
  const names = new Set()
  let text = ''
  try {
    text = fs.readFileSync(abs, 'utf8')
  } catch {
    defCache.set(rel, names)
    return names
  }
  // 环境变量名（PI_BIN 之类）不是"定义"，但文档里引用它完全合法：
  // 只要文件里出现过这个大写标识符就放行。
  for (const hit of text.matchAll(/["'`]([A-Z][A-Z0-9_]{1,})["'`]/g)) {
    names.add(hit[1])
  }
  for (const line of text.split('\n')) {
    const m = DEFINE_RE.exec(line)
    if (m) {
      for (const group of m.slice(1)) {
        if (group) names.add(group)
      }
    }
  }
  defCache.set(rel, names)
  return names
}

// ---------------------------------------------------------------------------
// 检查
// ---------------------------------------------------------------------------
const violations = []
function report(doc, line, rule, message) {
  violations.push({
    doc: path.relative(ROOT, doc).split(path.sep).join('/'),
    line,
    rule,
    message,
  })
}

// `file.ext:123` / `file.ext:1,2,3` / `file.ext:12-15`
const LINE_REF_RE = /`?[\w./-]+\.(?:py|swift|tsx?|mjs|js|sh):\d+(?:[-,]\d+)*`?/g
// `file.ext` 后面隔一个"的"或省略，紧跟 `符号`
const SYMBOL_REF_RE = /`([\w./-]+\.(?:py|swift|tsx?|mjs|js|sh))`\s*(?:的\s*)?`([A-Za-z_$][\w$.:]*)`/g

let checkedSymbols = 0

/** 对一行文档跑两条规则；self-test 和真实扫描共用同一份逻辑 */
function checkLine(docLabel, lineNo, line, allowLineRefs, sink) {
  for (const match of allowLineRefs ? [] : line.matchAll(LINE_REF_RE)) {
    const token = match[0].replace(/`/g, '')
    // 端口 / IP 之类的误伤：要求冒号前是带扩展名的路径，正则已保证，这里再挡一次
    if (!/\.(?:py|swift|tsx?|mjs|js|sh):\d/.test(token)) continue
    sink.push({
      doc: docLabel,
      line: lineNo,
      rule: 'doc-ref-no-line',
      message: `行号锚点会随代码漂移：${token} → 改成符号名（如 \`${token.split(':')[0]}\` 的 \`funcName\`）`,
    })
  }

  for (const match of line.matchAll(SYMBOL_REF_RE)) {
    const [, fileName, symbol] = match
    const rel = resolveSource(fileName)
    if (!rel) {
      sink.push({
        doc: docLabel, line: lineNo, rule: 'doc-ref-symbol',
        message: `找不到被引用的源文件：${fileName}`,
      })
      continue
    }
    // `SecretStore.set` / `DeviceRegistry._persist` 这种带类名的写法，只看最后一段
    const last = symbol.split(/[.:]/).pop()
    if (!definitionsOf(rel).has(last)) {
      sink.push({
        doc: docLabel, line: lineNo, rule: 'doc-ref-symbol',
        message: `\`${symbol}\` 在 ${rel} 里没有定义（被改名或删掉了？）`,
      })
    } else {
      checkedSymbols += 1
      if (VERBOSE) console.log(`  ✓ ${fileName} → ${symbol}`)
    }
  }
  return sink
}

// ---------------------------------------------------------------------------
// --self-test：证明规则真的会拦人（不然规则悄悄失效了也没人发现）
// ---------------------------------------------------------------------------
if (process.argv.includes('--self-test')) {
  const cases = [
    // 必须报 no-line
    { line: '实现见 `picore/picore/config.py:215`。', rule: 'doc-ref-no-line', want: true },
    { line: '实现见 `config.py:12,34-40`。', rule: 'doc-ref-no-line', want: true },
    // 真实 IP / 端口不得误伤
    { line: '服务监听 `127.0.0.1:8787`。', rule: 'doc-ref-no-line', want: false },
    // 必须报 symbol 不存在
    { line: '`security.py` 的 `no_such_symbol_here` 负责校验', rule: 'doc-ref-symbol', want: true },
    // 真实符号必须放行
    { line: '`security.py` 的 `ensure_within` 负责校验', rule: 'doc-ref-symbol', want: false },
    { line: '`devices.py` 的 `DeviceRegistry._persist` 落盘', rule: 'doc-ref-symbol', want: false },
    // `final class Foo` 也算定义（此前只认裸 `class`，把真实存在的测试类误报成「没有定义」）
    { line: '客户端分类由 `KeychainStoreTests.swift` 的 `APIKeyNamesTests` 钉住', rule: 'doc-ref-symbol', want: false },
  ]
  const failures = []
  const before = checkedSymbols
  for (const item of cases) {
    const hits = checkLine('<self-test>', 1, item.line, false, []).filter((v) => v.rule === item.rule)
    const got = hits.length > 0
    if (got !== item.want) {
      failures.push(`期望 ${item.rule} ${item.want ? '报错' : '放行'}，实际相反：${item.line}`)
    }
  }
  if (failures.length > 0) {
    console.error('self-test 失败：规则和预期不一致，先修脚本再谈文档')
    for (const f of failures) console.error(`  ${f}`)
    process.exit(1)
  }
  checkedSymbols = before // self-test 的命中不算进真实统计
  console.log(`self-test 通过（${cases.length} 条用例）`)
}

for (const doc of docs) {
  const rel = path.relative(ROOT, doc).split(path.sep).join('/')
  const allowLineRefs = ALLOW_LINE_REFS.has(rel)
  const lines = fs.readFileSync(doc, 'utf8').split('\n')
  lines.forEach((line, index) => checkLine(rel, index + 1, line, allowLineRefs, violations))
}

// ---------------------------------------------------------------------------
// 输出
// ---------------------------------------------------------------------------
if (violations.length === 0) {
  console.log(`文档引用检查通过（${docs.length} 份文档，校验 ${checkedSymbols} 处符号引用）`)
  process.exit(0)
}

console.error(`文档引用检查失败：${violations.length} 处违规`)
for (const v of violations) {
  console.error(`  ${v.doc}:${v.line}  [${v.rule}] ${v.message}`)
}
process.exit(1)
