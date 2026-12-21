import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { SessionDrawer } from '../src/components/SessionDrawer';
import { appModel, type AppState } from '../src/state/model';
import type { SessionSummary } from '../src/protocol';

/**
 * 会话抽屉的交互契约。
 *
 * 这个组件之前行覆盖 0，但它握着几个不可逆动作：删除会话、重命名、切换到别的项目。
 * 其中删除必须二次确认，重命名必须挡空值 —— 这两条一旦回归，是一次点击就丢数据。
 */

const baseState: AppState = appModel.getSnapshot();

let snapshotSpy: MockInstance;
let searchSpy: MockInstance;
let selectSessionSpy: MockInstance;
let renameSpy: MockInstance;
let cloneSpy: MockInstance;
let exportSpy: MockInstance;
let deleteSpy: MockInstance;
let newSessionSpy: MockInstance;
let refreshSpy: MockInstance;
let compactSpy: MockInstance;
let openSessionsSpy: MockInstance;
let selectProjectSpy: MockInstance;

function session(patch: Partial<SessionSummary>): SessionSummary {
  return {
    sessionId: patch.sessionId ?? 'sess-1',
    title: patch.title ?? '会话一',
    updatedAt: patch.updatedAt ?? 1766300000,
    messageCount: patch.messageCount ?? 3,
    ...patch,
  } as SessionSummary;
}

function renderDrawer(patch: Partial<AppState>): void {
  snapshotSpy.mockReturnValue({ ...baseState, ...patch });
  render(<SessionDrawer />);
}

beforeEach(() => {
  snapshotSpy = vi.spyOn(appModel, 'getSnapshot');
  searchSpy = vi.spyOn(appModel, 'searchSessions').mockResolvedValue();
  selectSessionSpy = vi.spyOn(appModel, 'selectSession').mockResolvedValue();
  renameSpy = vi.spyOn(appModel, 'renameSession').mockResolvedValue();
  cloneSpy = vi.spyOn(appModel, 'cloneSession').mockResolvedValue();
  exportSpy = vi.spyOn(appModel, 'exportSession').mockResolvedValue();
  deleteSpy = vi.spyOn(appModel, 'deleteSession').mockResolvedValue();
  newSessionSpy = vi.spyOn(appModel, 'newSession').mockResolvedValue();
  refreshSpy = vi.spyOn(appModel, 'refreshSessions').mockResolvedValue();
  compactSpy = vi.spyOn(appModel, 'compactSession').mockImplementation(() => undefined);
  openSessionsSpy = vi.spyOn(appModel, 'openSessions').mockImplementation(() => undefined);
  selectProjectSpy = vi.spyOn(appModel, 'selectProject').mockResolvedValue();
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe('SessionDrawer 开合', () => {
  it('抽屉关闭时不渲染任何内容', () => {
    const { container } = render(<>{(() => {
      snapshotSpy.mockReturnValue({ ...baseState, sessionsOpen: false });
      return <SessionDrawer />;
    })()}</>);
    expect(container).toBeEmptyDOMElement();
  });

  it('遮罩与关闭按钮都收起抽屉', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({})] });
    // 两个「关闭」：遮罩（aria-label）与头部按钮，DOM 顺序上遮罩在前。
    const closers = screen.getAllByRole('button', { name: '关闭' });
    expect(closers).toHaveLength(2);
    await user.click(closers[0]);
    expect(openSessionsSpy).toHaveBeenCalledWith(false);
    await user.click(closers[1]);
    expect(openSessionsSpy).toHaveBeenCalledTimes(2);
  });
});

describe('SessionDrawer 列表', () => {
  it('展示标题与「日期 · 条数」，无标题回落 sessionId', () => {
    renderDrawer({
      sessionsOpen: true,
      sessions: [session({ sessionId: 'sess-1', title: '重构检查点' }), session({ sessionId: 'sess-2', title: null })],
    });
    expect(screen.getByText('重构检查点')).toBeInTheDocument();
    expect(screen.getByText('sess-2')).toBeInTheDocument();
    expect(screen.getAllByText(/条$/).length).toBe(2);
  });

  it('当前会话带 active 类，便于一眼定位', () => {
    renderDrawer({
      sessionsOpen: true,
      activeSessionId: 'sess-2',
      sessions: [session({ sessionId: 'sess-1' }), session({ sessionId: 'sess-2', title: '第二个' })],
    });
    expect(screen.getByText('第二个').closest('button')).toHaveClass('active');
    expect(screen.getByText('会话一').closest('button')).not.toHaveClass('active');
  });

  it('点会话行切到该会话', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-9', title: '目标会话' })] });
    await user.click(screen.getByText('目标会话'));
    expect(selectSessionSpy).toHaveBeenCalledWith('sess-9');
  });

  it('加载中提示优先于空列表提示', () => {
    renderDrawer({ sessionsOpen: true, sessionsLoading: true, sessions: [] });
    expect(screen.getByText('正在读取会话…')).toBeInTheDocument();
    expect(screen.queryByText('暂无历史会话。')).toBeNull();
  });

  it('空列表按有没有搜索词分别出文案', () => {
    renderDrawer({ sessionsOpen: true, sessions: [], searchKeyword: '' });
    expect(screen.getByText('暂无历史会话。')).toBeInTheDocument();
  });

  it('有搜索词且无结果时说「没有匹配」', () => {
    renderDrawer({ sessionsOpen: true, sessions: [], searchKeyword: '不存在' });
    expect(screen.getByText('没有匹配的会话。')).toBeInTheDocument();
  });
});

describe('SessionDrawer 搜索', () => {
  it('输入停顿后才请求服务端，避免每个按键都打一次', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [] });
    await user.type(screen.getByTestId('pi-session-search'), '检查点');
    await waitFor(() => expect(searchSpy).toHaveBeenLastCalledWith('检查点'));
  });

  it('输入框去掉首尾空格再查', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [] });
    await user.type(screen.getByTestId('pi-session-search'), '  abc  ');
    await waitFor(() => expect(searchSpy).toHaveBeenLastCalledWith('abc'));
  });
});

describe('SessionDrawer 顶部动作', () => {
  it('新建与刷新各打各自入口', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [] });
    await user.click(screen.getByTestId('pi-new-session'));
    await user.click(screen.getByTestId('pi-refresh-sessions'));
    expect(newSessionSpy).toHaveBeenCalledTimes(1);
    expect(refreshSpy).toHaveBeenCalledTimes(1);
  });

  it('只读模式下压缩上下文禁用（只读会话不该改历史）', () => {
    renderDrawer({ sessionsOpen: true, sessions: [], readonly: true, activeProjectId: 'proj-1' });
    expect(screen.getByTestId('pi-compact-session')).toBeDisabled();
  });

  it('没选项目时压缩上下文也禁用', () => {
    renderDrawer({ sessionsOpen: true, sessions: [], readonly: false, activeProjectId: '' });
    expect(screen.getByTestId('pi-compact-session')).toBeDisabled();
  });

  it('可写且选中项目时可压缩', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [], readonly: false, activeProjectId: 'proj-1' });
    await user.click(screen.getByTestId('pi-compact-session'));
    expect(compactSpy).toHaveBeenCalledTimes(1);
  });

  it('只有一个项目时不显示项目下拉', () => {
    renderDrawer({
      sessionsOpen: true,
      sessions: [],
      projects: [{ projectId: 'proj-1', name: 'PiMac' }],
      activeProjectId: 'proj-1',
    });
    expect(screen.queryByRole('combobox')).toBeNull();
  });

  it('多项目时下拉可切换，切项目要显式确认（走 selectProject）', async () => {
    const user = userEvent.setup();
    renderDrawer({
      sessionsOpen: true,
      sessions: [],
      projects: [
        { projectId: 'proj-1', name: 'PiMac' },
        { projectId: 'proj-2', name: 'Sotto' },
      ],
      activeProjectId: 'proj-1',
    });
    const select = screen.getByRole('combobox');
    expect(screen.getByText('Sotto')).toBeInTheDocument();
    await user.selectOptions(select, 'proj-2');
    expect(selectProjectSpy).toHaveBeenCalledWith('proj-2');
  });
});

describe('SessionDrawer 会话操作菜单', () => {
  it('菜单默认收起，点 ⋯ 展开', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-1' })] });
    expect(screen.queryByTestId('pi-session-rename')).toBeNull();
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    expect(screen.getByTestId('pi-session-rename')).toBeInTheDocument();
  });

  it('同一时刻只展开一个菜单', async () => {
    const user = userEvent.setup();
    renderDrawer({
      sessionsOpen: true,
      sessions: [session({ sessionId: 'sess-1' }), session({ sessionId: 'sess-2', title: '第二个' })],
    });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-menu-sess-2'));
    expect(screen.getAllByTestId('pi-session-rename').length).toBe(1);
  });

  it('重命名：输入为空时保存禁用，填了才提交', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-1', title: '旧名' })] });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-rename'));
    const input = screen.getByTestId('pi-session-rename-input');
    await user.clear(input);
    expect(screen.getByTestId('pi-session-rename-save')).toBeDisabled();
    await user.type(input, '新名');
    await user.click(screen.getByTestId('pi-session-rename-save'));
    expect(renameSpy).toHaveBeenCalledWith('sess-1', '新名');
  });

  it('重命名输入框预填当前标题，回车即保存', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-1', title: '旧名' })] });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-rename'));
    const input = screen.getByTestId('pi-session-rename-input');
    expect(input).toHaveValue('旧名');
    await user.clear(input);
    await user.type(input, '回车提交{Enter}');
    expect(renameSpy).toHaveBeenCalledWith('sess-1', '回车提交');
  });

  it('Escape 收起重命名，不提交', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-1' })] });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-rename'));
    await user.type(screen.getByTestId('pi-session-rename-input'), 'x{Escape}');
    expect(renameSpy).not.toHaveBeenCalled();
    expect(screen.queryByTestId('pi-session-rename-input')).toBeNull();
  });

  it('克隆与导出各打各自入口', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-1' })] });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-clone'));
    await user.click(screen.getByTestId('pi-session-export'));
    expect(cloneSpy).toHaveBeenCalledWith('sess-1');
    expect(exportSpy).toHaveBeenCalledWith('sess-1');
  });

  it('删除必须二次确认：第一次点击只进确认态，不真删', async () => {
    const user = userEvent.setup();
    renderDrawer({ sessionsOpen: true, sessions: [session({ sessionId: 'sess-1' })] });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-delete'));
    expect(deleteSpy).not.toHaveBeenCalled();
    expect(screen.getByTestId('pi-session-delete-confirm')).toBeInTheDocument();
    await user.click(screen.getByTestId('pi-session-delete-confirm'));
    expect(deleteSpy).toHaveBeenCalledWith('sess-1');
  });

  it('切到另一个会话的菜单会撤掉待确认的删除（避免误删别条）', async () => {
    const user = userEvent.setup();
    renderDrawer({
      sessionsOpen: true,
      sessions: [session({ sessionId: 'sess-1' }), session({ sessionId: 'sess-2', title: '第二个' })],
    });
    await user.click(screen.getByTestId('pi-session-menu-sess-1'));
    await user.click(screen.getByTestId('pi-session-delete'));
    await user.click(screen.getByTestId('pi-session-menu-sess-2'));
    expect(screen.queryByTestId('pi-session-delete-confirm')).toBeNull();
    expect(deleteSpy).not.toHaveBeenCalled();
  });
});
