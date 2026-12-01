import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Composer } from '../src/components/Composer';
import { appModel, type AppState } from '../src/state/model';

/**
 * 输入框的发送语义测试。
 *
 * 三条底线：空输入不能发（否则服务端白跑一轮）、Enter 只发一次（不然一次回车
 * 冒出两条消息）、streaming 中不能再塞 prompt（服务端会把新请求当成打断，
 * 而界面看起来像"发出去了没回应"）。
 *
 * 状态来源是 appModel.getSnapshot，这里直接把它换成构造好的快照：
 * Composer 通过 useModel 订阅，换快照 + rerender 就等于服务端推了一次状态变化。
 */

const baseState: AppState = appModel.getSnapshot();

let snapshotSpy: MockInstance;
let sendSpy: MockInstance;
let abortSpy: MockInstance;

function stateWith(patch: Partial<AppState>): AppState {
  return { ...baseState, activeProjectId: 'proj-1', readonly: false, ...patch };
}

beforeEach(() => {
  snapshotSpy = vi.spyOn(appModel, 'getSnapshot').mockReturnValue(stateWith({}));
  sendSpy = vi.spyOn(appModel, 'sendPrompt').mockReturnValue(true);
  abortSpy = vi.spyOn(appModel, 'abort').mockImplementation(() => undefined);
});

afterEach(() => {
  snapshotSpy.mockRestore();
  sendSpy.mockRestore();
  abortSpy.mockRestore();
});

describe('Composer 空输入不可提交', () => {
  it('初始为空时发送按钮禁用', () => {
    render(<Composer />);
    expect(screen.getByTestId('pi-send')).toBeDisabled();
  });

  it('只输入空白字符仍然禁用（trim 后为空）', async () => {
    const user = userEvent.setup();
    render(<Composer />);
    await user.type(screen.getByTestId('pi-prompt'), '   ');
    expect(screen.getByTestId('pi-send')).toBeDisabled();
    await user.click(screen.getByTestId('pi-send'));
    expect(sendSpy).not.toHaveBeenCalled();
  });

  it('输入有效文本后可发送，发送后输入框清空', async () => {
    const user = userEvent.setup();
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '看下 git status');
    const send = screen.getByTestId('pi-send');
    expect(send).toBeEnabled();
    await user.click(send);
    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(sendSpy).toHaveBeenCalledWith('看下 git status');
    expect(box).toHaveValue('');
  });

  it('sendPrompt 返回 false（连接已断）时保留草稿，不丢用户输入', async () => {
    const user = userEvent.setup();
    sendSpy.mockReturnValue(false);
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '别丢我');
    await user.click(screen.getByTestId('pi-send'));
    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(box).toHaveValue('别丢我');
  });
});

describe('Composer 回车提交只发一次', () => {
  it('Enter 触发一次发送，并清空输入框', async () => {
    const user = userEvent.setup();
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '你好{Enter}');
    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(sendSpy).toHaveBeenCalledWith('你好');
    expect(box).toHaveValue('');
  });

  it('Enter 只发一次：后续粘贴的字符不会顺带再提交', async () => {
    const user = userEvent.setup();
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '一{Enter}');
    await user.type(box, '二');
    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(box).toHaveValue('二');
  });

  it('Shift+Enter 是换行，不发送', async () => {
    const user = userEvent.setup();
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '第一行{Shift>}{Enter}{/Shift}第二行');
    expect(sendSpy).not.toHaveBeenCalled();
    expect(box).toHaveValue('第一行\n第二行');
  });

  it('空输入按 Enter 不发送', async () => {
    const user = userEvent.setup();
    render(<Composer />);
    await user.type(screen.getByTestId('pi-prompt'), '{Enter}');
    expect(sendSpy).not.toHaveBeenCalled();
  });
});

describe('Composer streaming 中禁止提交', () => {
  it('streaming 时发送按钮消失，换成停止按钮', () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    render(<Composer />);
    expect(screen.queryByTestId('pi-send')).toBeNull();
    expect(screen.getByTestId('pi-stop')).toBeInTheDocument();
  });

  it('streaming 时按 Enter 不发 prompt，草稿留在输入框', async () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    const user = userEvent.setup();
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '再来一条{Enter}');
    expect(sendSpy).not.toHaveBeenCalled();
    expect(box).toHaveValue('再来一条');
  });

  it('streaming 结束（streamingTurnId 归 null）后恢复可发送', async () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    const user = userEvent.setup();
    const { rerender } = render(<Composer />);
    expect(screen.queryByTestId('pi-send')).toBeNull();

    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: null }));
    rerender(<Composer />);
    await user.type(screen.getByTestId('pi-prompt'), '接着聊{Enter}');
    expect(sendSpy).toHaveBeenCalledTimes(1);
  });

  it('停止按钮调用 abort', async () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    const user = userEvent.setup();
    render(<Composer />);
    await user.click(screen.getByTestId('pi-stop'));
    expect(abortSpy).toHaveBeenCalledTimes(1);
  });
});

describe('Composer 不可用状态', () => {
  it('未登记项目时输入框禁用并给出原因占位符', () => {
    snapshotSpy.mockReturnValue(stateWith({ activeProjectId: '' }));
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    expect(box).toBeDisabled();
    expect(box).toHaveAttribute('placeholder', '尚未登记项目，无法发送');
  });

  it('只读模式下输入框禁用，占位符说明服务端拒绝执行类请求', () => {
    snapshotSpy.mockReturnValue(stateWith({ readonly: true }));
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    expect(box).toBeDisabled();
    expect(box).toHaveAttribute('placeholder', '只读模式：服务端拒绝执行类请求');
  });

  it('正常态占位符提示 Enter 发送 / Shift+Enter 换行', () => {
    render(<Composer />);
    expect(screen.getByTestId('pi-prompt')).toHaveAttribute(
      'placeholder',
      '输入 prompt（Enter 发送，Shift+Enter 换行）',
    );
  });
});
