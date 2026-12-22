/**
 * 服务端帧处理测试（model.ts 的 handleFrame / handleEvent 分支）。
 *
 * 单独一层的理由：帧分支决定「别的设备改了东西，我这台会不会同步」，
 * `App.shell.test.tsx` 只喂 hello.ack 一帧，覆盖不到 checkpoint.* 与错误帧；
 * 删了广播订阅、漏了项目过滤，都不会有别的用例变红。
 *
 * 断言口径：只验「该不该打刷新请求」「toast 有没有出现」「流式状态收没收尾」。
 */
import { afterEach, describe, expect, it, vi } from 'vitest';
import { AppModel } from '../src/state/model';
import type { Connection } from '../src/lib/connection';

const connection: Connection = { baseUrl: 'http://127.0.0.1:8787', token: 't0', deviceName: 'phone' };

function json(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), { status, headers: { 'Content-Type': 'application/json' } });
}

interface Call {
  url: string;
  method: string;
}

function stubFetch(handler?: (url: string, method: string) => Response): Call[] {
  const calls: Call[] = [];
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: unknown, init?: RequestInit) => {
      const url = String(input);
      const method = init?.method ?? 'GET';
      calls.push({ url, method });
      if (handler) return handler(url, method);
      if (url.includes('/api/projects')) {
        return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      }
      return json({});
    }),
  );
  return calls;
}

/** 建一个已握手、已选中 proj-a 的 model（不走真 WebSocket）。 */
async function bootModel(handler?: (url: string, method: string) => Response): Promise<{ model: AppModel; calls: Call[] }> {
  const calls = stubFetch(handler);
  const model = new AppModel();
  model.connect(connection);
  model.ingestFrame({ type: 'hello.ack', mode: 'writable', serverVersion: '0.4.3', sessionId: 's-1' } as never);
  await vi.waitFor(() => expect(model.getSnapshot().activeProjectId).toBe('proj-a'));
  return { model, calls };
}

function countOf(calls: Call[], fragment: string): number {
  return calls.filter((call) => call.url.includes(fragment)).length;
}

afterEach(() => {
  vi.unstubAllGlobals();
  localStorage.clear();
});

// ---- 检查点跨端同步 ---------------------------------------------------

describe('检查点广播', () => {
  it('created 事件触发一次检查点刷新', async () => {
    const { model, calls } = await bootModel();
    const before = countOf(calls, '/api/checkpoints');

    model.ingestFrame({
      type: 'event',
      projectId: 'proj-a',
      event: 'checkpoint.created',
      payload: { checkpointId: 'cp-1' },
    } as never);

    await vi.waitFor(() => expect(countOf(calls, '/api/checkpoints')).toBe(before + 1));
  });

  it('deleted 事件触发检查点刷新（否则另一台留着点开即 404 的幽灵条目）', async () => {
    const { model, calls } = await bootModel();
    const before = countOf(calls, '/api/checkpoints');

    model.ingestFrame({
      type: 'event',
      projectId: 'proj-a',
      event: 'checkpoint.deleted',
      payload: { checkpointId: 'cp-1' },
    } as never);

    await vi.waitFor(() => expect(countOf(calls, '/api/checkpoints')).toBe(before + 1));
  });

  it('restored 事件同时刷新改动列表与检查点，并提示工作树已被改写', async () => {
    const { model, calls } = await bootModel();
    const changes = countOf(calls, '/api/git/changes');
    const checkpoints = countOf(calls, '/api/checkpoints');

    model.ingestFrame({
      type: 'event',
      projectId: 'proj-a',
      event: 'checkpoint.restored',
      payload: { checkpointId: 'cp-1', commit: 'abc123', removed: 0 },
    } as never);

    await vi.waitFor(() => expect(countOf(calls, '/api/git/changes')).toBe(changes + 1));
    expect(countOf(calls, '/api/checkpoints')).toBe(checkpoints + 1);
    // toast 在两个请求都落地后才 patch，必须等状态而不是等请求数
    await vi.waitFor(() => expect(model.getSnapshot().toast?.text ?? '').toContain('回退'));
  });

  it('plan.violation 事件报出被改的文件并刷新改动列表', async () => {
    // Plan 模式只是 prompt 前缀，模型仍可能照改工作树；服务端事后做差集校验，
    // 客户端必须把这层「嘴上答应、手上照改」如实展示出来。
    const { model, calls } = await bootModel();
    const changes = countOf(calls, '/api/git/changes');

    model.ingestFrame({
      type: 'event',
      projectId: 'proj-a',
      turnId: 't-9',
      event: 'plan.violation',
      payload: { count: 2, paths: ['src/a.ts', 'src/b.ts'] },
    } as never);

    await vi.waitFor(() => expect(countOf(calls, '/api/git/changes')).toBe(changes + 1));
    const toast = model.getSnapshot().toast;
    expect(toast?.kind).toBe('error');
    expect(toast?.text ?? '').toContain('计划模式');
    expect(toast?.text ?? '').toContain('src/a.ts');
  });

  it('plan.violation 只给数量时也要有可读文案', async () => {
    const { model } = await bootModel();

    model.ingestFrame({
      type: 'event',
      projectId: 'proj-a',
      turnId: 't-10',
      event: 'plan.violation',
      payload: { count: 4 },
    } as never);

    await vi.waitFor(() => expect(model.getSnapshot().toast?.text ?? '').toContain('4 个文件'));
  });

  it('别的项目的事件一律忽略，不打断当前项目的视图', async () => {
    const { model, calls } = await bootModel();
    const before = countOf(calls, '/api/checkpoints');

    model.ingestFrame({
      type: 'event',
      projectId: 'proj-b',
      event: 'checkpoint.deleted',
      payload: { checkpointId: 'cp-x' },
    } as never);

    await new Promise((resolve) => setTimeout(resolve, 30));
    expect(countOf(calls, '/api/checkpoints')).toBe(before);
    expect(model.getSnapshot().toast).toBeNull();
  });
});

// ---- 流式收尾与错误帧 -------------------------------------------------

describe('流式与错误', () => {
  it('stream.delta 累积正文，turn.ended(done) 收尾并清掉流式标记', async () => {
    const { model } = await bootModel();

    model.ingestFrame({ type: 'turn.started', projectId: 'proj-a', turnId: 't-1' } as never);
    model.ingestFrame({
      type: 'stream.delta',
      projectId: 'proj-a',
      turnId: 't-1',
      messageId: 'm-1',
      seq: 1,
      kind: 'text',
      text: '你好',
    } as never);
    model.ingestFrame({
      type: 'stream.delta',
      projectId: 'proj-a',
      turnId: 't-1',
      messageId: 'm-1',
      seq: 2,
      kind: 'text',
      text: '，老板',
    } as never);

    const streamed = model.getSnapshot().entries.find((entry) => entry.role === 'assistant');
    expect(streamed?.text).toBe('你好，老板');
    expect(model.getSnapshot().streamingTurnId).toBe('t-1');

    model.ingestFrame({ type: 'turn.ended', projectId: 'proj-a', turnId: 't-1', status: 'done' } as never);

    expect(model.getSnapshot().streamingTurnId).toBeNull();
    expect(model.getSnapshot().sending).toBe(false);
    expect(model.getSnapshot().entries.find((entry) => entry.role === 'assistant')?.streaming).toBe(false);
  });

  it('turn.ended(error) 弹出错误 toast 并允许重试', async () => {
    const { model } = await bootModel();
    model.ingestFrame({ type: 'turn.started', projectId: 'proj-a', turnId: 't-2' } as never);

    model.ingestFrame({
      type: 'turn.ended',
      projectId: 'proj-a',
      turnId: 't-2',
      status: 'error',
      error: { message: 'pi 崩了', code: 'PI_EXIT' },
    } as never);

    expect(model.getSnapshot().toast).toMatchObject({ kind: 'error' });
    expect(model.getSnapshot().toast?.text).toContain('pi 崩了');
    expect(model.getSnapshot().sending).toBe(false);
  });

  it('error 帧把错误码一并显示，并结束「发送中」', async () => {
    const { model } = await bootModel();

    model.ingestFrame({
      type: 'error',
      error: { message: '只读模式', code: 'READONLY' },
    } as never);

    expect(model.getSnapshot().toast?.text).toContain('只读模式');
    expect(model.getSnapshot().toast?.text).toContain('READONLY');
    expect(model.getSnapshot().sending).toBe(false);
  });

  it('session.state 回填真值后清掉乐观更新，不再回滚 planMode', async () => {
    const { model } = await bootModel();
    expect(model.getSnapshot().planMode).toBe(false);

    model.ingestFrame({ type: 'session.state', planMode: true } as never);

    expect(model.getSnapshot().planMode).toBe(true);
    expect(model.getSnapshot().sessionState?.planMode).toBe(true);
  });
});
