#!/usr/bin/env node
/**
 * Web 覆盖率基线：默认只打印，`--check` 时做"只许降这么多"的判定
 *
 * 读 vitest 的 `coverage/coverage-summary.json`，把四个口径（语句/分支/函数/行）
 * 摊平成一行一组，方便 check-all.sh 末尾直接看数、也方便 PR 里贴数字做对比。
 *
 * 为什么单独写脚本：`text` reporter 的表格宽度会随文件名伸缩，用 grep 抠
 * "All files" 那行既脆又读不出组件级数字；json-summary 是稳定的机器可读格式。
 *
 * 为什么不像 istanbul 那样直接在 vitest 配置里写死 thresholds：
 * 这个仓的覆盖率是**逐步抬**的（本轮 79%，下轮可能因为重构掉到 78%）；写死阈值
 * 只会在人为调阈值时被顺手调低，等于没有。改成把实测值存进 `coverage-baseline.json`
 * 当"最近一次已知水位"，`--check` 只拦**明显回退**（超过容差），想抬高水位就显式
 * `--update` 并让基线文件的 diff 进 code review —— 和 `scripts/check-baseline-growth.mjs`
 * 是同一套哲学。
 *
 * 用法：
 *   node web/scripts/coverage-baseline.mjs                       # 打印，永远 0（除非摘要缺失）
 *   node web/scripts/coverage-baseline.mjs --check               # 与基线比对，回退超容差则 1
 *   node web/scripts/coverage-baseline.mjs --update              # 用当前实测值刷新基线文件
 *   node web/scripts/coverage-baseline.mjs --dir web/coverage    # 指定覆盖率目录
 *
 * 退出码：0 通过 / 1 摘要缺失、回退超限或基线文件缺失。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const WEB_DIR = path.resolve(SCRIPT_DIR, '..');
const BASELINE_FILE = path.join(WEB_DIR, 'coverage-baseline.json');

const argv = process.argv.slice(2);
const dirArg = (() => {
  const i = argv.indexOf('--dir');
  return i >= 0 ? argv[i + 1] : undefined;
})();
const COVERAGE_DIR = path.resolve(WEB_DIR, dirArg ?? 'coverage');
const SUMMARY = path.join(COVERAGE_DIR, 'coverage-summary.json');
const MODE = argv.includes('--check') ? 'check' : argv.includes('--update') ? 'update' : 'print';

/** 本轮的验收重点：两个新测的组件单独盯住，别被总量平均掉 */
const FOCUS = ['src/components/PermissionCard.tsx', 'src/components/Composer.tsx'];

/**
 * 回退容差（百分点）。刻意留两个档：
 * - 整体按 0.3：全仓语句/行是几千行量级，0.3 已经能吃掉一次"新增模块没带测"；
 * - 单组件按 1.0：一个组件就几十行，改两行分支比例就跳一档，卡 0.3 会天天红。
 * 容差只向下给，向上永远不算"通过"——涨了会提示 `--update` 抬水位。
 */
const TOLERANCE = { total: 0.3, focus: 1.0 };

const METRICS = [
  ['statements', '语句'],
  ['branches', '分支'],
  ['functions', '函数'],
  ['lines', '行'],
];

function relFile(abs) {
  return path.relative(path.resolve(WEB_DIR, '..'), abs);
}

function fmt(entry) {
  return METRICS.map(([key, label]) => `${label} ${String(entry[key].pct).padStart(6)}%`).join('  ');
}

function pick(entry) {
  const out = {};
  for (const [key] of METRICS) out[key] = Number(entry[key].pct);
  return out;
}

if (!fs.existsSync(SUMMARY)) {
  console.error(`✗ 没找到覆盖率摘要：${SUMMARY}`);
  console.error('  先跑 `cd web && npx vitest run --coverage` 生成报告。');
  process.exit(1);
}

const summary = JSON.parse(fs.readFileSync(SUMMARY, 'utf8'));
const total = summary.total;
if (!total) {
  console.error('✗ coverage-summary.json 里没有 total 汇总，格式可能变了');
  process.exit(1);
}

// 缺失的重点组件直接判错：静默跳过等于这个盯梢点悄悄失效
const focusEntries = {};
for (const rel of FOCUS) {
  const entry = summary[path.join(WEB_DIR, rel)] ?? summary[rel];
  if (entry) focusEntries[rel] = entry;
}

const snapshot = {
  generatedAt: new Date().toISOString().slice(0, 10),
  total: pick(total),
  focus: Object.fromEntries(Object.entries(focusEntries).map(([rel, e]) => [rel, pick(e)])),
};

// ---------------------------------------------------------------- update
if (MODE === 'update') {
  fs.writeFileSync(BASELINE_FILE, `${JSON.stringify(snapshot, null, 2)}\n`, 'utf8');
  console.log(`已更新覆盖率基线：${relFile(BASELINE_FILE)}`);
  console.log(`  全部 src    ${fmt(total)}`);
  for (const [rel, entry] of Object.entries(focusEntries)) {
    console.log(`  ${path.basename(rel).padEnd(20)}${fmt(entry)}`);
  }
  process.exit(0);
}

// ---------------------------------------------------------------- print
if (MODE === 'print') {
  console.log(`覆盖率基线（v8，report-only，未设硬阈值）  ${relFile(SUMMARY)}`);
  console.log(`  全部 src    ${fmt(total)}`);
  for (const [rel, entry] of Object.entries(focusEntries)) {
    console.log(`  ${path.basename(rel).padEnd(20)}${fmt(entry)}`);
  }
  process.exit(0);
}

// ---------------------------------------------------------------- check
if (!fs.existsSync(BASELINE_FILE)) {
  console.error(`✗ 缺少覆盖率基线文件：${relFile(BASELINE_FILE)}`);
  console.error('  首次启用时先跑一次 `node web/scripts/coverage-baseline.mjs --update` 生成并提交。');
  process.exit(1);
}

const baseline = JSON.parse(fs.readFileSync(BASELINE_FILE, 'utf8'));
let failed = 0;
let raised = 0;

function compare(label, actual, expected, tolerance) {
  const drops = [];
  const gains = [];
  for (const [key, name] of METRICS) {
    const now = actual[key];
    const was = expected?.[key];
    if (typeof was !== 'number') continue;
    const delta = Number((now - was).toFixed(2));
    if (delta < -tolerance) drops.push(`${name} ${was}% → ${now}%（-${Math.abs(delta)}）`);
    else if (delta > 0.5) gains.push(`${name} ${was}% → ${now}%（+${delta}）`);
  }
  if (drops.length) {
    failed += 1;
    console.error(`✗ ${label} 覆盖率回退超过容差 ${tolerance} 个百分点：`);
    for (const line of drops) console.error(`    ${line}`);
  } else {
    console.log(`✓ ${label} 覆盖率未低于基线（容差 ${tolerance} 个百分点）`);
  }
  if (gains.length) {
    raised += 1;
    console.log(`  水位可抬高：${label} ${gains.join('，')} —— 跑 --update 更新基线`);
  }
  return gains.length;
}

compare('全部 src', snapshot.total, baseline.total, TOLERANCE.total);
for (const rel of FOCUS) {
  const actual = snapshot.focus[rel];
  if (!actual) {
    failed += 1;
    console.error(`✗ 覆盖率摘要里找不到重点组件 ${rel}（改名或没被覆盖到）`);
    continue;
  }
  compare(rel, actual, baseline.focus?.[rel], TOLERANCE.focus);
}

if (failed) {
  console.error('');
  console.error('覆盖率基线判定未通过。若是"新代码还没补测"，补测；若是"确实降低了水位"，');
  console.error('请在 PR 里说明原因后再 `--update`，不要静默改低基线。');
  process.exit(1);
}
if (raised) console.log('覆盖率高于基线：可用 `node web/scripts/coverage-baseline.mjs --update` 抬高水位。');
process.exit(0);
