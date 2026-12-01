#!/usr/bin/env node
/**
 * PiMac PWA 无头端到端冒烟脚本。
 *
 * 做的事：
 *   1. 用真实 PiCore + fake_pi 起服务（PI_BIN 指向 picore/fake_pi/fake_pi.py）；
 *   2. `POST /api/projects` 登记一个临时项目；
 *   3. `vite preview` 托管 web/dist，并把 /api 代理到 PiCore（模拟手机同源访问）；
 *   4. 用 puppeteer-core 驱动本机 Chrome，375x812 竖屏视口：
 *      连接页填 token → 连上 PiCore → 会话列表 → 发一轮 prompt →
 *      点掉 select 权限卡 → 等 turn 结束 → 校验正文、无横向溢出、SW 缓存不含 /api。
 *   5. 可选 `--readonly`：再起一个 readonly 的 PiCore，校验只读横幅与发送禁用。
 *
 * 用法：
 *   node scripts/e2e-smoke.mjs --work /tmp/pimac-web-e2e --out ./e2e-artifacts
 *
 * 需要的环境：Python 虚拟环境在 picore/.venv，Chrome 在 /Applications（可用 PI_CHROME 覆盖）。
 */

import { execFileSync, spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import puppeteer from 'puppeteer-core';

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const WEB_DIR = path.resolve(SCRIPT_DIR, '..');
const REPO_DIR = path.resolve(WEB_DIR, '..');
const PICORE_DIR = path.join(REPO_DIR, 'picore');
const PICORE_PY = path.join(PICORE_DIR, '.venv', 'bin', 'python');
const FAKE_PI = path.join(PICORE_DIR, 'fake_pi', 'fake_pi.py');
const CHROME =
  process.env.PI_CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

const args = process.argv.slice(2);
function argValue(flag, fallback) {
  const index = args.indexOf(flag);
  return index >= 0 && args[index + 1] ? args[index + 1] : fallback;
}

const WORK = path.resolve(argValue('--work', path.join(process.env.TMPDIR || '/tmp', 'pimac-web-e2e')));
const OUT = path.resolve(argValue('--out', path.join(WORK, 'artifacts')));
const PREVIEW_PORT = Number(argValue('--port', '4173'));
const WITH_READONLY = args.includes('--readonly');
const ONLY = argValue('--only', '');
const want = (name) => !ONLY || ONLY === name;
const PROMPT_TEXT = argValue('--prompt', '用一句中文回复：PiMac 手机端已连上 PiCore。');

const children = [];
const log = (...parts) => console.log(...parts);

function spawnTracked(command, options) {
  const child = spawn(command[0], command.slice(1), { stdio: ['ignore', 'pipe', 'pipe'], ...options });
  child.stdout.on('data', (chunk) => process.stdout.write(`  [${options.tag}] ${chunk}`));
  child.stderr.on('data', (chunk) => process.stdout.write(`  [${options.tag}] ${chunk}`));
  children.push(child);
  return child;
}

async function waitForHttp(url, timeoutMs = 30000, headers = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastError = 'timeout';
  while (Date.now() < deadline) {
    try {
      const response = await fetch(url, { headers });
      if (response.ok) return response;
      lastError = `HTTP ${response.status}`;
    } catch (error) {
      lastError = String(error);
    }
    await new Promise((resolve) => setTimeout(resolve, 250));
  }
  throw new Error(`等待 ${url} 就绪失败：${lastError}`);
}

async function sleep(ms) {
  await new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * 端口预检：残留的 picore / preview 进程会让 waitForHttp 直接探到旧服务，
 * 造成"服务已就绪"的假阳性（曾因此报 token 文件缺失，排查成本高）。
 */
async function assertPortFree(port, tag) {
  const occupied = await new Promise((resolve) => {
    const socket = net.createConnection({ host: '127.0.0.1', port });
    socket.setTimeout(800);
    socket.once('connect', () => {
      socket.destroy();
      resolve(true);
    });
    socket.once('timeout', () => {
      socket.destroy();
      resolve(false);
    });
    socket.once('error', () => resolve(false));
  });
  if (occupied) {
    throw new Error(
      `端口 ${port} 已被占用（${tag}）：可能是上次遗留的进程，先执行 lsof -ti :${port} 查到后结束，再重跑端到端。`,
    );
  }
}

/** 停掉一个子进程并等它真正退出（释放端口）。 */
async function stopChild(child) {
  if (!child || child.exitCode !== null) return;
  const exited = new Promise((resolve) => child.once('exit', resolve));
  child.kill('SIGTERM');
  await Promise.race([exited, sleep(5000)]);
}

/** 让 React 受控输入真正收到值。 */
async function setReactValue(page, selector, value) {
  await page.waitForSelector(selector);
  await page.$eval(
    selector,
    (element, next) => {
      const proto =
        element instanceof HTMLTextAreaElement
          ? window.HTMLTextAreaElement.prototype
          : window.HTMLInputElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
      setter.call(element, next);
      element.dispatchEvent(new Event('input', { bubbles: true }));
    },
    value,
  );
}

async function launchPicore({ baseDir, readonly, port, extraEnv = {} }) {
  await assertPortFree(port, readonly ? 'picore 只读实例' : 'picore');
  await mkdir(baseDir, { recursive: true });
  const argv = [PICORE_PY, '-m', 'picore', '--port', String(port)];
  if (readonly) argv.push('--readonly');
  const child = spawnTracked(argv, {
    cwd: PICORE_DIR,
    tag: readonly ? 'picore-ro' : 'picore',
    env: {
      ...process.env,
      PI_BIN: FAKE_PI,
      PIMAC_BASE_DIR: baseDir,
      PYTHONUNBUFFERED: '1',
      FAKE_PI_DELTA_DELAY: '0.01',
      ...extraEnv,
    },
  });
  await waitForHttp(`http://127.0.0.1:${port}/api/health`);
  let token = '';
  if (!readonly) token = (await readFile(path.join(baseDir, 'token'), 'utf8')).trim();
  return { token, child };
}

/**
 * `vite preview` 只托管 dist，不编译源码：每次跑端到端前必须重新 build，
 * 否则验证的是上一次的旧包（曾因此误判"补发不生效"）。
 */
async function buildDist() {
  const stdout = execFileSync(process.execPath, [path.join(WEB_DIR, 'node_modules', 'vite', 'bin', 'vite.js'), 'build'], {
    cwd: WEB_DIR,
    encoding: 'utf8',
  });
  return { stdout: stdout.trim().split('\n').slice(-4).join('\n') };
}

async function launchPreview(proxyPort, previewPort = PREVIEW_PORT) {
  await assertPortFree(previewPort, 'vite preview');
  spawnTracked(
    [process.execPath, path.join(WEB_DIR, 'node_modules', 'vite', 'bin', 'vite.js'), 'preview', '--host', '127.0.0.1', '--port', String(previewPort), '--strictPort'],
    {
      cwd: WEB_DIR,
      tag: `preview:${previewPort}`,
      env: { ...process.env, PIMAC_PROXY_TARGET: `http://127.0.0.1:${proxyPort}` },
    },
  );
  await waitForHttp(`http://127.0.0.1:${previewPort}/`);
  return `http://127.0.0.1:${previewPort}`;
}

function apiHeaders(token) {
  return token ? { Authorization: `Bearer ${token}`, 'X-PiMac-Token': token } : {};
}

async function getJson(port, token, pathname) {
  const response = await fetch(`http://127.0.0.1:${port}${pathname}`, { headers: apiHeaders(token) });
  const text = await response.text();
  if (!response.ok) throw new Error(`GET ${pathname} → HTTP ${response.status} ${text.slice(0, 200)}`);
  return JSON.parse(text);
}

async function postJson(port, token, pathname, body) {
  const response = await fetch(`http://127.0.0.1:${port}${pathname}`, {
    method: 'POST',
    headers: { ...apiHeaders(token), 'content-type': 'application/json' },
    body: JSON.stringify(body),
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`POST ${pathname} → HTTP ${response.status} ${text.slice(0, 300)}`);
  return JSON.parse(text);
}

async function openPage(browser, previewUrl) {
  const page = await browser.newPage();
  const consoleLines = [];
  page.on('console', (message) => consoleLines.push(`[${message.type()}] ${message.text()}`));
  page.on('pageerror', (error) => consoleLines.push(`[pageerror] ${error.message}`));
  const failures = [];
  page.on('response', (response) => {
    if (response.status() >= 400) failures.push(`${response.status()} ${response.request().method()} ${response.url()}`);
  });
  page.failures = failures;
  await page.setViewport({ width: 375, height: 812, deviceScaleFactor: 2, isMobile: true, hasTouch: true });
  await page.goto(previewUrl, { waitUntil: 'domcontentloaded' });
  await page.evaluate(() => {
    try {
      window.localStorage.clear();
    } catch {
      /* 忽略 */
    }
  });
  await page.reload({ waitUntil: 'networkidle2' });
  return { page, consoleLines, failures };
}

async function waitForConnected(page, timeout = 25000) {
  await page.waitForFunction(
    () => {
      const dot = document.querySelector('[data-testid="pi-status"]');
      return dot && dot.getAttribute('data-status') === 'connected';
    },
    { timeout },
  );
}

/**
 * 独立 WS 探针：不走 preview 代理，直接连 PiCore 的 `/api/ws`。
 *
 * 用来证明"WS 认证与 HTTP 认证对同一 token 结论一致"，避免只看页面是否 connected
 * （页面连不上时只会表现为重连横幅，容易和网络抖动混淆）。
 */
async function wsHandshake(port, token, timeout = 10000) {
  const url = `ws://127.0.0.1:${port}/api/ws${token ? `?token=${encodeURIComponent(token)}` : ''}`;
  return new Promise((resolve) => {
    let settled = false;
    const socket = new WebSocket(url);
    const timer = setTimeout(() => finish({ ok: false, reason: 'timeout' }), timeout);
    function finish(value) {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        socket.close();
      } catch {
        /* 忽略 */
      }
      resolve(value);
    }
    socket.addEventListener('open', () => {
      socket.send(
        JSON.stringify({
          type: 'hello',
          id: `probe-${Date.now()}`,
          protocolVersion: '1.0',
          clientKind: 'pwa',
          capabilities: [],
          lastSeq: {},
        }),
      );
    });
    socket.addEventListener('message', (event) => {
      let frame = null;
      try {
        frame = JSON.parse(typeof event.data === 'string' ? event.data : '');
      } catch {
        frame = null;
      }
      if (!frame) return;
      if (frame.type === 'hello.ack') finish({ ok: true, type: 'hello.ack', serverVersion: frame.serverVersion ?? null });
      else if (frame.type === 'error') finish({ ok: false, type: 'error', code: frame.error?.code ?? frame.code ?? null });
      else finish({ ok: true, type: frame.type });
    });
    socket.addEventListener('error', () => finish({ ok: false, reason: 'error' }));
    socket.addEventListener('close', (event) => finish({ ok: false, reason: `close ${event.code}`, closeCode: event.code }));
  });
}

/** 报告里的 console / httpFailures 必须是"截止此刻"的快照：数组是引用，直接放进去会被后续事件污染。 */
function snapshot(lines) {
  return [...lines];
}

async function scenarioTokenAndPrompt(browser, { baseDir, projectDir, artifactPrefix }) {
  const port = 8787;
  const { token } = await launchPicore({ baseDir, readonly: false, port });
  const auth = { Authorization: `Bearer ${token}` };
  const openResponse = await fetch(`http://127.0.0.1:${port}/api/projects`, {
    method: 'POST',
    headers: { ...auth, 'content-type': 'application/json' },
    body: JSON.stringify({ path: projectDir }),
  });
  if (!openResponse.ok) throw new Error(`登记项目失败：HTTP ${openResponse.status}`);
  const previewUrl = await launchPreview(port);
  const { page, consoleLines, failures } = await openPage(browser, previewUrl);
  const result = { scenario: 'token+prompt', previewUrl, picorePort: port };

  await page.waitForSelector('[data-testid="pi-token"]');
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-1-connect.png`) });
  await setReactValue(page, '[data-testid="pi-token"]', token);
  await page.click('[data-testid="pi-connect"]');
  await waitForConnected(page);
  result.connected = true;

  // 会话列表（抽屉）—— 证明会话列表与切换入口可用
  await page.click('.appbar .icon-btn[aria-label="会话"]');
  await page.waitForSelector('.drawer-layer .drawer');
  result.sessionDrawer = true;
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-2-sessions.png`) });
  await page.click('.drawer-backdrop');

  // 发一轮 prompt
  await page.waitForFunction(() => {
    const prompt = document.querySelector('[data-testid="pi-prompt"]');
    return prompt && !prompt.disabled;
  });
  await setReactValue(page, '[data-testid="pi-prompt"]', PROMPT_TEXT);
  await page.click('[data-testid="pi-send"]');

  // 权限审批卡：fake_pi 会在 prompt 中抛出 select 对话框
  await page.waitForSelector('[data-testid="pi-option-0"]', { timeout: 30000 });
  result.permissionCard = true;
  result.permissionOptions = await page.$$eval('.permission .option-text', (nodes) =>
    nodes.map((node) => node.textContent || ''),
  );
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-3-permission.png`) });
  await page.click('[data-testid="pi-option-0"]');
  await page.waitForFunction(
    () => Boolean(document.querySelector('.permission.answered')) || !document.querySelector('.permission'),
    { timeout: 15000 },
  );
  result.permissionAnswered = await page.evaluate(() => {
    const answered = document.querySelector('.permission.answered .permission-done');
    return answered ? (answered.textContent || '').trim() : '（卡片已随应答关闭）';
  });

  // 等 turn 结束（停止按钮消失）
  await page.waitForFunction(() => !document.querySelector('[data-testid="pi-stop"]'), { timeout: 40000 });
  await sleep(400);
  result.userText = (await page.$$eval('.msg.user .bubble', (nodes) => nodes.map((node) => node.textContent || '').join('\n'))).trim();
  result.assistantText = (await page.$$eval('.msg.assistant', (nodes) => nodes.map((node) => node.textContent || '').join('\n'))).trim();
  result.toolRows = await page.$$eval('.msg.assistant .tool-head', (nodes) => nodes.map((node) => node.textContent || ''));
  result.turnEnded = true;

  // 工具调用折叠行：点开 → 出现参数/结果面板；再点收起
  if (result.toolRows.length > 0) {
    await page.click('.msg.assistant .tool-head');
    await page.waitForSelector('.msg.assistant .tool-body', { timeout: 10000 });
    result.toolExpanded = (await page.$eval('.msg.assistant .tool-body', (node) => (node.textContent || '').slice(0, 200))).trim();
    await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-6-tool-open.png`) });
    await page.click('.msg.assistant .tool-head');
    result.toolCollapsed = await page.evaluate(() => !document.querySelector('.msg.assistant .tool-body'));
  }

  // 375px 竖屏无横向溢出
  const metrics = await page.evaluate(() => ({
    innerWidth: window.innerWidth,
    scrollWidth: document.documentElement.scrollWidth,
    bodyScrollWidth: document.body.scrollWidth,
  }));
  result.layout = metrics;
  result.noHorizontalOverflow = metrics.scrollWidth <= metrics.innerWidth + 1;

  // Service worker：注册 → 激活 → 只缓存静态外壳，不缓存 /api
  await page.evaluate(async () => {
    if (!('serviceWorker' in navigator)) return;
    await navigator.serviceWorker.ready.catch(() => undefined);
  });
  await sleep(600);
  result.caches = await page.evaluate(async () => {
    if (!('caches' in window)) return { supported: false, keys: [], requests: [] };
    const keys = await caches.keys();
    const requests = [];
    for (const key of keys) {
      const cache = await caches.open(key);
      for (const request of await cache.keys()) requests.push(request.url);
    }
    return { supported: true, keys, requests };
  });
  result.noApiInCache = (result.caches.requests ?? []).every((url) => !url.includes('/api/'));

  // 文件只读浏览：打开文件面板 → 目录列表 → 预览 README.md
  await page.click('.appbar .icon-btn[aria-label="文件"]');
  await page.waitForSelector('.overlay .file-list .file-row', { timeout: 20000 });
  result.files = await page.$$eval('.overlay .file-list .file-name', (nodes) => nodes.map((node) => node.textContent || ''));
  const readmeRow = await page.$$('.overlay .file-list .file-row');
  const target = await page.evaluateHandle(() => {
    const rows = Array.from(document.querySelectorAll('.overlay .file-list .file-row'));
    return rows.find((row) => (row.textContent || '').includes('README.md')) || rows[0];
  });
  result.fileRowCount = readmeRow.length;
  if (target) {
    await target.asElement()?.click();
    await page.waitForSelector('.preview-layer', { timeout: 20000 });
    result.filePreview = (await page.$eval('.preview-layer', (node) => node.textContent || '')).slice(0, 400);
    await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-5-file-preview.png`) });
    await page.click('.preview-layer .overlay-head .btn.ghost.small');
    await page.waitForFunction(() => !document.querySelector('.preview-layer'));
  }
  // Diff 只读浏览
  await page.click('.overlay .tabs .tab:nth-child(2)');
  await page.waitForSelector('.overlay .file-list .file-row', { timeout: 20000 });
  result.changes = await page.$$eval('.overlay .file-list .file-row', (nodes) => nodes.map((node) => node.textContent || ''));
  await page.click('.overlay .file-list .file-row');
  await page.waitForSelector('.overlay .diff .diff-body', { timeout: 20000 });
  result.diffHead = (await page.$eval('.overlay .diff-head', (node) => node.textContent || '')).trim();
  result.diffLines = await page.$$eval('.overlay .diff-body .diff-line', (nodes) => nodes.length);
  result.diffAddLines = await page.$$eval('.overlay .diff-body .diff-line.add', (nodes) => nodes.length);
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-7-diff.png`) });

  await page.click('.overlay .overlay-head .btn.ghost.small');
  await page.waitForFunction(() => !document.querySelector('.overlay'));

  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-4-done.png`), fullPage: false });
  result.console = consoleLines;
  result.httpFailures = failures;
  return result;
}

/**
 * 配对场景：走真实 /api/pair/new → /api/pair/claim → /api/pair/approve → /api/pair/status 链路。
 * 前端用「一次性配对码」tab 提交，脚本扮演 Mac 端批准，最终拿到设备 token 并自动连上。
 */
async function scenarioPair(browser, { baseDir, projectDir, artifactPrefix }) {
  const port = 8789;
  const { token, child } = await launchPicore({ baseDir, readonly: false, port });
  const opened = await postJson(port, token, '/api/projects', { path: projectDir });
  const projectId = opened.project.projectId;
  const previewUrl = await launchPreview(port, 4174);
  const { page, consoleLines, failures } = await openPage(browser, previewUrl);
  const result = { scenario: 'pair', previewUrl, picorePort: port, projectId };

  const created = await postJson(port, token, '/api/pair/new', {});
  result.pairCode = created.code;

  await page.waitForSelector('[data-testid="pi-address"]');
  // 地址留空 = 同源（preview 已代理 /api 与 /api/ws），与手机直连 PiCore 的形态一致
  await page.click('[data-testid="pi-tab-pair"]');
  await page.waitForSelector('[data-testid="pi-pair-code"]');
  await setReactValue(page, '[data-testid="pi-pair-code"]', created.code);
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-1-pair-form.png`) });
  await page.click('[data-testid="pi-connect"]');

  // 等前端展示 4 位校验码（claim 成功后进入 waiting 阶段）
  await page.waitForFunction(
    () => /校验码\s*\d{4}/.test(document.querySelector('.pair-note')?.textContent || ''),
    { timeout: 15000 },
  );
  const note = (await page.$eval('.pair-note', (node) => node.textContent || '')).trim();
  result.pairNote = note;
  const verifyCode = (note.match(/校验码\s*(\d{4})/) || [])[1];
  result.verifyCode = verifyCode;

  const pending = await getJson(port, token, '/api/pair/pending');
  const target = (pending.items || []).find((item) => item.code === created.code) || (pending.items || [])[0];
  result.pendingCount = (pending.items || []).length;
  if (!target) throw new Error('pair/pending 未列出待批准配对');
  await postJson(port, token, '/api/pair/approve', { pairingId: target.pairingId, verifyCode });

  await waitForConnected(page);
  // 配对成功的判据必须是"页面用配对换来的 device token 建成了 WS"，不是只看配对接口返回
  result.connected = await page.evaluate(() => {
    const dot = document.querySelector('[data-testid="pi-status"]');
    return dot?.getAttribute('data-status') || '';
  });
  const stored = await page.evaluate(() => window.localStorage.getItem('pimac.connection.v1'));
  const parsed = stored ? JSON.parse(stored) : null;
  result.storedTokenLength = parsed?.token ? String(parsed.token).length : 0;
  result.deviceToken = parsed?.token || '';
  // device token 只在校验码批准后由 PiCore 一次性下发，脚本拿不到明文；
  // 这里断言存下来的是"设备 token 形态"（43 字符 url-safe）且不等于静态 token。
  result.storedTokenMatchesDeviceToken = Boolean(parsed?.token)
    && parsed.token !== token
    && String(parsed.token).length === 43;

  // 用这条 device token 真跑一轮对话：证明"配对后手机能对话"，而不只是握手能过
  await page.waitForFunction(() => {
    const prompt = document.querySelector('[data-testid="pi-prompt"]');
    return prompt && !prompt.disabled;
  });
  await setReactValue(page, '[data-testid="pi-prompt"]', PROMPT_TEXT);
  await page.click('[data-testid="pi-send"]');
  await page.waitForFunction(
    () => {
      const node = document.querySelector('.msg.assistant .md');
      return node && (node.textContent || '').length > 10;
    },
    { timeout: 30000 },
  );
  await page.waitForFunction(() => !document.querySelector('[data-testid="pi-stop"]'), { timeout: 40000 });
  await sleep(400);
  result.assistantText = ((await page.$eval('.msg.assistant .md', (node) => node.textContent || '')) || '').trim();
  result.assistantTextLength = result.assistantText.length;
  result.turnEnded = true;
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-3-chat.png`) });
  result.sessionsVisible = await page.evaluate(() => Boolean(document.querySelector('[data-testid="pi-files"]')));
  await page.click('[data-testid="pi-sessions"]');
  await page.waitForSelector('[data-testid="pi-new-session"]', { timeout: 10000 });
  result.sessionDrawer = true;
  result.sessionItems = await page.$$eval('.drawer .session', (nodes) => nodes.length);
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-4-sessions.png`) });
  await page.click('.drawer .drawer-head .btn.ghost.small');
  await page.waitForFunction(() => !document.querySelector('.drawer'));
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-2-paired.png`) });

  const devices = await getJson(port, token, '/api/devices');
  result.devices = (devices.items || []).map((item) => ({ deviceId: item.deviceId, kind: item.kind, name: item.name }));

  // 配对换来的 device token 必须在 WS 认证上与 HTTP 认证同口径：能建 WS 握手。
  // 三个探针分别覆盖 device token / 静态 token / 伪造 token，避免"恰巧连上"的误判。
  result.wsAuth = {
    deviceToken: await wsHandshake(port, result.deviceToken),
    staticToken: await wsHandshake(port, token),
    badToken: await wsHandshake(port, 'not-a-real-token'),
  };
  // 先关页面再停服务：否则页面重连循环会把"服务已停"记成 WS 握手失败，污染控制台结论
  await page.close().catch(() => {});
  await stopChild(child);

  result.console = snapshot(consoleLines);
  result.httpFailures = snapshot(failures);
  return { result, child, page, baseDir, projectId };
}

/** 只读场景：设备 token 来自配对（同一 baseDir 重启为 --readonly），验证只读横幅与输入禁用。 */
async function scenarioReadonly(browser, { baseDir, deviceToken, artifactPrefix }) {
  const port = 8792;
  const { child } = await launchPicore({ baseDir, readonly: true, port });
  const previewUrl = await launchPreview(port, 4175);
  const { page, consoleLines, failures } = await openPage(browser, previewUrl);
  const result = { scenario: 'readonly', previewUrl, picorePort: port };

  // readonly 且未带 token 的 HTTP 访问：PiCore 只放行本机静态身份，项目清单为空（未登记）
  const anon = await getJson(port, '', '/api/projects').catch((error) => ({ error: String(error) }));
  result.projectsWithoutToken = anon;

  await page.waitForSelector('[data-testid="pi-token"]');
  // readonly 实例复用上面配对过的 base dir：state.json 里的设备 token 仍然有效，这符合真实「Mac 上改只读重启」的形态
  await setReactValue(page, '[data-testid="pi-token"]', deviceToken);
  await page.click('[data-testid="pi-connect"]');
  await waitForConnected(page);
  await page.waitForSelector('[data-testid="pi-readonly-banner"]', { timeout: 15000 });
  result.readonlyBanner = (await page.$eval('[data-testid="pi-readonly-banner"]', (node) => node.textContent || '')).trim();
  result.composerDisabled = await page.$eval('[data-testid="pi-prompt"]', (node) => node.disabled);
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-readonly.png`) });
  // 先关页面再停服务：否则页面心跳会把"服务已停"记成 WebSocket 握手失败，污染控制台结论
  await page.close().catch(() => {});
  await stopChild(child);
  result.console = snapshot(consoleLines);
  result.httpFailures = snapshot(failures);
  return result;
}

/**
 * 断线重连场景：流式进行中冻结 PiCore 进程（模拟链路中断 / 服务无响应），
 * 客户端在静默超时后主动断开并按指数退避重连；恢复后以 hello.lastSeq 触发 stream.resend 补发缺口。
 * 断言：断线期间状态不再是 connected、横幅提示按 lastSeq 补发、重连后正文前缀连续且更长、turn 正常收尾。
 */
async function scenarioReconnect(browser, { baseDir, projectDir, artifactPrefix }) {
  const port = 8790;
  const { token, child } = await launchPicore({
    baseDir,
    readonly: false,
    port,
    extraEnv: {
      FAKE_PI_DELTA_COUNT: '200',
      FAKE_PI_DELTA_DELAY: '0.4',
      FAKE_PI_NO_UI: '1',
    },
  });
  const project = await postJson(port, token, '/api/projects', { path: projectDir });
  const projectId = project.project?.projectId;
  const previewUrl = await launchPreview(port, 4176);
  const { page, consoleLines, failures } = await openPage(browser, previewUrl);
  // 抓 WS 帧，用来核对补发的 seq 与正文是否重复
  const wsFrames = [];
  const cdp = await page.createCDPSession();
  await cdp.send('Network.enable');
  const wsSent = [];
  cdp.on('Network.webSocketFrameReceived', (event) => {
    const payload = event.response?.payloadData || '';
    if (payload.includes('stream.')) wsFrames.push(payload);
  });
  cdp.on('Network.webSocketFrameSent', (event) => {
    const payload = event.response?.payloadData || '';
    if (payload.includes('hello') || payload.includes('"prompt"')) wsSent.push(payload);
  });
  const result = { scenario: 'reconnect+resend', previewUrl, picorePort: port, projectId };

  await page.waitForSelector('[data-testid="pi-token"]');
  await setReactValue(page, '[data-testid="pi-token"]', token);
  await page.click('[data-testid="pi-connect"]');
  await waitForConnected(page);
  result.connected = true;

  await page.waitForFunction(() => {
    const prompt = document.querySelector('[data-testid="pi-prompt"]');
    return prompt && !prompt.disabled;
  });
  await setReactValue(page, '[data-testid="pi-prompt"]', PROMPT_TEXT);
  await page.click('[data-testid="pi-send"]');

  await page.waitForFunction(
    () => {
      const node = document.querySelector('.msg.assistant .md');
      return node && (node.textContent || '').length > 30;
    },
    { timeout: 30000 },
  );
  const midText = await page.$eval('.msg.assistant .md', (node) => node.textContent || '');
  result.midLength = midText.length;
  result.midPreview = midText.slice(0, 40);

  // 冻结服务端：TCP 仍在但不再有任何帧，触发客户端 40s 静默看门狗
  process.kill(child.pid, 'SIGSTOP');
  result.serverFrozen = true;
  const frozenAt = Date.now();
  await page.waitForFunction(
    () => {
      const dot = document.querySelector('[data-testid="pi-status"]');
      return dot && dot.getAttribute('data-status') !== 'connected';
    },
    { timeout: 70000 },
  );
  result.silenceTimeoutSeconds = Math.round((Date.now() - frozenAt) / 1000);
  result.statusOnDrop = await page.$eval('[data-testid="pi-status"]', (node) => node.getAttribute('data-status'));
  result.reconnectBanner = (await page.$eval('.banner.warn', (node) => node.textContent || '').catch(() => '')).trim();
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-1-offline.png`) });

  process.kill(child.pid, 'SIGCONT');
  result.serverResumed = true;
  await waitForConnected(page, 60000);
  result.reconnected = true;

  await page.waitForFunction(() => !document.querySelector('[data-testid="pi-stop"]'), { timeout: 90000 });
  await sleep(600);
  const finalText = await page.$eval('.msg.assistant .md', (node) => node.textContent || '');
  result.finalLength = finalText.length;
  result.prefixKept = finalText.startsWith(midText.slice(0, Math.max(0, midText.length - 10)));
  // 严格前缀：重连补发必须"接上"而不是"重放"，断线前已渲染的正文一个字都不能丢、也不能重复
  result.prefixExact = midText.length > 0 && finalText.startsWith(midText);
  result.grewAfterResume = finalText.length > midText.length;
  result.tailPreview = finalText.slice(-40);
  result.assistantCount = await page.$$eval('.msg.assistant', (nodes) => nodes.length);
  result.debugEntries = await page.evaluate(() => (window.pimac ? window.pimac.entries() : null));
  result.assistantSnippets = await page.$$eval('.msg.assistant', (nodes) =>
    nodes.map((node) => ({
      len: (node.textContent || '').length,
      text: (node.textContent || '').slice(0, 60),
      toolRows: node.querySelectorAll('.tool-head').length,
    })),
  );
  await page.screenshot({ path: path.join(OUT, `${artifactPrefix}-2-resumed.png`) });

  const seqs = wsFrames
    .map((payload) => {
      try {
        return JSON.parse(payload);
      } catch {
        return null;
      }
    })
    .filter(Boolean);
  result.streamFrames = {
    delta: seqs.filter((frame) => frame.type === 'stream.delta').map((frame) => ({ seq: frame.seq, text: frame.text })),
    resend: seqs
      .filter((frame) => frame.type === 'stream.resend')
      .map((frame) => ({ fromSeq: frame.fromSeq, seqs: (frame.deltas || []).map((item) => item.seq), texts: (frame.deltas || []).map((item) => item.text) })),
  };
  // 去重核对：把同一 messageId 的所有帧按 seq 合并（同 seq 覆盖写，与客户端台账同语义），
  // 合并后的长度必须等于页面实际渲染的正文长度；否则说明补发与已到片段被重复拼接。
  const bySeq = new Map();
  for (const frame of seqs) {
    if (frame.type === 'stream.delta' && frame.kind !== 'text') continue;
    if (frame.type === 'stream.delta') bySeq.set(frame.seq, frame.text);
  }
  for (const frame of seqs.filter((item) => item.type === 'stream.resend')) {
    for (const delta of frame.deltas || []) {
      if ((delta.kind ?? 'text') !== 'text') continue;
      bySeq.set(delta.seq, delta.text);
    }
  }
  const orderedSeqs = [...bySeq.keys()].sort((a, b) => a - b);
  const dedupedText = orderedSeqs.map((seq) => bySeq.get(seq)).join('');
  const seen = new Set();
  const duplicateSeqs = [];
  for (const frame of seqs) {
    const incoming = frame.type === 'stream.delta' ? [frame.seq] : (frame.deltas || []).map((item) => item.seq);
    for (const seq of incoming) {
      if (seen.has(seq)) duplicateSeqs.push(seq);
      seen.add(seq);
    }
  }
  result.dedupe = {
    uniqueSeqCount: orderedSeqs.length,
    firstSeq: orderedSeqs[0] ?? 0,
    lastSeq: orderedSeqs[orderedSeqs.length - 1] ?? 0,
    missingSeqs: orderedSeqs.length ? Array.from({ length: orderedSeqs[orderedSeqs.length - 1] }, (_, i) => i + 1).filter((seq) => !bySeq.has(seq)) : [],
    duplicateSeqs,
    dedupedLength: dedupedText.length,
    renderedLength: finalText.length,
    matchesRendered: dedupedText.length === finalText.length && dedupedText === finalText,
  };
  result.helloSent = wsSent;
  result.console = snapshot(consoleLines);
  result.httpFailures = snapshot(failures);
  await page.close().catch(() => {});
  await stopChild(child);
  return { result, child, page };
}

async function main() {
  await mkdir(OUT, { recursive: true });
  const projectDir = path.join(WORK, 'project');
  await mkdir(projectDir, { recursive: true });
  await writeFile(path.join(projectDir, 'README.md'), '# e2e 项目\n\n用于 PiMac PWA 冒烟。\n', 'utf8');
  await writeFile(path.join(projectDir, 'notes.txt'), '第一行\n第二行\n', 'utf8');
  const git = (...gitArgs) =>
    execFileSync('git', ['-c', 'user.name=pimac-e2e', '-c', 'user.email=e2e@example.com', ...gitArgs], {
      cwd: projectDir,
      stdio: 'pipe',
    });
  if (!existsSync(path.join(projectDir, '.git'))) {
    git('init', '-q');
    git('add', '-A');
    git('commit', '-q', '-m', 'init');
  } else {
    // work 目录复用上次的 fixture 时没有新内容可提交，先还原工作区，保证只造出一处未提交改动
    git('checkout', '--', '.');
  }
  // 制造一处未提交改动，供 Diff 只读浏览验证
  await writeFile(path.join(projectDir, 'notes.txt'), '第一行\n第二行（已修改）\n第三行\n', 'utf8');

  const browser = await puppeteer.launch({
    executablePath: CHROME,
    headless: true,
    args: ['--no-sandbox', '--disable-dev-shm-usage', '--disable-gpu'],
  });

  const report = { startedAt: new Date().toISOString(), work: WORK, out: OUT, scenarios: [] };
  report.build = await buildDist();
  try {
    if (want('rw')) report.scenarios.push(
      await scenarioTokenAndPrompt(browser, {
        baseDir: path.join(WORK, 'base-rw'),
        projectDir,
        artifactPrefix: 'rw',
      }),
    );
    const paired = want('pair') ? await scenarioPair(browser, {
      baseDir: path.join(WORK, 'base-pair'),
      projectDir,
      artifactPrefix: 'pair',
    }) : { result: null, child: null, baseDir: path.join(WORK, 'base-pair'), deviceToken: '' };
    if (paired.result) report.scenarios.push(paired.result);

    if (want('readonly')) { const readonly = await scenarioReadonly(browser, {
      baseDir: paired.baseDir,
      deviceToken: paired.result.deviceToken,
      artifactPrefix: 'ro',
    });
    report.scenarios.push(readonly); }

    if (want('reconnect')) { const reconnect = await scenarioReconnect(browser, {
      baseDir: path.join(WORK, 'base-conn'),
      projectDir,
      artifactPrefix: 'reconnect',
    });
    report.scenarios.push(reconnect.result); }
  } finally {
    await browser.close();
    for (const child of children) {
      try {
        child.kill('SIGTERM');
      } catch {
        /* 忽略 */
      }
    }
    await sleep(400);
  }

  // 三个缺陷的验收断言集中在这里，避免"看 JSON 自己判断"
  const byName = Object.fromEntries(report.scenarios.map((item) => [item.scenario, item]));
  const pair = byName.pair;
  const reconnect = byName['reconnect+resend'];
  report.assertions = {
    pairDeviceTokenWsAccepted: Boolean(pair?.wsAuth?.deviceToken?.ok && pair?.wsAuth?.deviceToken?.type === 'hello.ack'),
    pairStaticTokenWsAccepted: Boolean(pair?.wsAuth?.staticToken?.ok && pair?.wsAuth?.staticToken?.type === 'hello.ack'),
    pairBadTokenRejected: Boolean(!pair?.wsAuth?.badToken?.ok && pair?.wsAuth?.badToken?.code === 'AUTH_BAD_TOKEN'),
    pairConsoleHasNoWsError: Boolean(
      pair && !(pair.console || []).some((line) => /WebSocket|handshake response|api\/ws/i.test(line)),
    ),
    pairConnected: pair?.connected === 'connected',
    // 配对换来的 token 必须就是 localStorage 里那条，且用它真的跑完一轮对话
    pairTokenStoredIsDeviceToken: Boolean(pair?.storedTokenMatchesDeviceToken && pair?.storedTokenLength > 0),
    pairChatReplied: Boolean(pair?.turnEnded && (pair?.assistantTextLength || 0) > 10),
    reconnectNoDuplicateSeq: Boolean(reconnect && reconnect.dedupe?.duplicateSeqs?.length === 0),
    reconnectNoMissingSeq: Boolean(reconnect && reconnect.dedupe?.missingSeqs?.length === 0),
    reconnectRenderedMatchesDeduped: Boolean(reconnect?.dedupe?.matchesRendered),
    reconnectPrefixKept: Boolean(reconnect?.prefixKept),
    // 断线前已渲染正文必须是最终正文的严格前缀：丢了前缀 / 重复拼接都会让此断言失败
    reconnectPrefixExact: Boolean(reconnect?.prefixExact),
    // 整段对话只能有一条 assistant 消息，重复投递会把补发内容堆成第二条
    reconnectAssistantSingle: Boolean(reconnect && reconnect.assistantCount === 1),
    // 正文长度必须等于按 seq 去重后的拼接长度：补发只补缺口，同 seq 幂等覆盖
    reconnectLengthEqualsDeduped: Boolean(
      reconnect && reconnect.finalLength === reconnect.dedupe?.dedupedLength,
    ),
  };
  report.finishedAt = new Date().toISOString();
  const reportPath = path.join(OUT, 'e2e-report.json');
  await writeFile(reportPath, `${JSON.stringify(report, null, 2)}\n`, 'utf8');
  log(`\n报告：${reportPath}`);
  for (const scenario of report.scenarios) {
    log(`\n=== ${scenario.scenario} ===`);
    log(JSON.stringify(scenario, null, 2));
  }
}

main().catch((error) => {
  console.error(error);
  for (const child of children) {
    try {
      child.kill('SIGTERM');
    } catch {
      /* 忽略 */
    }
  }
  process.exit(1);
});
