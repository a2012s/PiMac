/**
 * 状态机动作层测试（model.ts 的 action 分支）。
 *
 * 为什么单独补这一层：`App.shell.test.tsx` 之类只验「渲染出来对不对」，
 * 动作函数（暂存 / 提交 / 还原 / 删检查点 / 会话操作 / 配对）的实际请求形态、
 * 失败提示文案、以及「没有连接时必须不发请求」这些分支全都测不到——
 * 那意味着 http 层改签名、动作里悄悄吞错误，门禁都是绿的。
 *
 * 这里只断言三件事：请求打到哪、状态怎么变、失败有没有可见提示。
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
  body: Record<string, unknown>;
}

/** 按 URL 片段路由的 fetch stub，同时把每次调用收进 calls 便于断言。 */
function stubFetch(handler: (url: string, method: string) => Response): Call[] {
  const calls: Call[] = [];
  vi.stubGlobal(
    'fetch',
    vi.fn(async (input: unknown, init?: RequestInit) => {
      const url = String(input);
      const method = init?.method ?? 'GET';
      const body = (() => {
        try {
          return JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown>;
        } catch {
          return {};
        }
      })();
      calls.push({ url, method, body });
      return handler(url, method);
    }),
  );
  return calls;
}

/** 建一个已握手、已选中项目的 model（不动真 WebSocket）。 */
async function bootModel(handler?: (url: string, method: string) => Response): Promise<{ model: AppModel; calls: Call[] }> {
  const calls = stubFetch(
    handler ??
      ((url) => {
        if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
        return json({});
      }),
  );
  const model = new AppModel();
  model.connect(connection);
  model.ingestFrame({ type: 'hello.ack', mode: 'writable', serverVersion: '0.4.3', sessionId: 's-1' } as never);
  await vi.waitFor(() => expect(model.getSnapshot().activeProjectId).toBe('proj-a'));
  return { model, calls };
}

afterEach(() => {
  vi.unstubAllGlobals();
  localStorage.clear();
});

// ---- 没有连接时一律不发请求 -------------------------------------------

describe('未连接时的动作短路', () => {
  it('无 connection 时各动作直接返回且不打请求', async () => {
    const calls = stubFetch(() => json({}));
    const model = new AppModel();

    expect(await model.stageAll()).toBeUndefined();
    expect(await model.commitChanges('msg')).toBe(false);
    expect(await model.revertChange('a.ts')).toBeUndefined();
    expect(await model.deleteCheckpoint('ck-1')).toBe(false);
    expect(await model.addWorktree('feat')).toBe(false);
    expect(await model.restoreToCheckpoint('ck-1')).toBe(false);
    expect(model.getSnapshot().filesError).toBeNull();

    await model.loadFiles('');
    expect(model.getSnapshot().filesError).toBe('尚未登记项目，无法浏览文件。');
    expect(calls).toHaveLength(0);
  });
});

// ---- 变更操作 ---------------------------------------------------------

describe('变更动作', () => {
  it('暂存成功后替换 changes 并提示', async () => {
    const { model, calls } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/stage')) return json({ files: [{ path: 'a.ts', status: 'M', staged: true }] });
      return json({});
    });

    await model.stageAll();

    expect(calls.some((c) => c.url.includes('/api/git/stage'))).toBe(true);
    expect(model.getSnapshot().changes).toHaveLength(1);
    expect(model.getSnapshot().changesAction).toBeNull();
    expect(model.getSnapshot().toast?.text).toBe('已暂存全部改动');
  });

  it('提交说明为空时不发请求，直接报错', async () => {
    const { model, calls } = await bootModel();
    const before = calls.length;

    const ok = await model.commitChanges('   ');

    expect(ok).toBe(false);
    expect(calls).toHaveLength(before);
    expect(model.getSnapshot().toast).toEqual({ kind: 'error', text: '提交说明不能为空。' });
  });

  it('提交成功后清空 diff 并按返回覆盖 changes', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/commit')) return json({ commit: 'abc1234', changes: { files: [] } });
      return json({});
    });

    const ok = await model.commitChanges('  收口复验缺陷  ');

    expect(ok).toBe(true);
    expect(model.getSnapshot().changes).toEqual([]);
    expect(model.getSnapshot().diffPath).toBe('');
    expect(model.getSnapshot().toast?.text).toBe('已提交改动');
  });

  it('暂存失败弹错误 toast 且不残留 in-flight', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/stage')) {
        return json({ error: { code: 'GIT_FAILED', message: 'git 暂存失败' } }, 500);
      }
      return json({});
    });

    await model.stageAll();

    expect(model.getSnapshot().toast?.kind).toBe('error');
    expect(model.getSnapshot().toast?.text).toContain('暂存失败');
    expect(model.getSnapshot().changesAction).toBeNull();
  });

  it('还原成功后重拉 changes 并提示路径', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/revert')) return json({ ok: true });
      if (url.includes('/api/git/changes')) return json({ files: [] });
      return json({});
    });

    await model.revertChange('src/a.ts');

    expect(model.getSnapshot().toast?.text).toBe('已还原 src/a.ts');
    expect(model.getSnapshot().diffPath).toBe('');
  });

  it('打开文件用 open=true 透传，不弹成功提示', async () => {
    const { model, calls } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/fs/reveal')) return json({ ok: true });
      return json({});
    });

    await model.revealChange('src/a.ts', true);

    const reveal = calls.find((c) => c.url.includes('/api/fs/reveal'));
    expect(reveal?.body.open).toBe(true);
    expect(model.getSnapshot().toast).toBeNull();
  });

  it('提交进行中再次触发变更动作会被挡掉', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      return json({ files: [] });
    });
    // 手动占住 in-flight，模拟「提交还没回来时又点了暂存」。
    (model as unknown as { state: { changesAction: string | null } }).state = {
      ...model.getSnapshot(),
      changesAction: '提交',
    };

    expect(await model.commitChanges('x')).toBe(false);
  });
});

// ---- 检查点删除 -------------------------------------------------------

describe('检查点删除', () => {
  it('成功时走 DELETE 并重拉列表', async () => {
    const { model, calls } = await bootModel((url, method) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (method === 'DELETE') return json({ projectId: 'proj-a', checkpointId: 'ck-1', deleted: true });
      if (url.includes('/api/checkpoints')) return json({ projectId: 'proj-a', checkpoints: [{ checkpointId: 'ck-2', commit: 'def5678' }] });
      return json({});
    });

    const ok = await model.deleteCheckpoint('ck-1');

    expect(ok).toBe(true);
    const del = calls.find((c) => c.method === 'DELETE');
    expect(del?.url).toBe('http://127.0.0.1:8787/api/checkpoints/ck-1?projectId=proj-a');
    expect(model.getSnapshot().checkpoints.map((item) => item.checkpointId)).toEqual(['ck-2']);
    expect(model.getSnapshot().toast?.text).toBe('已删除该检查点');
  });

  it('失败时提示错误且不动列表', async () => {
    const { model } = await bootModel((url, method) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (method === 'DELETE') return json({ error: { code: 'INTERNAL_ERROR', message: '删除检查点失败' } }, 500);
      if (url.includes('/api/checkpoints')) return json({ projectId: 'proj-a', checkpoints: [{ checkpointId: 'ck-1' }] });
      return json({});
    });
    await model.loadCheckpoints();

    const ok = await model.deleteCheckpoint('ck-1');

    expect(ok).toBe(false);
    expect(model.getSnapshot().checkpoints).toHaveLength(1);
    expect(model.getSnapshot().toast?.text).toContain('删除检查点失败');
  });
});

// ---- 检查点回退 -------------------------------------------------------

describe('检查点回退', () => {
  it('回退后带未跟踪文件数量提示，并重拉改动与列表', async () => {
    const { model, calls } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/checkpoints/restore')) {
        return json({
          projectId: 'proj-a',
          checkpointId: 'ck-1',
          commit: 'abc1234',
          removed: 0,
          untracked: ['scratch/notes.md'],
          untrackedCount: 1,
          changes: { files: [] },
        });
      }
      if (url.includes('/api/git/changes')) return json({ files: [] });
      if (url.includes('/api/checkpoints')) return json({ projectId: 'proj-a', checkpoints: [] });
      return json({});
    });

    const ok = await model.restoreToCheckpoint('ck-1');

    expect(ok).toBe(true);
    expect(calls.some((c) => c.url.includes('/api/checkpoints/restore'))).toBe(true);
    expect(calls.some((c) => c.url.includes('/api/git/changes'))).toBe(true);
    // 未跟踪文件不会随回退消失，必须在提示里说清楚，否则用户会以为工作树完全干净
    expect(model.getSnapshot().toast?.text).toContain('1 个未跟踪文件');
  });

  it('没有残留未跟踪文件时提示保持简短', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/checkpoints/restore')) {
        return json({ projectId: 'proj-a', checkpointId: 'ck-1', commit: 'abc1234', untrackedCount: 0, changes: { files: [] } });
      }
      if (url.includes('/api/git/changes')) return json({ files: [] });
      if (url.includes('/api/checkpoints')) return json({ projectId: 'proj-a', checkpoints: [] });
      return json({});
    });

    expect(await model.restoreToCheckpoint('ck-1')).toBe(true);

    expect(model.getSnapshot().toast?.text).toBe('已恢复到该检查点');
  });

  it('工作区有已跟踪改动时落 restoreConflict 而不是当失败', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/checkpoints/restore')) {
        return json(
          {
            error: {
              code: 'GIT_WORKTREE_DIRTY',
              message: '工作区有 1 处未提交改动',
              details: { checkpointId: 'ck-1', count: 1, paths: ['a.ts'] },
            },
          },
          409,
        );
      }
      return json({});
    });

    await model.restoreToCheckpoint('ck-1');

    // 409 不是失败，而是「等用户确认覆盖」：落成 restoreConflict，且不弹完成提示
    expect(model.getSnapshot().restoreConflict?.checkpointId).toBe('ck-1');
    expect(model.getSnapshot().toast).toBeNull();
  });
});

// ---- 工作树 -----------------------------------------------------------

describe('并行工作树动作', () => {
  it('分支名空白时不发请求', async () => {
    const { model, calls } = await bootModel();
    const before = calls.length;

    expect(await model.addWorktree('   ')).toBe(false);
    expect(calls).toHaveLength(before);
    expect(model.getSnapshot().toast?.text).toBe('分支名不能为空。');
  });

  it('新建工作树后按返回值刷新列表，未给列表时回退再拉一次', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/worktrees/add')) return json({});
      if (url.includes('/api/git/worktrees')) return json({ worktrees: [{ path: '/tmp/a-feat', branch: 'refs/heads/feat' }] });
      return json({});
    });

    expect(await model.addWorktree(' feat ')).toBe(true);
    expect(model.getSnapshot().worktrees).toHaveLength(1);
    expect(model.getSnapshot().toast?.text).toBe('已新建工作树 feat');
  });

  it('移除工作树后重拉列表', async () => {
    const { model } = await bootModel((url, method) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/worktrees') && method === 'POST') return json({ ok: true });
      if (url.includes('/api/git/worktrees')) return json({ worktrees: [] });
      return json({});
    });

    await model.removeWorktree('/tmp/a-feat');

    expect(model.getSnapshot().toast?.text).toBe('已移除工作树 /tmp/a-feat');
    expect(model.getSnapshot().worktrees).toEqual([]);
  });
});

// ---- 会话操作 ---------------------------------------------------------

describe('会话操作', () => {
  it('重命名成功后刷新列表并提示', async () => {
    const { model, calls } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/rename')) return json({ ok: true });
      if (url.includes('/api/sessions')) return json({ items: [] });
      return json({});
    });

    await model.renameSession('s-1', '  收口复验  ');

    const rename = calls.find((c) => c.url.includes('/rename'));
    expect(rename?.body).toEqual({ name: '收口复验' });
    expect(model.getSnapshot().toast?.text).toBe('已重命名为「收口复验」');
  });

  it('重命名空白名不发请求', async () => {
    const { model, calls } = await bootModel();
    const before = calls.length;

    await model.renameSession('s-1', '   ');

    expect(calls).toHaveLength(before);
    expect(model.getSnapshot().toast).toBeNull();
  });

  it('重命名失败给错误提示', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/rename')) return json({ error: { code: 'NOT_FOUND', message: '会话不存在' } }, 404);
      return json({});
    });

    await model.renameSession('s-1', 'x');

    expect(model.getSnapshot().toast?.kind).toBe('error');
    expect(model.getSnapshot().toast?.text).toContain('重命名失败');
  });

  it('导出带上服务端路径', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/export')) return json({ path: '/tmp/s.html' });
      return json({});
    });

    await model.exportSession('s-1');

    expect(model.getSnapshot().toast?.text).toBe('已导出：/tmp/s.html');
  });

  it('导出无路径时给通用文案', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/export')) return json({});
      return json({});
    });

    await model.exportSession('s-1');

    expect(model.getSnapshot().toast?.text).toBe('已导出会话 HTML');
  });

  it('删除会话失败给错误提示', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/sessions/s-1/delete')) {
        return json({ error: { code: 'INTERNAL_ERROR', message: '会话目录不可写' } }, 500);
      }
      return json({});
    });

    await model.deleteSession('s-1');

    expect(model.getSnapshot().toast?.text).toContain('删除失败');
  });

  it('搜索会话把关键词透传并写入列表', async () => {
    const { model, calls } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/sessions')) return json({ items: [{ sessionId: 's-9', name: '聊天' }] });
      return json({});
    });

    await model.searchSessions('聊天');

    const search = calls.find((c) => c.url.includes('/api/sessions?') && c.url.includes('keyword='));
    expect(search?.url).toContain('keyword=');
    expect(model.getSnapshot().sessions.map((item) => item.sessionId)).toEqual(['s-9']);
  });
});

// ---- 文件浏览 ---------------------------------------------------------

describe('文件浏览', () => {
  it('打开抽屉会同时拉文件与改动', async () => {
    const { model, calls } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/fs/list')) return json({ path: '', entries: [{ name: 'src', kind: 'dir' }] });
      if (url.includes('/api/git/changes')) return json({ files: [] });
      return json({});
    });

    model.openFiles();

    await vi.waitFor(() => expect(model.getSnapshot().files).toHaveLength(1));
    expect(model.getSnapshot().filesOpen).toBe(true);
    expect(model.getSnapshot().filesTab).toBe('files');
    expect(calls.some((c) => c.url.includes('/api/fs/list'))).toBe(true);
    expect(calls.some((c) => c.url.includes('/api/git/changes'))).toBe(true);
  });

  it('关闭抽屉顺手清掉预览 / diff / 待确认冲突', async () => {
    const { model } = await bootModel();

    model.closeFiles();

    const snapshot = model.getSnapshot();
    expect(snapshot.filesOpen).toBe(false);
    expect(snapshot.filePreview).toBeNull();
    expect(snapshot.diff).toBeNull();
    expect(snapshot.restoreConflict).toBeNull();
  });

  it('文件列表请求失败写 filesError', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/fs/list')) return json({ error: { code: 'INTERNAL_ERROR', message: '目录不可读' } }, 500);
      return json({});
    });

    await model.loadFiles('secret');

    expect(model.getSnapshot().filesError).toContain('目录不可读');
    expect(model.getSnapshot().filesLoading).toBe(false);
  });

  it('读文件失败写「读取文件失败」前缀', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/fs/file')) return json({ error: { code: 'NOT_FOUND', message: '文件不存在' } }, 404);
      return json({});
    });

    await model.openFile('a.ts');

    expect(model.getSnapshot().filesError).toContain('读取文件失败');
  });

  it('不是 git 仓库时改动与 diff 给专门文案', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      if (url.includes('/api/git/changes') || url.includes('/api/git/diff')) {
        return json({ error: { code: 'GIT_NOT_REPO', message: '不是 git 仓库' } }, 400);
      }
      return json({});
    });

    // loadChanges 对 GIT_NOT_REPO 有专门文案，loadDiff 只走通用 describeError——
    // 两者不一致但都是「能看懂的错」，这里各自锁住当前口径，改动时必须显式改测试。
    await model.loadChanges();
    expect(model.getSnapshot().changesError).toBe('该项目不是 git 仓库，Diff 不可用。');

    await model.loadDiff('a.ts');
    expect(model.getSnapshot().changesError).toContain('GIT_NOT_REPO');
  });
});

// ---- 权限应答 ---------------------------------------------------------

describe('权限应答', () => {
  it('未知 permissionId 直接忽略，不弹提示', async () => {
    const { model } = await bootModel();

    model.answerPermission('p-unknown', true, '允许');

    expect(model.getSnapshot().toast).toBeNull();
  });
});

// ---- 配对 -------------------------------------------------------------

describe('配对流程', () => {
  it('申请配对码成功后进入 idle 并带 pairingId', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/pair/new')) return json({ pairingId: 'pair-1', verifyCode: '1234', code: '888888' });
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      return json({});
    });

    await model.requestPairCode('http://127.0.0.1:8787');

    const pair = model.getSnapshot().pair;
    expect(pair.phase).toBe('idle');
    expect(pair.pairingId).toBe('pair-1');
    expect(pair.message).toContain('配对码');
  });

  it('申请配对码失败落到 failed 并说明仅本机可调用', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/pair/new')) return json({ error: { code: 'FORBIDDEN', message: '仅本机' } }, 403);
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      return json({});
    });

    await model.requestPairCode('http://127.0.0.1:8787');

    const pair = model.getSnapshot().pair;
    expect(pair.phase).toBe('failed');
    expect(pair.message).toContain('/api/pair/new 仅本机可调用');
  });

  it('提交配对码失败落到 failed', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/pair/claim')) return json({ error: { code: 'BAD_CODE', message: '配对码错误' } }, 400);
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      return json({});
    });

    await model.claimPairCode('http://127.0.0.1:8787', '000000', 'phone');

    expect(model.getSnapshot().pair.phase).toBe('failed');
    expect(model.getSnapshot().pair.message).toContain('配对失败');
  });

  it('clearPairState 回到 idle 并停掉轮询', async () => {
    const { model } = await bootModel((url) => {
      if (url.includes('/api/pair/claim')) return json({ pairingId: 'pair-2', verifyCode: '5678' });
      if (url.includes('/api/projects')) return json({ items: [{ projectId: 'proj-a', name: 'A', path: '/tmp/a' }] });
      return json({});
    });
    await model.claimPairCode('http://127.0.0.1:8787', '888888', 'phone');
    expect(model.getSnapshot().pair.phase).toBe('waiting');

    model.clearPairState();

    expect(model.getSnapshot().pair).toEqual({ phase: 'idle', message: '' });
  });

  it('抽屉开合只改 sessionsOpen', async () => {
    const { model } = await bootModel();

    model.openSessions(true);
    expect(model.getSnapshot().sessionsOpen).toBe(true);
    model.openSessions(false);
    expect(model.getSnapshot().sessionsOpen).toBe(false);
  });
});
