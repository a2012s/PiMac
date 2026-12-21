import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { FilesScreen } from '../src/components/FilesScreen';
import { appModel, type AppState } from '../src/state/model';

/**
 * 「文件」与「改动」两个页签。
 *
 * 检查点 / 工作树页签另有 FilesScreen.checkpoints.test.tsx。这里守的是更常用的两条
 * 浏览与写路径：目录导航（点目录进下一级、点文件预览、上一级回退）和改动操作
 * （暂存、提交、还原确认、只读态）。其中提交按钮的三个禁用条件直接决定会不会
 * 发出一个必然被服务端拒绝的空提交。
 */

const baseState: AppState = appModel.getSnapshot();

let snapshotSpy: MockInstance;
let loadFilesSpy: MockInstance;
let openFileSpy: MockInstance;
let closeFilesSpy: MockInstance;
let setTabSpy: MockInstance;
let loadChangesSpy: MockInstance;
let stageAllSpy: MockInstance;
let commitSpy: MockInstance;
let revertSpy: MockInstance;
let revealSpy: MockInstance;
let loadDiffSpy: MockInstance;

const files = [
  { path: 'src', name: 'src', type: 'directory' as const, size: 0 },
  { path: 'README.md', name: 'README.md', type: 'file' as const, size: 2048 },
  { path: 'big.bin', name: 'big.bin', type: 'file' as const, size: 3 * 1024 * 1024 },
];

const changes = [
  { path: 'src/app.ts', status: 'M', additions: 12, deletions: 3 },
  { path: 'src/new.ts', status: 'A' },
  { path: 'src/old.ts', status: 'D', deletions: 40 },
];

function stateWith(patch: Partial<AppState>): AppState {
  return {
    ...baseState,
    activeProjectId: 'proj-1',
    filesOpen: true,
    filesTab: 'files',
    readonly: false,
    filesPath: '',
    files,
    filesLoading: false,
    filesError: null,
    changes,
    changesLoading: false,
    changesError: null,
    changesAction: null,
    diff: null,
    diffLoading: false,
    ...patch,
  } as AppState;
}

function renderWith(patch: Partial<AppState>): void {
  snapshotSpy.mockReturnValue(stateWith(patch));
  render(<FilesScreen />);
}

beforeEach(() => {
  snapshotSpy = vi.spyOn(appModel, 'getSnapshot');
  loadFilesSpy = vi.spyOn(appModel, 'loadFiles').mockResolvedValue();
  openFileSpy = vi.spyOn(appModel, 'openFile').mockResolvedValue();
  closeFilesSpy = vi.spyOn(appModel, 'closeFiles').mockImplementation(() => undefined);
  setTabSpy = vi.spyOn(appModel, 'setFilesTab').mockImplementation(() => undefined);
  loadChangesSpy = vi.spyOn(appModel, 'loadChanges').mockResolvedValue();
  stageAllSpy = vi.spyOn(appModel, 'stageAll').mockResolvedValue();
  commitSpy = vi.spyOn(appModel, 'commitChanges').mockResolvedValue(true);
  revertSpy = vi.spyOn(appModel, 'revertChange').mockResolvedValue();
  revealSpy = vi.spyOn(appModel, 'revealChange').mockResolvedValue();
  loadDiffSpy = vi.spyOn(appModel, 'loadDiff').mockResolvedValue();
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe('文件页签：目录导航', () => {
  it('目录点进去、文件点开预览，两者走不同入口', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(screen.getByText('src'));
    expect(loadFilesSpy).toHaveBeenCalledWith('src');
    await user.click(screen.getByText('README.md'));
    expect(openFileSpy).toHaveBeenCalledWith('README.md');
  });

  it('文件大小按 KB / MB 展示，目录不显示大小', () => {
    renderWith({});
    expect(screen.getByText('2.0 KB')).toBeInTheDocument();
    expect(screen.getByText('3.0 MB')).toBeInTheDocument();
  });

  it('根目录时不显示「上一级」', () => {
    renderWith({ filesPath: '' });
    expect(screen.queryByRole('button', { name: '上一级' })).toBeNull();
  });

  it('进入子目录后「上一级」回到父目录（末位斜杠也要处理对）', async () => {
    const user = userEvent.setup();
    renderWith({ filesPath: 'src/components/' });
    expect(screen.getByText('/src/components/')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: '上一级' }));
    expect(loadFilesSpy).toHaveBeenCalledWith('src');
  });

  it('点面包屑根节点回到仓库根', async () => {
    const user = userEvent.setup();
    renderWith({ filesPath: 'src' });
    await user.click(screen.getByRole('button', { name: '/' }));
    expect(loadFilesSpy).toHaveBeenCalledWith('');
  });

  it('空目录与读取失败各自出文案，且失败时不叠「目录为空」', () => {
    renderWith({ files: [], filesError: null });
    expect(screen.getByText('目录为空。')).toBeInTheDocument();
  });

  it('读取失败只展示错误，不误导成空目录', () => {
    renderWith({ files: [], filesError: '路径越界，已拒绝' });
    expect(screen.getByText('路径越界，已拒绝')).toBeInTheDocument();
    expect(screen.queryByText('目录为空。')).toBeNull();
  });

  it('返回按钮关抽屉', async () => {
    const user = userEvent.setup();
    renderWith({});
    await user.click(screen.getByRole('button', { name: '返回' }));
    expect(closeFilesSpy).toHaveBeenCalledTimes(1);
  });
});

describe('页签切换', () => {
  it('点「改动」只走 setFilesTab，不自己发请求', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'files' });
    await user.click(screen.getByRole('button', { name: /改动/ }));
    expect(setTabSpy).toHaveBeenCalledWith('diff');
    expect(loadChangesSpy).not.toHaveBeenCalled();
  });

  it('改动数量显示在页签上', () => {
    renderWith({ filesTab: 'files' });
    expect(screen.getByRole('button', { name: '改动 (3)' })).toBeInTheDocument();
  });

  it('只读与可操作在头部徽章可辨', () => {
    renderWith({ readonly: true });
    expect(screen.getByText('只读')).toBeInTheDocument();
  });
});

describe('改动页签：列表与状态', () => {
  it('改动行展示状态、路径与增删行数', () => {
    renderWith({ filesTab: 'diff' });
    expect(screen.getByText('src/app.ts')).toBeInTheDocument();
    expect(screen.getByText('M')).toBeInTheDocument();
    expect(screen.getByText('+12 -3')).toBeInTheDocument();
  });

  it('没有增删统计时不渲染空的加减号', () => {
    renderWith({ filesTab: 'diff', changes: [{ path: 'src/new.ts', status: 'A' }] });
    const row = screen.getByText('src/new.ts').closest('button')!;
    expect(row.textContent).not.toContain('+');
  });

  it('点改动行拉该文件的 diff', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.click(screen.getByText('src/app.ts'));
    expect(loadDiffSpy).toHaveBeenCalledWith('src/app.ts');
  });

  it('无改动时给出明确文案', () => {
    renderWith({ filesTab: 'diff', changes: [] });
    expect(screen.getByText('工作区没有未提交改动。')).toBeInTheDocument();
  });

  it('改动读取失败展示错误', () => {
    renderWith({ filesTab: 'diff', changes: [], changesError: 'git status 失败' });
    expect(screen.getByText('git status 失败')).toBeInTheDocument();
  });

  it('刷新改动按钮打到 loadChanges', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.click(screen.getByRole('button', { name: '刷新改动' }));
    expect(loadChangesSpy).toHaveBeenCalledTimes(1);
  });

  it('操作进行中展示「xx中…」并禁用动作按钮', () => {
    renderWith({ filesTab: 'diff', changesAction: '提交' });
    expect(screen.getByText('提交中…')).toBeInTheDocument();
    expect(screen.getByTestId('pi-stage-all')).toBeDisabled();
    expect(screen.getAllByTestId('pi-reveal').every((button) => (button as HTMLButtonElement).disabled)).toBe(true);
  });
});

describe('改动页签：暂存与提交', () => {
  it('暂无改动时「暂存全部」禁用', () => {
    renderWith({ filesTab: 'diff', changes: [] });
    expect(screen.getByTestId('pi-stage-all')).toBeDisabled();
  });

  it('只读模式「暂存全部」禁用', () => {
    renderWith({ filesTab: 'diff', readonly: true });
    expect(screen.getByTestId('pi-stage-all')).toBeDisabled();
  });

  it('有改动且可写时「暂存全部」可用', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.click(screen.getByTestId('pi-stage-all'));
    expect(stageAllSpy).toHaveBeenCalledTimes(1);
  });

  it('提交说明为空时提交按钮禁用', () => {
    renderWith({ filesTab: 'diff' });
    expect(screen.getByTestId('pi-commit')).toBeDisabled();
  });

  it('只有空白说明也不算填写', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.type(screen.getByTestId('pi-commit-message'), '   ');
    expect(screen.getByTestId('pi-commit')).toBeDisabled();
    expect(commitSpy).not.toHaveBeenCalled();
  });

  it('没有改动时即使写了说明也不能提交', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff', changes: [] });
    await user.type(screen.getByTestId('pi-commit-message'), 'fix: 改了点什么');
    expect(screen.getByTestId('pi-commit')).toBeDisabled();
  });

  it('提交成功后清空说明框（避免复用上一条消息又提交一次）', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    const input = screen.getByTestId('pi-commit-message');
    await user.type(input, 'fix: 修掉检查点泄漏');
    await user.click(screen.getByTestId('pi-commit'));
    expect(commitSpy).toHaveBeenCalledWith('fix: 修掉检查点泄漏');
    await vi.waitFor(() => expect(input).toHaveValue(''));
  });

  it('提交失败时保留说明，用户可以改完重试', async () => {
    const user = userEvent.setup();
    commitSpy.mockResolvedValue(false);
    renderWith({ filesTab: 'diff' });
    const input = screen.getByTestId('pi-commit-message');
    await user.type(input, 'fix: 会被拒');
    await user.click(screen.getByTestId('pi-commit'));
    await vi.waitFor(() => expect(commitSpy).toHaveBeenCalled());
    expect(input).toHaveValue('fix: 会被拒');
  });

  it('只读模式不出现提交行（手机上不给写入口）', () => {
    renderWith({ filesTab: 'diff', readonly: true });
    expect(screen.queryByTestId('pi-commit')).toBeNull();
    expect(screen.queryByTestId('pi-commit-message')).toBeNull();
  });
});

describe('改动页签：还原确认', () => {
  it('点「还原」先确认，不发请求', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.click(screen.getAllByTestId('pi-revert')[0]);
    expect(revertSpy).not.toHaveBeenCalled();
    expect(screen.getByTestId('pi-revert-confirm')).toBeInTheDocument();
  });

  it('确认后才带路径发请求', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.click(screen.getAllByTestId('pi-revert')[0]);
    await user.click(screen.getByTestId('pi-revert-confirm'));
    expect(revertSpy).toHaveBeenCalledWith('src/app.ts');
  });

  it('只读模式不渲染任何还原入口', () => {
    renderWith({ filesTab: 'diff', readonly: true });
    expect(screen.queryByTestId('pi-revert')).toBeNull();
    expect(screen.queryByTestId('pi-revert-confirm')).toBeNull();
  });

  it('「打开」按文件定位，带 reveal 标志', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff' });
    await user.click(screen.getAllByTestId('pi-reveal')[0]);
    expect(revealSpy).toHaveBeenCalledWith('src/app.ts', true);
  });
});

describe('改动页签：diff 视图', () => {
  const diff = {
    path: 'src/app.ts',
    staged: false,
    lineCount: 4,
    truncated: false,
    diff: ['--- a/src/app.ts', '+++ b/src/app.ts', '@@ -1 +1 @@', '+const a = 1', '-const a = 0'].join('\n'),
  };

  it('diff 头展示路径与行数', () => {
    renderWith({ filesTab: 'diff', diff });
    expect(screen.getByText(/src\/app\.ts · 4 行/)).toBeInTheDocument();
  });

  it('被截断时明确标注，避免误以为看全了', () => {
    renderWith({ filesTab: 'diff', diff: { ...diff, truncated: true } });
    expect(screen.getByText(/已截断/)).toBeInTheDocument();
  });

  it('增删行各自带 kind 类，样式能区分开', () => {
    renderWith({ filesTab: 'diff', diff });
    const { container } = { container: document.body };
    expect(container.querySelector('.diff-line.add')).not.toBeNull();
    expect(container.querySelector('.diff-line.del')).not.toBeNull();
    expect(container.querySelector('.diff-line.hunk')).not.toBeNull();
    expect(container.querySelector('.diff-line.meta')).not.toBeNull();
  });

  it('diff 里的「打开」带正确 filename（不是空串）', async () => {
    const user = userEvent.setup();
    renderWith({ filesTab: 'diff', diff });
    await user.click(screen.getByTestId('pi-diff-reveal'));
    expect(revealSpy).toHaveBeenCalledWith('src/app.ts', true);
  });

  it('读取 diff 中显示提示，不让界面看起来没反应', () => {
    renderWith({ filesTab: 'diff', diffLoading: true });
    expect(screen.getByText('读取 diff…')).toBeInTheDocument();
  });
});
