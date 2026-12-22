#!/usr/bin/env node
/**
 * 协议事件名 ↔ 三端实现的交叉断言。
 *
 * 背景：`protocol/bridge.schema.json` 的 `event` 枚举是真源，但三端都靠**字符串字面量**
 * 分派（picore 的 `EVENT_TYPES`、web 的 `frame.event === '...'`、macOS 的
 * `event.event == "..."`）。schema 与字面量之间此前没有任何机械校验：
 * - schema 加了一个事件，两端都没接 → 静默丢弃，只能靠人看代码发现；
 * - 某端把事件名拼错（如 `checkpoint.restore`）→ 分派分支永不命中，同样是静默失效。
 *
 * 本脚本做三件事：
 * 1. **上游 pi 事件都在协议里**：`EVENT_TYPES` 是 pi 原始事件白名单，其中每个名字
 *    要么是 schema 声明的事件，要么命中 `PICORE_INTERNAL_ALIASES`（picore 内部形态，
 *    不对外广播），否则说明线上会转发一个协议没声明的事件。
 * 2. **客户端只分派协议里声明过的事件**：web / macOS 源码里出现的 `xxx.event === '...'`
 *    字面量必须都在枚举内 —— 反向抓拼写错误。
 * 3. **该两端处理的语义事件确实都接了**：`CLIENT_REQUIRED` 是需要客户端动作的事件
 *    （检查点、Plan 违规、ui.unsupported、pi.exit、工具执行三连），必须同时出现在
 *    web 与 macOS 源码里；协议新增同类事件时，把它加进这份清单即可被门禁盯住。
 *
 * 用法：
 *   node scripts/check-event-coverage.mjs          # 校验，失败退出 1
 *   node scripts/check-event-coverage.mjs --list   # 只打印三端覆盖情况
 *   node scripts/check-event-coverage.mjs --self-test   # 用假样例自检判定逻辑
 */

import { readFileSync, readdirSync, statSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const LIST_ONLY = process.argv.includes('--list');

/** picore 侧 pi 原始事件白名单所在文件。 */
const EVENT_TYPES_FILE = 'picore/picore/rpc/commands.py';

/** picore 内部别名：只在本进程内流转、不按原名对外广播，因此协议里不需要有。 */
const PICORE_INTERNAL_ALIASES = new Map([
  ['agent_end', '归一为 agent_settled 后再广播'],
  ['message_start', '仅用于流式分片定位，不单独广播'],
  ['message_end', '仅用于流式收尾，不单独广播'],
  ['session_created', '归一为 session.changed'],
  ['session_switched', '归一为 session.changed'],
]);

/**
 * schema 声明了、但 picore 不会广播给客户端的事件（显式记账，避免"忘了接"和"故意不接"混为一谈）。
 */
const PICORE_NOT_FORWARDED = new Map([
  ['agent_ready', 'fake_pi 的就绪信号，picore 只用于 wait_ready 判定，随后以 pi.ready 广播'],
]);

/** 需要两端都有处理逻辑的事件（协议新增同类事件时补到这里）。 */
const CLIENT_REQUIRED = [
  'checkpoint.created',
  'checkpoint.deleted',
  'checkpoint.restored',
  'plan.violation',
  'ui.unsupported',
  'pi.exit',
  'tool_execution_start',
  'tool_execution_update',
  'tool_execution_end',
];

/** 三端源码怀疑范围（只扫实现，不扫测试与 fixtures）。 */
const SOURCES = [
  { name: 'picore', dirs: ['picore/picore'], ext: ['.py'] },
  { name: 'web', dirs: ['web/src'], ext: ['.ts', '.tsx'] },
  { name: 'macos', dirs: ['macos/Sources'], ext: ['.swift'] },
];

const QUOTES = [`'`, `"`];

/** 递归列出文件（跳过隐藏目录与 .venv / node_modules / build 之类）。 */
function walk(dir, ext, out) {
  let entries;
  try {
    entries = readdirSync(dir);
  } catch {
    return out;
  }
  for (const name of entries) {
    if (name.startsWith('.') || name === 'node_modules' || name === 'build' || name === 'dist') continue;
    const full = path.join(dir, name);
    const stat = statSync(full);
    if (stat.isDirectory()) walk(full, ext, out);
    else if (ext.some((suffix) => name.endsWith(suffix))) out.push(full);
  }
  return out;
}

/** 收集某端全部源码文本（拼接后用于字面量查找）。 */
function collectSource(spec) {
  const files = [];
  for (const dir of spec.dirs) walk(path.join(ROOT, dir), spec.ext, files);
  return { files, text: files.map((f) => readFileSync(f, 'utf8')).join('\n') };
}

/** 源码里是否出现过该事件名的字符串字面量。 */
function mentions(text, event) {
  return QUOTES.some((q) => text.includes(`${q}${event}${q}`));
}

/** 从 `EVENT_TYPES = {...}` 里抓出事件名。 */
function readEventTypes() {
  const raw = readFileSync(path.join(ROOT, EVENT_TYPES_FILE), 'utf8');
  const start = raw.indexOf('EVENT_TYPES = {');
  if (start < 0) throw new Error(`${EVENT_TYPES_FILE} 里找不到 EVENT_TYPES 集合`);
  const end = raw.indexOf('}', start);
  const block = raw.slice(start, end);
  return [...block.matchAll(/"([a-z_.]+)"/g)].map((m) => m[1]);
}

/**
 * 抓客户端 `X.event === '...'` / `X.event == "..."` 分派字面量。
 * 覆盖 web（`frame.event ===`）与 Swift（`event.event ==`）两种写法。
 */
function readDispatched(text) {
  const found = new Set();
  const pattern = /\.event\s*===?\s*(['"])([a-z_.]+)\1/g;
  for (const match of text.matchAll(pattern)) found.add(match[2]);
  return found;
}

/**
 * 纯判定逻辑：给定声明的枚举、picore 的 EVENT_TYPES 与三端源码文本，返回问题清单。
 * 抽成纯函数是为了 `--self-test` 能在不碰真实仓库的情况下验证三类问题都能被抓到。
 */
function evaluate({ declared, eventTypes, texts, clientRequired = CLIENT_REQUIRED, notForwarded = PICORE_NOT_FORWARDED }) {
  const declaredSet = new Set(declared);
  const problems = [];

  // 1) picore 转发的 pi 事件必须在协议里声明
  for (const name of eventTypes) {
    if (declaredSet.has(name)) continue;
    if (PICORE_INTERNAL_ALIASES.has(name)) continue;
    problems.push(
      `${EVENT_TYPES_FILE} 的 EVENT_TYPES 收了 "${name}"，但 protocol/bridge.schema.json 的 event 枚举没声明它` +
        `（要么补进枚举，要么在 PICORE_INTERNAL_ALIASES 里说明这是内部别名）`
    );
  }
  // 反向：声明了的事件里，picore 至少要认得（内部别名、不转发项与 unknown 除外）
  for (const name of declared) {
    if (name === 'unknown') continue;
    if (eventTypes.includes(name)) continue;
    if (notForwarded.has(name)) continue;
    if (!mentions(texts.picore, name)) {
      problems.push(
        `schema 声明了 "${name}"，但 picore 侧既不在 EVENT_TYPES 也没出现过这个字面量` +
          `（若它本就不该广播给客户端，加进 PICORE_NOT_FORWARDED 并写清理由）`
      );
    }
  }
  // 记账项也要跟着 schema 走，防止协议删了事件、脚本还留着旧白名单
  for (const name of notForwarded.keys()) {
    if (!declaredSet.has(name)) problems.push(`PICORE_NOT_FORWARDED 里的 "${name}" 已不在 schema 枚举中，请同步清理本脚本`);
  }

  // 2) 客户端分派的事件名必须在枚举内
  for (const name of ['web', 'macos']) {
    for (const event of readDispatched(texts[name])) {
      if (!declaredSet.has(event)) {
        problems.push(`${name} 分派了 "${event}"，但 schema 的 event 枚举里没有 —— 疑似拼写错误或漏声明`);
      }
    }
  }

  // 3) 需要客户端动作的事件必须两端都接
  for (const event of clientRequired) {
    if (!declaredSet.has(event)) {
      problems.push(`CLIENT_REQUIRED 里的 "${event}" 已不在 schema 枚举中，请同步清理本脚本`);
      continue;
    }
    for (const name of ['web', 'macos']) {
      if (!mentions(texts[name], event)) {
        problems.push(`"${event}" 需要客户端响应，但 ${name} 源码里找不到这个字面量`);
      }
    }
  }
  return problems;
}

/** 自带用例：坏样例必须被抓、好样例必须放行，防止脚本本身失效后静默全绿。 */
function selfTest() {
  const declared = ['alpha', 'beta', 'gamma'];
  const ok = evaluate({
    declared,
    eventTypes: ['alpha'],
    // beta/gamma 由 picore 广播、两端各自分派，构成一份"完全对齐"的样例。
    texts: {
      picore: '"beta" "gamma"',
      web: "f.event === 'beta' || f.event === 'gamma'",
      macos: 'e.event == "beta" || e.event == "gamma"',
    },
    clientRequired: ['beta', 'gamma'],
    notForwarded: new Map(),
  });
  const cases = [
    ['正常样例应放行', ok.length === 0, ok.join('; ')],
    [
      'EVENT_TYPES 多收了协议没声明的事件',
      evaluate({ declared, eventTypes: ['alpha', 'delta'], texts: { picore: 'alpha', web: '', macos: '' }, clientRequired: [] })
        .some((line) => line.includes('"delta"')),
      '',
    ],
    [
      '客户端分派拼错的事件名',
      evaluate({ declared, eventTypes: ['alpha'], texts: { picore: 'alpha', web: "f.event === 'betta'", macos: '' }, clientRequired: [] })
        .some((line) => line.includes('"betta"')),
      '',
    ],
    [
      '需要客户端响应却没人接',
      evaluate({ declared, eventTypes: ['alpha'], texts: { picore: 'alpha', web: 'beta', macos: '' }, clientRequired: ['beta'] })
        .some((line) => line.includes('"beta"')),
      '',
    ],
    [
      '白名单残留已删除的事件',
      evaluate({
        declared,
        eventTypes: ['alpha'],
        texts: { picore: 'alpha', web: '', macos: '' },
        clientRequired: [],
        notForwarded: new Map([['gone', '旧事件']]),
      }).some((line) => line.includes('"gone"')),
      '',
    ],
  ];
  let failed = 0;
  for (const [name, passed, detail] of cases) {
    if (passed) {
      console.log(`  ✓ ${name}`);
      continue;
    }
    failed += 1;
    console.log(`  ✗ ${name}${detail ? `（${detail}）` : ''}`);
  }
  if (failed > 0) {
    console.error(`✗ 自检失败 ${failed} 项：脚本判定逻辑已不可信，先修脚本`);
    process.exit(1);
  }
  console.log(`✓ 自检通过：${cases.length} 个用例`);
}

function main() {
  if (process.argv.includes('--self-test')) {
    selfTest();
    return;
  }

  const schema = JSON.parse(readFileSync(path.join(ROOT, 'protocol/bridge.schema.json'), 'utf8'));
  const declared = schema.$defs?.event?.properties?.event?.enum;
  if (!Array.isArray(declared) || declared.length === 0) {
    console.error('✗ 无法从 schema 读出 event 枚举：protocol/bridge.schema.json → $defs.event.properties.event.enum');
    process.exit(1);
  }

  const sources = SOURCES.map((spec) => ({ ...spec, ...collectSource(spec) }));
  const byName = Object.fromEntries(sources.map((s) => [s.name, s]));
  const texts = { picore: byName.picore.text, web: byName.web.text, macos: byName.macos.text };
  const eventTypes = readEventTypes();
  const problems = evaluate({ declared, eventTypes, texts });

  if (LIST_ONLY) {
    console.log(`schema 声明事件 ${declared.length} 个：${declared.join(', ')}`);
    for (const name of ['picore', 'web', 'macos']) {
      const hit = declared.filter((event) => mentions(texts[name], event));
      console.log(`  ${name}: ${hit.length}/${declared.length} → ${hit.join(', ')}`);
    }
    console.log(`  CLIENT_REQUIRED: ${CLIENT_REQUIRED.join(', ')}`);
    console.log(`  PICORE_NOT_FORWARDED: ${[...PICORE_NOT_FORWARDED.keys()].join(', ') || '(无)'}`);
  }

  if (problems.length > 0) {
    console.error(`✗ 事件名与三端实现不一致（${problems.length} 处）：`);
    for (const line of problems) console.error(`  - ${line}`);
    process.exit(1);
  }
  console.log(`✓ 事件覆盖一致：schema ${declared.length} 个事件，CLIENT_REQUIRED ${CLIENT_REQUIRED.length} 个两端均接`);
}

main();
