/**
 * 收件箱与 runtime 重启（手机端入口）的契约测试。
 *
 * 只测 http 层的整形与请求形态：这两个接口是「跨会话告警 + 一键救活」的
 * 唯一入口，字段名或兜底写错就会让手机端永远看不到崩溃，或者点不动按钮。
 */
import { afterEach, describe, expect, it, vi } from 'vitest';
import { restartRuntime, fetchInbox } from '../src/lib/http';
import type { Connection } from '../src/lib/connection';

const connection: Connection = { baseUrl: 'http://127.0.0.1:8787', token: 't0', deviceName: 'phone' };

function mockFetch(payload: unknown, status = 200): ReturnType<typeof vi.fn> {
  const fn = vi.fn(async () => new Response(JSON.stringify(payload), {
    status,
    headers: { 'Content-Type': 'application/json' },
  }));
  vi.stubGlobal('fetch', fn);
  return fn;
}

afterEach(() => vi.unstubAllGlobals());

describe('fetchInbox', () => {
  it('完整载荷原样透传，count 与 counts 对得上', async () => {
    mockFetch({
      count: 2,
      counts: { permissions: 1, crashed: 1, busy: 0 },
      permissions: [{ permissionId: 'p1' }],
      crashed: [{ projectId: 'proj-a', name: 'A', state: 'crashed' }],
      busy: [],
    });
    const inbox = await fetchInbox(connection);
    expect(inbox.count).toBe(2);
    expect(inbox.counts.crashed).toBe(1);
    expect(inbox.crashed[0].projectId).toBe('proj-a');
  });

  it('旧服务端缺字段时兜底成空，不抛错也不造出待处理项', async () => {
    mockFetch({});
    const inbox = await fetchInbox(connection);
    expect(inbox.count).toBe(0);
    expect(inbox.counts).toEqual({ permissions: 0, crashed: 0, busy: 0 });
    expect(inbox.crashed).toEqual([]);
    expect(inbox.permissions).toEqual([]);
  });

  it('打的是 /api/inbox 且带 Bearer token', async () => {
    const spy = mockFetch({ count: 0 });
    await fetchInbox(connection);
    const [url, init] = spy.mock.calls[0] as [string, RequestInit];
    expect(url).toBe('http://127.0.0.1:8787/api/inbox');
    expect((init.headers as Record<string, string>).Authorization).toBe('Bearer t0');
  });
});

describe('restartRuntime', () => {
  it('POST /api/runtimes/restart 并只带 projectId', async () => {
    const spy = mockFetch({ projectId: 'proj-a', state: 'ready' });
    const runtime = await restartRuntime(connection, 'proj-a');
    expect(runtime.state).toBe('ready');
    const [url, init] = spy.mock.calls[0] as [string, RequestInit];
    expect(url).toBe('http://127.0.0.1:8787/api/runtimes/restart');
    expect(init.method).toBe('POST');
    expect(JSON.parse(String(init.body))).toEqual({ projectId: 'proj-a' });
  });

  it('服务端忙时把 AGENT_BUSY 抛成 ApiError，便于界面提示而不是静默', async () => {
    mockFetch({ error: { code: 'AGENT_BUSY', message: 'runtime 正在执行中' } }, 409);
    await expect(restartRuntime(connection, 'proj-a')).rejects.toMatchObject({
      name: 'ApiError',
      code: 'AGENT_BUSY',
      status: 409,
    });
  });
});
