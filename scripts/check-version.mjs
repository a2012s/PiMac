#!/usr/bin/env node
/**
 * 版本号一致性检查
 *
 * 为什么需要它：版本号在仓库里有 6 个落点，真源只有一个——
 * `picore/picore/__init__.py` 的 `__version__`（`deploy/make_app_bundle.sh` 每次打包
 * patch +1 并写回它）。其余落点全是派生或展示，必须跟着走：
 *
 *   picore/pyproject.toml                       → pip show picore 的版本
 *   README.md / README.en.md                    → badge 上的数字（访客第一眼看到的）
 *   docs/PROTOCOL.md                            → `serverVersion` 字段说明
 *   macos/.../BridgeConfiguration.swift         → 客户端 hello 帧上报的 clientVersion
 *   CHANGELOG.md                                → 人读的变更记录（缺失只警告，见下）
 *
 * 这个门禁的由来：真源走到 0.3.5 时，上面几处还分别停在 0.3.0 / 0.3.1，四份数字没有
 * 一份对得上，外部读者无法判断装的到底是什么版本。所以把它变成会失败的检查。
 *
 * 用法：
 *   node scripts/check-version.mjs
 *   node scripts/check-version.mjs --verbose    打印每一处命中的字面量
 *
 * 判定：除 CHANGELOG 外均为硬失败。CHANGELOG 只警告——打包脚本自动 +1 版本号时不会
 * 顺手写日志，若把它设成硬失败，每次打包都会先红一次，逼人绕过门禁。
 */
import fs from 'node:fs'
import { execSync } from 'node:child_process'

const ROOT = execSync('git rev-parse --show-toplevel', { encoding: 'utf8' }).trim()
process.chdir(ROOT)

const VERBOSE = process.argv.slice(2).includes('--verbose')
const INIT = 'picore/picore/__init__.py'

const read = (file) => {
  try {
    return fs.readFileSync(file, 'utf8')
  } catch (err) {
    console.error(`✗ 读不到 ${file}：${err.message}`)
    process.exit(1)
  }
}

// --- 真源 ---------------------------------------------------------------
const initSrc = read(INIT)
const found = initSrc.match(/^__version__ = "([^"]*)"$/m)
if (!found) {
  console.error(`✗ ${INIT} 里找不到 \`__version__ = "X.Y.Z"\` 这一行。`)
  console.error('  打包脚本 deploy/make_app_bundle.sh 靠这行读版本，改格式会一起弄坏。')
  process.exit(1)
}
const version = found[1]
if (!/^\d+\.\d+\.\d+$/.test(version)) {
  console.error(`✗ ${INIT} 的 __version__ = "${version}" 不是 X.Y.Z 形式。`)
  process.exit(1)
}
if (VERBOSE) console.log(`真源 ${INIT} → __version__ = "${version}"`)

let failed = 0
let warned = 0
const ok = (msg) => console.log(`✓ ${msg}`)
const bad = (msg, hint) => {
  failed += 1
  console.error(`✗ ${msg}`)
  if (hint) console.error(`  → ${hint}`)
}

// --- 派生落点：必须逐字包含当前版本 -------------------------------------
const derived = [
  {
    file: 'picore/pyproject.toml',
    needle: `version = "${version}"`,
    label: 'pyproject.toml 的 version',
    hint: `改成 version = "${version}"（pip show picore 读的是这里）`,
  },
  {
    file: 'README.md',
    needle: `badge/version-${version}-blue`,
    label: 'README badge',
    hint: `badge 改成 version-${version}-blue`,
  },
  {
    file: 'README.en.md',
    needle: `badge/version-${version}-blue`,
    label: 'README.en badge',
    hint: `badge 改成 version-${version}-blue`,
  },
  {
    file: 'docs/PROTOCOL.md',
    needle: `当前 \`${version}\``,
    label: 'PROTOCOL.md 的 serverVersion 说明',
    hint: `文档里 \`serverVersion\` 的"当前"版本改成 ${version}`,
  },
  {
    file: 'macos/Sources/PiMacKit/Transport/BridgeConfiguration.swift',
    needle: `static let clientVersion = "${version}"`,
    label: 'Swift 侧 clientVersion 常量',
    hint: `BridgeConfiguration.clientVersion 改成 "${version}"`,
  },
]

for (const { file, needle, label, hint } of derived) {
  if (read(file).includes(needle)) {
    ok(`${label} = ${version}`)
  } else {
    bad(`${label} 与真源 ${version} 不一致（${file} 里找不到 ${JSON.stringify(needle)}）`, hint)
  }
}

// --- 禁止第二个字面量 ---------------------------------------------------
// 这两处历史上各写过一个数字，后来各漂各的；现在只允许"派生 / 引用常量"。
const forbidden = [
  {
    file: 'picore/picore/config.py',
    pattern: /^SERVER_VERSION = "/m,
    label: 'config.py 把 SERVER_VERSION 写成了字面量',
    hint: `改成派生：SERVER_VERSION = _package_version（from . import __version__ as _package_version）`,
  },
  {
    file: 'macos/Sources/PiMacKit/Transport/BridgeClient.swift',
    pattern: /clientVersion:\s*String\s*=\s*"/,
    label: 'BridgeClient.swift 把 clientVersion 写成了字面量',
    hint: '改成引用常量：clientVersion: String = BridgeConfiguration.clientVersion',
  },
]
for (const { file, pattern, label, hint } of forbidden) {
  if (pattern.test(read(file))) bad(`${label}（${file}）`, hint)
  else ok(`${file} 没有第二个版本字面量`)
}

// --- CHANGELOG：只警告 --------------------------------------------------
const changelog = read('CHANGELOG.md')
const unreleasedIdx = changelog.indexOf('## [Unreleased]')
const currentIdx = changelog.indexOf(`## [${version}]`)
if (currentIdx !== -1) {
  ok(`CHANGELOG 有 [${version}] 条目`)
  // Unreleased 段必须留在最上面，否则新变更会记到已发布版本名下
  if (unreleasedIdx === -1) {
    bad('CHANGELOG.md 缺少 `## [Unreleased]` 段', '在最上面补回 Unreleased 段，新变更先记在这里')
  } else if (unreleasedIdx > currentIdx) {
    bad('CHANGELOG.md 的 `## [Unreleased]` 不在最上面', '把未发布变更收进最顶上的 Unreleased 段')
  }
} else {
  warned += 1
  console.warn(`! CHANGELOG 没有 [${version}] 条目（打包脚本自动 +1 时会这样，不阻断）`)
  console.warn(`  发布前补一段：## [${version}] - YYYY-MM-DD`)
}

// --- 汇总 ---------------------------------------------------------------
console.log('')
if (failed > 0) {
  console.error(`版本号一致性：${failed} 处不符（真源 ${version}）`)
  console.log('统一到真源再提交：版本号只在一处定义，其余地方派生或引用，别再各写一个数字。')
  process.exit(1)
}
console.log(`版本号一致性通过（全部对齐 ${version}${warned ? '，1 条警告' : ''}）`)
