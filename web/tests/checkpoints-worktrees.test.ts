/**
 * 检查点回退与并行工作树（手机端补齐）的契约测试。
 *
 * 这两块是验收报告 GAP-3 的剩余缺口：桌面端能回退到任一检查点、能开并行
 * worktree，Web 端此前完全没有入口。这里锁三件事：
 * - 请求形态（路径、body 里的 ``force`` / ``path`` 语义）；
 * - 409 ``GIT_WORKTREE_DIRTY`` 必须落成「待确认覆盖」，不能直接当失败吞掉；
 * - 确认覆盖后重发时必须带 ``force=true``，否则用户点了也白点。
 */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { AppModel, describeRestoreConflict } from '../src/state/model';
import {
  ApiError,
  fetchCheckpoints,
  fetchWorktreeAdd,
  fetchWorktreeRemove,
  fetchWorktrees,
  restoreCheckpoint,
} from '../src/lib/http';
import type { Connection } from '../src/lib/connection';
import type { ServerFrame } from '../src/protocol';

const connection: Connection = { baseUrl: 'http://127.0.0.1:8787', token: 't0', deviceName: 'phone' };

function json(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), { status, headers: { 'Content-Type': 'application/json' } });
}

function stubFetch(handler: (url: string, init?: RequestInit) => Response): ReturnType<typeof vi.fn> {
  const fn = vi.fn(async (input: unknown, init?: RequestInit) => handler(String(input), init));
  vi.stubGlobal('fetch', fn);
  return fn;
}

function bodyOf(spy: ReturnType<typeof vi.fn>, index: number): Record<string, unknown> {
  const init = spy.mock.calls[index]?.[1] as RequestInit | undefined;
  return JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown>;
}

function urlOf(spy: ReturnType<typeof vi.fn>, index: number): string {
  return String(spy.mock.calls[index]?.[0]);
}

afterEach(() => vi.unstubAllGlobals());

// ---- http 层 -----------------------------------------------------------

describe('检查点 http 契约', () => {
  it('fetchCheckpoints 走 GET /api/checkpoints 并透传 projectId', async () => {
    const spy = stubFetch(() => json({ projectId: 'proj-a', checkpoints: [{ checkpointId: 'ck-1', commit: 'abc1234', createdAt: 1, label: '写文档' }] }));
    const list = await fetchCheckpoints(connection, 'proj-a');
    expect(urlOf(spy, 0)).toBe('http://127.0.0.1:8787/api/checkpoints?projectId=proj-a');
    expect(list).toHaveLength(1);
    expect(list[0].label).toBe('写文档');
  });

  it('fetchCheckpoints 服务端缺 checkpoints 字段时兜底成空数组', async () => {
    stubFetch(() => json({ projectId: 'proj-a' }));
    await expect(fetchCheckpoints(connection, 'proj-a')).resolves.toEqual([]);
  });

  it('restoreCheckpoint 默认带 force=false，强制覆盖时带 true', async () => {
    const spy = stubFetch(() => json({ projectId: 'proj-a', checkpointId: 'ck-1' }));
    await restoreCheckpoint(connection, 'proj-a', 'ck-1');
    await restoreCheckpoint(connection, 'proj-a', 'ck-1', true);
    expect(urlOf(spy, 0)).toBe('http://127.0.0.1:8787/api/checkpoints/restore');
    expect(bodyOf(spy, 0)).toEqual({ projectId: 'proj-a', checkpointId: 'ck-1', force: false });
    expect(bodyOf(spy, 1).force).toBe(true);
  });

  it('409 GIT_WORKTREE_DIRTY 抛出带 code/status/details 的 ApiError', async () => {
    stubFetch(() =>
      json(
        { error: { code: 'GIT_WORKTREE_DIRTY', message: '工作区有未提交改动。', details: { checkpointId: 'ck-1', count: 1, paths: ['a.ts'] } } },
        409,
      ),
    );
    const error = await restoreCheckpoint(connection, 'proj-a', 'ck-1').catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(ApiError);
    expect((error as ApiError).code).toBe('GIT_WORKTREE_DIRTY');
    expect((error as ApiError).status).toBe(409);
    expect((error as ApiError).details).toEqual({ checkpointId: 'ck-1', count: 1, paths: ['a.ts'] });
  });
});

describe('并行工作树 http 契约', () => {
  it('fetchWorktrees 走 GET /api/git/worktrees', async () => {
    const spy = stubFetch(() => json({ projectId: 'proj-a', worktrees: [{ path: '/tmp/a', branch: 'refs/heads/main' }] }));
    const list = await fetchWorktrees(connection, 'proj-a');
    expect(urlOf(spy, 0)).toBe('http://127.0.0.1:8787/api/git/worktrees?projectId=proj-a');
    expect(list[0].path).toBe('/tmp/a');
  });

  it('fetchWorktreeAdd 空路径归一成 null，不留空串给服务端', async () => {
    const spy = stubFetch(() => json({ projectId: 'proj-a', path: '/tmp/a-feat', branch: 'feat' }));
    await fetchWorktreeAdd(connection, 'proj-a', 'feat', '   ');
    await fetchWorktreeAdd(connection, 'proj-a', 'feat', ' /tmp/a-feat ');
    expect(bodyOf(spy, 0)).toEqual({ projectId: 'proj-a', branch: 'feat', path: null });
    expect(bodyOf(spy, 1).path).toBe('/tmp/a-feat');
  });

  it('fetchWorktreeRemove 打 /api/git/worktrees/remove 并带路径', async () => {
    const spy = stubFetch(() => json({ projectId: 'proj-a', removed: true }));
    await fetchWorktreeRemove(connection, 'proj-a', '/tmp/a-feat');
    expect(urlOf(spy, 0)).toBe('http://127.0.0.1:8787/api/git/worktrees/remove');
    expect(bodyOf(spy, 0)).toEqual({ projectId: 'proj-a', path: '/tmp/a-feat' });
  });
});

// ---- 冲突归一化 --------------------------------------------------------

describe('describeRestoreConflict', () => {
  it('details 完整时原样采用', () => {
    expect(describeRestoreConflict('ck-1', { checkpointId: 'ck-9', count: 2, paths: ['a.ts', 'b.ts'] })).toEqual({
      checkpointId: 'ck-9',
      commit: undefined,
      count: 2,
      paths: ['a.ts', 'b.ts'],
    });
  });

  it('details 缺字段时用入参补 checkpointId、用 paths 长度补 count', () => {
    expect(describeRestoreConflict('ck-1', { paths: ['a.ts'] })).toEqual({
      checkpointId: 'ck-1',
      commit: undefined,
      count: 1,
      paths: ['a.ts'],
    });
  });

  it('details 完全缺失时也给得出空冲突，不抛错', () => {
    expect(describeRestoreConflict('ck-1', null)).toEqual({ checkpointId: 'ck-1', commit: undefined, count: 0, paths: [] });
  });
});

// ---- model 层：409 → 待确认 → force 重试 --------------------------------

interface Recorder {
  restoreBodies: Record<string, unknown>[];
  urls: string[];
}

/**
 * 起一个已连接、已选中 proj-a 的模型。
 *
 * ``restoreResponses`` 按调用顺序消费：先 409 再 200，模拟「先被挡住 → 确认后成功」。
 */
async function bootModel(restoreResponses: Response[]): Promise<{ model: AppModel; recorder: Recorder }> {
  const recorder: Recorder = { restoreBodies: [], urls: [] };
  let restoreCalls = 0;
  stubFetch((url, init) => {
    recorder.urls.push(url);
    if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
    if (url.includes('/api/checkpoints/restore')) {
      recorder.restoreBodies.push(JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown>);
      const response = restoreResponses[restoreCalls] ?? json({ projectId: 'proj-a' });
      restoreCalls += 1;
      return response;
    }
    if (url.includes('/api/checkpoints')) return json({ projectId: 'proj-a', checkpoints: [{ checkpointId: 'ck-1', commit: 'abc1234', createdAt: 1 }] });
    if (url.includes('/api/git/worktrees')) return json({ projectId: 'proj-a', worktrees: [{ path: '/tmp/a', branch: 'refs/heads/main' }] });
    if (url.includes('/api/git/changes')) return json({ files: [] });
    return json({});
  });

  const model = new AppModel();
  model.connect(connection);
  model.ingestFrame({ type: 'hello.ack', mode: 'writable', serverVersion: '0.4.3', sessionId: 's-1' } as unknown as ServerFrame);
  await vi.waitFor(() => expect(model.getSnapshot().activeProjectId).toBe('proj-a'));
  return { model, recorder };
}

describe('检查点回退冲突（model 层）', () => {
  beforeEach(() => {
    // 回退成功后 model 会刷新 checkpoints / changes，这里统一给空响应兜住即可
  });

  it('409 落成待确认冲突，不当失败弹掉', async () => {
    const { model } = await bootModel([
      json(
        { error: { code: 'GIT_WORKTREE_DIRTY', message: '工作区有未提交改动。', details: { checkpointId: 'ck-1', count: 2, paths: ['a.ts', 'b.ts'] } } },
        409,
      ),
    ]);
    await model.restoreToCheckpoint('ck-1');
    const conflict = model.getSnapshot().restoreConflict;
    expect(conflict?.count).toBe(2);
    expect(conflict?.paths).toEqual(['a.ts', 'b.ts']);
    // 待确认状态下不该提示「已恢复」
    expect(model.getSnapshot().toast?.text ?? '').not.toContain('已恢复');
  });

  it('确认覆盖后带 force=true 重发并清空冲突', async () => {
    const { model, recorder } = await bootModel([
      json(
        { error: { code: 'GIT_WORKTREE_DIRTY', message: '工作区有未提交改动。', details: { checkpointId: 'ck-1', count: 1, paths: ['a.ts'] } } },
        409,
      ),
      json({ projectId: 'proj-a', checkpointId: 'ck-1', commit: 'abc1234', removed: 1 }),
    ]);
    await model.restoreToCheckpoint('ck-1');
    expect(model.getSnapshot().restoreConflict).not.toBeNull();

    const ok = await model.confirmRestoreOverwrite();
    expect(ok).toBe(true);
    expect(recorder.restoreBodies[1]).toEqual({ projectId: 'proj-a', checkpointId: 'ck-1', force: true });
    expect(model.getSnapshot().restoreConflict).toBeNull();
  });

  it('取消冲突只清状态，不再发请求', async () => {
    const { model, recorder } = await bootModel([
      json(
        { error: { code: 'GIT_WORKTREE_DIRTY', message: '工作区有未提交改动。', details: { checkpointId: 'ck-1', count: 1, paths: ['a.ts'] } } },
        409,
      ),
    ]);
    await model.restoreToCheckpoint('ck-1');
    model.dismissRestoreConflict();
    expect(model.getSnapshot().restoreConflict).toBeNull();
    expect(recorder.restoreBodies).toHaveLength(1);
  });
});

describe('页签惰性加载（model 层）', () => {
  it('切到检查点页签拉检查点，切到工作树页签拉工作树', async () => {
    const { model, recorder } = await bootModel([]);
    model.setFilesTab('checkpoints');
    await vi.waitFor(() => expect(model.getSnapshot().checkpoints).toHaveLength(1));
    model.setFilesTab('worktrees');
    await vi.waitFor(() => expect(model.getSnapshot().worktrees).toHaveLength(1));
    expect(recorder.urls.some((url) => url.includes('/api/checkpoints'))).toBe(true);
    expect(recorder.urls.some((url) => url.includes('/api/git/worktrees'))).toBe(true);
    expect(model.getSnapshot().worktrees[0].path).toBe('/tmp/a');
  });

  it('切页签会清掉上一份待确认冲突，避免跨页签误点覆盖', async () => {
    const { model } = await bootModel([
      json(
        { error: { code: 'GIT_WORKTREE_DIRTY', message: '工作区有未提交改动。', details: { checkpointId: 'ck-1', count: 1, paths: ['a.ts'] } } },
        409,
      ),
    ]);
    await model.restoreToCheckpoint('ck-1');
    expect(model.getSnapshot().restoreConflict).not.toBeNull();
    model.setFilesTab('files');
    expect(model.getSnapshot().restoreConflict).toBeNull();
  });
});
