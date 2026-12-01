#!/usr/bin/env node
/**
 * 重复代码检查（TS / Vue 模板，零依赖，针对 AI"新写一遍而不是复用"的行为）
 *
 * 回灌自真实项目，默认窗口 12 行、扫 src/ 下的 .ts 与 .vue。
 * 换项目：改 walk() 里的扩展名与 IGNORE_DIRS（多语言词条、静态数据、纯类型定义要排除）。
 *
 * 原理：把源码切成"规范化后的连续行窗口"，相同窗口出现在不同位置即算重复。
 * 为什么用窗口而不是 AST：跨 .vue / .ts 也能比，且不会因格式化差异误报。
 *
 * 用法：
 *   node scripts/check-dup.mjs                 检查 src/（默认窗口 12 行）
 *   node scripts/check-dup.mjs --window 8      调阈值
 *   node scripts/check-dup.mjs --files a.ts b.ts   只看指定文件
 *   node scripts/check-dup.mjs --report-only   只报告，不失败（接入初期用）
 *
 * 阈值取 12 行而不是 8：本仓库有大量"读配置 → 判空 → 调 LLM → 写文件"的相似骨架，
 * 窗口太小会把它们全报出来，告警一多就没人看。
 */
import fs from 'node:fs'
import path from 'node:path'
import crypto from 'node:crypto'
import { execSync } from 'node:child_process'

const ROOT = execSync('git rev-parse --show-toplevel', { encoding: 'utf8' }).trim()
process.chdir(ROOT)

const argv = process.argv.slice(2)
const getArg = (name, def) => {
  const i = argv.indexOf(name)
  return i >= 0 ? argv[i + 1] : def
}
const WINDOW = Number(getArg('--window', 12))
const REPORT_ONLY = argv.includes('--report-only')
const fileArgIdx = argv.indexOf('--files')
const explicitFiles = fileArgIdx >= 0 ? argv.slice(fileArgIdx + 1).filter((a) => !a.startsWith('--')) : null

function walk(dir, out = []) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    if (e.name.startsWith('.') || e.name === 'node_modules') continue
    const full = path.join(dir, e.name)
    if (e.isDirectory()) walk(full, out)
    // IGNORE_DIRS 用 POSIX 正则，win32 下必须把反斜杠转正
    else if (/\.(ts|tsx|py|swift)$/.test(e.name) && !e.name.endsWith('.d.ts')) out.push(full.split(path.sep).join('/'))
  }
  return out
}

// 结构性重复不算债务：多语言词条、静态数据、类型定义天然大段相似
// 本仓库三语言：web 前端、picore 服务端、macos 原生壳
const IGNORE_DIRS = [
  /^web\/node_modules\//, /^picore\/.venv\//, /^macos\/.build\//,
  /^picore\/tests\//, /^picore\/fake_pi\//, /^macos\/Tests\//, // 测试替身/夹具天然成段相似
  /^picore\/picore\/translate\/commands\.json$/,
]

const files = explicitFiles?.length
  ? explicitFiles.filter((f) => fs.existsSync(f))
  : walk('.').filter((f) => !IGNORE_DIRS.some((re) => re.test(f)))

/** 归一化：去掉注释、import、纯括号行，压缩空白 */
function normalize(file) {
  const raw = fs.readFileSync(file, 'utf8')
  const out = []
  let inBlockComment = false
  raw.split('\n').forEach((line, idx) => {
    let l = line.trim()
    if (inBlockComment) {
      if (l.includes('*/')) inBlockComment = false
      return
    }
    if (l.startsWith('/*') && !l.includes('*/')) { inBlockComment = true; return }
    if (l.startsWith('//') || l.startsWith('*') || l.startsWith('<!--')) return
    if (/^(import|export .* from|export \{) /.test(l)) return
    if (/^[{()[\];,]+$/.test(l)) return
    if (l.length < 4) return
    l = l.replace(/\s+/g, ' ')
    out.push({ line: idx + 1, text: l })
  })
  return out
}

const index = new Map()
for (const file of files) {
  const lines = normalize(file)
  for (let i = 0; i + WINDOW <= lines.length; i++) {
    const window = lines.slice(i, i + WINDOW)
    const text = window.map((w) => w.text).join('\n')
    // \W 只认 ASCII，中文会被全删；用 Unicode 属性确保中文文案也参与重复判定
    if (text.replace(/[^\p{L}\p{N}]/gu, '').length < 60) continue
    const hash = crypto.createHash('sha1').update(text).digest('hex')
    if (!index.has(hash)) index.set(hash, [])
    index.get(hash).push({ file, line: window[0].line, end: window[WINDOW - 1].line, text })
  }
}

// 只保留跨文件，或同文件但相距足够远（>窗口长度）的重复
const dups = []
for (const [, list] of index) {
  if (list.length < 2) continue
  const distinctFiles = new Set(list.map((x) => x.file)).size
  const farApart = list.length >= 2 && Math.abs(list[0].line - list[1].line) > WINDOW
  if (distinctFiles < 2 && !farApart) continue
  dups.push(list)
}

// 合并重叠窗口，避免同一段代码报几十次
const groups = []
dups.sort((a, b) => b.length - a.length)
for (const list of dups) {
  const hit = groups.find((g) =>
    g.some((x) => list.some((y) => x.file === y.file && Math.abs(x.line - y.line) < WINDOW)))
  if (hit) continue
  groups.push(list)
}

if (groups.length === 0) {
  console.log(`重复检查通过（${files.length} 个文件，窗口 ${WINDOW} 行）。`)
  process.exit(0)
}

console.log(`发现 ${groups.length} 段重复（窗口 ${WINDOW} 行）：\n`)
for (const g of groups.slice(0, 15)) {
  const total = g.reduce((n, x) => n + WINDOW, 0)
  console.log(`· ${total} 行 × ${g.length} 处`)
  for (const x of g.slice(0, 4)) console.log(`    ${x.file}:${x.line}-${x.end}`)
  console.log(`    首行：${g[0].text.split('\n')[0].slice(0, 70)}`)
  console.log('')
}

if (REPORT_ONLY) {
  console.log('（--report-only：仅报告，不阻断）')
  process.exit(0)
}
console.log('处理：签名相同或语义覆盖 ≥80% 的，抽到 utils 并由两侧复用；只在错误策略不同则加参数，不要复制。')
process.exit(1)
