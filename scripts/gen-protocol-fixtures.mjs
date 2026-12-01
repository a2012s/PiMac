#!/usr/bin/env node
/**
 * 从协议真源生成三端共用的消息样例（fixtures）。
 *
 * 目的：让 `protocol/bridge.schema.json` 的真源地位可被行为级测试验证 ——
 * 三端（picore / macos / web）读**同一份** `protocol/fixtures/messages.json`，
 * 而不是各自抄一份字段列表。schema 增删字段时，生成物与磁盘不一致即代表
 * 三端测试覆盖的样例过期，`--check` 直接非零退出，用作门禁。
 *
 * 生成规则（最小合法样例）：
 * - 遍历 schema 顶层 `oneOf`，每个分支一条消息；
 * - 递归合并 `allOf`（消息体都 `$ref` 到 `envelope`），只填 `required` 字段；
 * - 取值优先级：`const` > `enum`（取首个非 null 值）> `pattern` 反推 > 类型默认值；
 * - `ui.request` 的 `payload` 有四种对话框，各生成一条（键名带 `/kind` 后缀，
 *   消息体里的 `type` 仍为 `ui.request`）。
 *
 * 用法：
 *   node scripts/gen-protocol-fixtures.mjs           # 重新生成
 *   node scripts/gen-protocol-fixtures.mjs --check   # 只校验，不一致则退出 1
 */

import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const SCHEMA_PATH = path.join(ROOT, 'protocol', 'bridge.schema.json');
const FIXTURE_PATH = path.join(ROOT, 'protocol', 'fixtures', 'messages.json');

const schema = JSON.parse(readFileSync(SCHEMA_PATH, 'utf8'));
const defs = schema.$defs ?? {};

/** `$ref` 解引用（带循环保护，schema 里不应出现循环）。 */
function deref(node) {
  let current = node;
  let guard = 0;
  while (current && typeof current === 'object' && current.$ref) {
    const name = String(current.$ref).split('/').pop();
    if (!Object.prototype.hasOwnProperty.call(defs, name)) {
      throw new Error(`无法解析的 $ref: ${current.$ref}`);
    }
    current = defs[name];
    if (++guard > 32) throw new Error(`$ref 层级过深（疑似循环）: ${node.$ref}`);
  }
  return current ?? {};
}

/** 把 `allOf` 摊平成一份 {properties, required}（消息体 = envelope ∪ 自身）。 */
function flatten(node) {
  const out = { properties: {}, required: [] };
  const walk = (raw) => {
    const sub = deref(raw);
    for (const part of sub.allOf ?? []) walk(part);
    Object.assign(out.properties, sub.properties ?? {});
    for (const name of sub.required ?? []) {
      if (!out.required.includes(name)) out.required.push(name);
    }
  };
  walk(node);
  return out;
}

/** 字符串字段的语义化默认值（无 pattern / const / enum 时使用）。 */
const STRING_DEFAULTS = {
  id: 'fx-msg-0001',
  path: '/tmp/pimac-fixture',
  mimeType: 'application/json',
  title: 'fixture title',
  text: 'fixture text',
  message: 'fixture message',
  key: 'fixture.key',
  deviceId: 'fx-device-0001',
  sessionId: 'fx-session-0001',
  permissionId: 'fx-permission-0001',
  pairingId: 'fx-pairing-0001',
  projectId: 'fx-project-0001',
  turnId: 'fx-turn-0001',
  messageId: 'fx-message-0001',
  serverVersion: '0.0.0-fixture',
  piVersion: '0.0.0-fixture',
  clientVersion: 'pimac-fixture/0.0.0',
};

/** 从正则反推一个合法字面量（只覆盖 schema 里出现的简单形态）。 */
function fromPattern(pattern) {
  if (pattern.includes('.')) return '1.0';
  const repeat = pattern.match(/\{(\d+)\}/);
  if (repeat) return '0'.repeat(Number(repeat[1]));
  return 'fixture';
}

function genString(node, key) {
  let value;
  if (typeof node.pattern === 'string') {
    value = fromPattern(node.pattern);
  } else if (Object.prototype.hasOwnProperty.call(STRING_DEFAULTS, key)) {
    value = STRING_DEFAULTS[key];
  } else {
    value = `fixture-${key}`;
  }
  if (typeof node.minLength === 'number' && value.length < node.minLength) {
    value = value.padEnd(node.minLength, 'x');
  }
  if (typeof node.maxLength === 'number' && value.length > node.maxLength) {
    value = value.slice(0, node.maxLength);
  }
  return value;
}

function genNumber(node) {
  const minimum = typeof node.minimum === 'number'
    ? node.minimum
    : (typeof node.exclusiveMinimum === 'number' ? node.exclusiveMinimum + 1 : 1);
  const maximum = typeof node.maximum === 'number' ? node.maximum : undefined;
  let value = minimum;
  if (value === 0 && maximum !== undefined && maximum < 1) value = maximum;
  return value;
}

function genArray(node, key) {
  if (!node.items) return [];
  const min = typeof node.minItems === 'number' ? node.minItems : 0;
  const wanted = Math.max(min, 1);
  const capped = typeof node.maxItems === 'number' ? Math.min(wanted, node.maxItems) : wanted;
  return Array.from({ length: capped }, () => genValue(node.items, key));
}

/** 只填 required 字段：样例越小越容易看出真源变更。 */
function genObject(node) {
  const { properties, required } = flatten(node);
  const out = {};
  for (const key of required) {
    out[key] = genValue(properties[key], key);
  }
  return out;
}

function genValue(rawNode, key) {
  const node = deref(rawNode);
  if (Object.prototype.hasOwnProperty.call(node, 'const')) return node.const;
  if (Array.isArray(node.enum)) {
    const first = node.enum.find((item) => item !== null);
    return first === undefined ? null : first;
  }
  if (Array.isArray(node.oneOf) && node.oneOf.length > 0) {
    return genValue(node.oneOf[0], key);
  }

  let type = node.type;
  if (Array.isArray(type)) {
    type = type.find((item) => item !== 'null');
    if (type === undefined) return null;
  }
  if (!type) {
    if (node.properties || node.allOf) type = 'object';
    else if (node.items) type = 'array';
    else return 'fixture';
  }

  switch (type) {
    case 'object':
      return genObject(node);
    case 'array':
      return genArray(node, key);
    case 'string':
      return genString(node, key);
    case 'integer':
    case 'number':
      return genNumber(node);
    case 'boolean':
      return typeof node.default === 'boolean' ? node.default : true;
    default:
      return null;
  }
}

/** ui.request 的四种对话框载荷：键名后缀 → $defs 名。 */
const UI_PAYLOAD_DEFS = [
  ['select', 'selectPayload'],
  ['confirm', 'confirmPayload'],
  ['input', 'inputPayload'],
  ['editor', 'editorPayload'],
];

function buildFixtures() {
  const branches = (schema.oneOf ?? []).map((item) => String(item.$ref ?? '').split('/').pop());
  if (branches.length === 0) throw new Error('schema 顶层 oneOf 为空，无法生成样例');

  const generated = {};
  for (const defName of branches) {
    const sample = genObject(defs[defName]);
    if (typeof sample.type !== 'string' || !sample.type) {
      throw new Error(`$defs.${defName} 生成的样例缺少 type 字段`);
    }
    generated[sample.type] = sample;
  }
  if (!generated['ui.request']) throw new Error('schema oneOf 中缺少 ui.request 分支');

  // 四种 payload 变体：都基于同一条 ui.request，只替换 payload
  const variants = new Map();
  const baseRequest = generated['ui.request'];
  for (const [kind, defName] of UI_PAYLOAD_DEFS) {
    const sample = JSON.parse(JSON.stringify(baseRequest));
    sample.payload = genObject(defs[defName]);
    if (sample.payload.kind !== kind) {
      throw new Error(`$defs.${defName} 的 kind 不是 ${kind}`);
    }
    variants.set(kind, sample);
  }
  generated['ui.request'] = variants.get('select');

  // 保证输出顺序稳定：ui.request 的四种变体紧邻在它后面
  const ordered = {};
  for (const [type, sample] of Object.entries(generated)) {
    if (type === 'ui.request') {
      for (const [kind, variant] of variants) {
        ordered[kind === 'select' ? 'ui.request' : `ui.request/${kind}`] = variant;
      }
      continue;
    }
    ordered[type] = sample;
  }
  return ordered;
}

function render() {
  const fixtures = buildFixtures();
  const doc = {
    $comment: '由 scripts/gen-protocol-fixtures.mjs 依据 protocol/bridge.schema.json 生成，请勿手改；macos / picore / web 三端共用本文件。',
    schema: 'protocol/bridge.schema.json',
    protocolVersion: schema['x-protocol-version'] ?? '1.0',
    fixtureCount: Object.keys(fixtures).length,
    fixtures,
  };
  return `${JSON.stringify(doc, null, 2)}\n`;
}

function firstDifference(expected, actual) {
  const left = expected.split('\n');
  const right = actual.split('\n');
  const limit = Math.max(left.length, right.length);
  for (let i = 0; i < limit; i += 1) {
    if (left[i] !== right[i]) {
      return {
        line: i + 1,
        expected: left[i] ?? '<缺行>',
        actual: right[i] ?? '<缺行>',
      };
    }
  }
  return null;
}

function main() {
  const check = process.argv.includes('--check');
  const text = render();

  if (check) {
    if (!existsSync(FIXTURE_PATH)) {
      console.error(`[protocol-fixtures] 缺少 ${path.relative(ROOT, FIXTURE_PATH)}，请先运行 node scripts/gen-protocol-fixtures.mjs`);
      process.exit(1);
    }
    const disk = readFileSync(FIXTURE_PATH, 'utf8');
    if (disk !== text) {
      const diff = firstDifference(text, disk);
      console.error('[protocol-fixtures] 样例与 protocol/bridge.schema.json 不一致（schema 变更后未重新生成？）');
      if (diff) {
        console.error(`  首个差异在第 ${diff.line} 行`);
        console.error(`  生成应得: ${diff.expected}`);
        console.error(`  磁盘现有: ${diff.actual}`);
      }
      console.error('  修复：node scripts/gen-protocol-fixtures.mjs');
      process.exit(1);
    }
    console.error(`[protocol-fixtures] OK：${Object.keys(JSON.parse(disk).fixtures).length} 条样例与 schema 一致`);
    return;
  }

  mkdirSync(path.dirname(FIXTURE_PATH), { recursive: true });
  writeFileSync(FIXTURE_PATH, text, 'utf8');
  const count = Object.keys(JSON.parse(text).fixtures).length;
  console.log(`[protocol-fixtures] 已写入 ${path.relative(ROOT, FIXTURE_PATH)}（${count} 条样例）`);
}

main();
