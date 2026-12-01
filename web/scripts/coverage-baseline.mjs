#!/usr/bin/env node
/**
 * 覆盖率基线打印（只读，不判定成败）
 *
 * 读 vitest 的 `coverage/coverage-summary.json`，把四个口径（语句/分支/函数/行）
 * 摊平成一行一组，方便 check-all.sh 末尾直接看数、也方便 PR 里贴数字做对比。
 *
 * 为什么单独写脚本：`text` reporter 的表格宽度会随文件名伸缩，用 grep 抠
 * "All files" 那行既脆又读不出组件级数字；json-summary 是稳定的机器可读格式。
 *
 * 用法：
 *   node web/scripts/coverage-baseline.mjs                       # 默认读 web/coverage
 *   node web/scripts/coverage-baseline.mjs --dir web/coverage    # 指定目录
 *
 * 退出码：拿到数据即 0；summary 缺失（覆盖率没跑出来）返回 1，由调用方决定要不要在乎。
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const WEB_DIR = path.resolve(SCRIPT_DIR, '..');

const argv = process.argv.slice(2);
const dirArg = (() => {
  const i = argv.indexOf('--dir');
  return i >= 0 ? argv[i + 1] : undefined;
})();
const COVERAGE_DIR = path.resolve(WEB_DIR, dirArg ?? 'coverage');
const SUMMARY = path.join(COVERAGE_DIR, 'coverage-summary.json');

/** 本轮的验收重点：两个新测的组件单独列出来，别被总量平均掉 */
const FOCUS = ['src/components/PermissionCard.tsx', 'src/components/Composer.tsx'];

const METRICS = [
  ['statements', '语句'],
  ['branches', '分支'],
  ['functions', '函数'],
  ['lines', '行'],
];

function fmt(entry) {
  return METRICS.map(([key, label]) => `${label} ${String(entry[key].pct).padStart(6)}%`).join('  ');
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

console.log(`覆盖率基线（v8，report-only，未设阈值）  ${path.relative(path.resolve(WEB_DIR, '..'), SUMMARY)}`);
console.log(`  全部 src    ${fmt(total)}`);
for (const rel of FOCUS) {
  const entry = summary[path.join(WEB_DIR, rel)] ?? summary[rel];
  if (!entry) continue;
  console.log(`  ${path.basename(rel).padEnd(20)}${fmt(entry)}`);
}
process.exit(0);
