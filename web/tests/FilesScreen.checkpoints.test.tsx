import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { FilesScreen } from '../src/components/FilesScreen';
import { appModel, type AppState } from '../src/state/model';

/**
 * 文件抽屉里「检查点 / 并行工作树」两个页签的渲染与确认语义。
 *
 * 为什么补这层用例：这两块之前只在 http 契约层与 model 状态层有测试，组件本身
 * 行覆盖为 0——也就是说 P1-1 那个「回退覆盖不可确认」的二次确认弹层，即使 DOM
 * 被改断了、按钮点不到，门禁依然全绿。这里直接渲染组件，钉住三件事：
 *
 * 1. 恢复必须先确认再发请求（否则一次误触就把未提交改动全抹了）；
 * 2. 删除同样要确认，且取消不产生任何请求；
 * 3. 服务端 409 落成的 restoreConflict 要真的渲染出来，并能确认覆盖 / 取消。
 */

const baseState: AppState = appModel.getSnapshot();

let snapshotSpy: MockInstance;
let restoreSpy: MockInstance;
let overwriteSpy: MockInstance;
let dismissSpy: MockInstance;
let deleteSpy: MockInstance;
let loadCheckpointsSpy: MockInstance;
let loadWorktreesSpy: MockInstance;
let removeWorktreeSpy: MockInstance;

const checkpoints = [
  { checkpointId: 'turn-2', commit: 'abcdef1234567890', label: '第二轮：改 protocol', createdAt: 1766300000 },
  { checkpointId: 'turn-1', commit: '1234567abcdef000', label: '', createdAt: 1766290000 },
];

const worktrees = [
  { path: '/Users/gugu/codes/PiMac-wt-fix', branch: 'wt/fix-checkpoint', head: 'deadbeefcafe0000', detached: false },
  { path: '/Users/gugu/codes/PiMac-wt-detached', branch: undefined, head: 'cafebabe00001111', detached: true },
];

function stateWith(patch: Partial<AppState>): AppState {
  return {
    ...baseState,
    activeProjectId: 'proj-1',
    filesOpen: true,
    filesTab: 'checkpoints',
    changesAction: null,
    readonly: false,
    checkpoints,
    checkpointsLoading: false,
    checkpointsError: null,
    restoreConflict: null,
    worktrees,
    worktreesLoading: false,
    worktreesError: null,
    ...patch,
  };
}

function renderWith(patch: Partial<AppState>): void {
  snapshotSpy.mockReturnValue(stateWith(patch));
  render(<FilesScreen />);
}

/** 取第 n 个检查点所在行，避免同 testid 的按钮串行断言。 */
function checkpointRow(index: number): HTMLElement {
  const rows = screen.getAllByRole('listitem');
  return rows[index];
}

beforeEach(() => {
  snapshotSpy = vi.spyOn(appModel, 'getSnapshot');
  restoreSpy = vi.spyOn(appModel, 'restoreToCheckpoint').mockResolvedValue(true);
  overwriteSpy = vi.spyOn(appModel, 'confirmRestoreOverwrite').mockResolvedValue(true);
  dismissSpy = vi.spyOn(appModel, 'dismissRestoreConflict').mockImplementation(() => undefined);
  deleteSpy = vi.spyOn(appModel, 'deleteCheckpoint').mockResolvedValue(true);
  loadCheckpointsSpy = vi.spyOn(appModel, 'loadCheckpoints').mockResolvedValue();
  loadWorktreesSpy = vi.spyOn(appModel, 'loadWorktrees').mockResolvedValue();
  vi.spyOn(appModel, 'addWorktree').mockResolvedValue(true);
  removeWorktreeSpy = vi.spyOn(appModel, 'removeWorktree').mockResolvedValue();
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe('FilesScreen 抽屉开关', () => {
  it('filesOpen 为 false 时整块不渲染（不占 DOM、不吃焦点）', () => {
    snapshotSpy.mockReturnValue(stateWith({ filesOpen: false }));
    const { container } = render(<FilesScreen />);
    expect(container).toBeEmptyDOMElement();
    expect(screen.queryByTestId('pi-tab-checkpoints')).toBeNull();
  });
});

describe('检查点页签渲染', () => {
  it('渲染短 commit、说明与时间戳占位', () => {
    renderWith({});
    expect(screen.getByText('abcdef1')).toBeInTheDocument();
    expect(screen.getByText('第二轮：改 protocol')).toBeInTheDocument();
    // label 为空时不能渲染成空白行，否则用户看不出这是哪一轮
    expect(screen.getByText('（无说明）')).toBeInTheDocument();
    expect(screen.getByText('1234567')).toBeInTheDocument();
  });

  it('切页签只走 model.setFilesTab，不在组件里自己发请求', async () => {
    const user = userEvent.setup();
    const setTabSpy = vi.spyOn(appModel, 'setFilesTab').mockImplementation(() => undefined);
    renderWith({});
    await user.click(screen.getByTestId('pi-tab-worktrees'));
    expect(setTabSpy).toHaveBeenCalledWith('worktrees');
    // 组件不该越权直接拉数据，否则页签切换会出现「拉两遍」或绕过 model 的 loading 态
    expect(loadWorktreesSpy).not.toHaveBeenCalled();
    expect(loadCheckpointsSpy).not.toHaveBeenCalled();
  });

  it('空列表给出「每轮自动打快照」的提示，不留白屏', () => {
    renderWith({ checkpoints: [] });
    expect(screen.getByText('还没有检查点：工作树有未提交改动时，每轮任务开始前会自动打一份快照。')).toBeInTheDocument();
  });

  it('读取失败时展示错误文案且不渲染空列表提示', () => {
    renderWith({ checkpoints: [], checkpointsError: '读取检查点失败：连接已断开' });
    expect(screen.getByText('读取检查点失败：连接已断开')).toBeInTheDocument();
    expect(screen.queryByText('还没有检查点：工作树有未提交改动时，每轮任务开始前会自动打一份快照。')).toBeNull();
  });
});

describe('检查点恢复必须二次确认', () => {
  it('点「恢复」只出确认按钮，不发请求', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore'));
    expect(restoreSpy).not.toHaveBeenCalled();
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore-confirm')).toBeInTheDocument();
  });

  it('点「确认恢复」才带该 checkpoints 的 id 发请求', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore'));
    await user.click(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore-confirm'));
    expect(restoreSpy).toHaveBeenCalledTimes(1);
    expect(restoreSpy).toHaveBeenCalledWith('turn-2');
  });

  it('只读模式下恢复按钮禁用（避免手机上误触发写操作）', () => {
    renderWith({ readonly: true });
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore')).toBeDisabled();
  });

  it('有其它变更操作在跑时按钮禁用，防重复点', () => {
    renderWith({ changesAction: '恢复检查点' });
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore')).toBeDisabled();
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-delete')).toBeDisabled();
  });
});

describe('检查点删除必须二次确认', () => {
  it('点「删除」只切确认态，不直接发请求', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(within(checkpointRow(1)).getByTestId('pi-checkpoint-delete'));
    expect(deleteSpy).not.toHaveBeenCalled();
    expect(within(checkpointRow(1)).getByTestId('pi-checkpoint-delete-confirm')).toBeInTheDocument();
  });

  it('点「确认删除」才发请求，且只删这一条', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(within(checkpointRow(1)).getByTestId('pi-checkpoint-delete'));
    await user.click(within(checkpointRow(1)).getByTestId('pi-checkpoint-delete-confirm'));
    expect(deleteSpy).toHaveBeenCalledTimes(1);
    expect(deleteSpy).toHaveBeenCalledWith('turn-1');
  });

  it('点「取消」退出确认态且不发请求', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(within(checkpointRow(0)).getByTestId('pi-checkpoint-delete'));
    await user.click(within(checkpointRow(0)).getByTestId('pi-checkpoint-delete-cancel'));
    expect(deleteSpy).not.toHaveBeenCalled();
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-delete')).toBeInTheDocument();
    expect(within(checkpointRow(0)).queryByTestId('pi-checkpoint-delete-confirm')).toBeNull();
  });

  it('删除与恢复是两条独立流程：进删除确认不会顺带点亮恢复确认', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(within(checkpointRow(0)).getByTestId('pi-checkpoint-delete'));
    expect(within(checkpointRow(0)).queryByTestId('pi-checkpoint-restore-confirm')).toBeNull();
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-restore')).toBeInTheDocument();
  });

  it('只读模式下删除按钮禁用', () => {
    renderWith({ readonly: true });
    expect(within(checkpointRow(0)).getByTestId('pi-checkpoint-delete')).toBeDisabled();
  });
});

describe('409 覆盖冲突弹层', () => {
  it('渲染未提交文件清单与总数提示', () => {
    renderWith({
      restoreConflict: {
        checkpointId: 'turn-2',
        count: 7,
        paths: ['a.ts', 'b.ts', 'c.ts', 'd.ts', 'e.ts', 'f.ts', 'g.ts'],
      },
    });
    const panel = screen.getByTestId('pi-restore-conflict');
    expect(within(panel).getByText(/工作区还有 7 个已跟踪文件未提交/)).toBeInTheDocument();
    // 最多列 5 条，剩下的折成「另有 N 个」，避免弹层被长清单撑爆
    expect(within(panel).getByText('…另有 2 个文件')).toBeInTheDocument();
    expect(within(panel).queryByText('g.ts')).toBeNull();
  });

  it('点「覆盖并恢复」调用 confirmRestoreOverwrite', async () => {
    const user = userEvent.setup();
    renderWith({ restoreConflict: { checkpointId: 'turn-2', count: 1, paths: ['a.ts'] } });
    await user.click(screen.getByTestId('pi-restore-overwrite'));
    expect(overwriteSpy).toHaveBeenCalledTimes(1);
  });

  it('点「取消」调用 dismissRestoreConflict，不触发覆盖', async () => {
    const user = userEvent.setup();
    renderWith({ restoreConflict: { checkpointId: 'turn-2', count: 1, paths: ['a.ts'] } });
    await user.click(screen.getByTestId('pi-restore-cancel'));
    expect(dismissSpy).toHaveBeenCalledTimes(1);
    expect(overwriteSpy).not.toHaveBeenCalled();
  });

  it('覆盖按钮在其它操作进行中时禁用', () => {
    renderWith({
      changesAction: '恢复检查点',
      restoreConflict: { checkpointId: 'turn-2', count: 1, paths: ['a.ts'] },
    });
    expect(screen.getByTestId('pi-restore-overwrite')).toBeDisabled();
  });
});

describe('并行工作树页签', () => {
  it('渲染分支、路径与 detached 标记', () => {
    renderWith({ filesTab: 'worktrees' });
    expect(screen.getByText('wt/fix-checkpoint')).toBeInTheDocument();
    expect(screen.getByText('/Users/gugu/codes/PiMac-wt-fix')).toBeInTheDocument();
    expect(screen.getByText('deadbee')).toBeInTheDocument();
    expect(screen.getByText('detached')).toBeInTheDocument();
  });

  it('移除工作树需要确认，确认后带 path 发请求', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'worktrees' });
    const row = screen.getByText('/Users/gugu/codes/PiMac-wt-fix').closest('li') as HTMLElement;
    await user.click(within(row).getByTestId('pi-worktree-remove'));
    expect(removeWorktreeSpy).not.toHaveBeenCalled();
    await user.click(within(row).getByTestId('pi-worktree-remove-confirm'));
    expect(removeWorktreeSpy).toHaveBeenCalledWith('/Users/gugu/codes/PiMac-wt-fix');
  });

  it('分支名为空时「新建」按钮禁用（否则服务端必然拒绝）', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'worktrees' });
    const add = screen.getByTestId('pi-worktree-add');
    expect(add).toBeDisabled();
    await user.type(screen.getByTestId('pi-worktree-branch'), 'wt/next');
    expect(add).toBeEnabled();
  });

  it('新建成功后清空两个输入框', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'worktrees' });
    await user.type(screen.getByTestId('pi-worktree-branch'), 'wt/next');
    await user.type(screen.getByTestId('pi-worktree-path'), '/tmp/x');
    await user.click(screen.getByTestId('pi-worktree-add'));
    await vi.waitFor(() => expect(screen.getByTestId('pi-worktree-branch')).toHaveValue(''));
    expect(screen.getByTestId('pi-worktree-path')).toHaveValue('');
  });

  it('只读模式隐藏新建行，只留浏览', () => {
    renderWith({ filesTab: 'worktrees', readonly: true });
    expect(screen.queryByTestId('pi-worktree-branch')).toBeNull();
    expect(screen.queryByTestId('pi-worktree-add')).toBeNull();
  });

  it('空列表给出提示文案', () => {
    renderWith({ filesTab: 'worktrees', worktrees: [] });
    expect(screen.getByText('还没有并行工作树。')).toBeInTheDocument();
  });

  it('工作树读取失败展示错误', () => {
    renderWith({ filesTab: 'worktrees', worktrees: [], worktreesError: '读取失败：权限不足' });
    expect(screen.getByText('读取失败：权限不足')).toBeInTheDocument();
    expect(screen.queryByText('还没有并行工作树。')).toBeNull();
  });
});
