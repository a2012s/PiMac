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

describe('Composer streaming 中追加指令（steer）', () => {
  it('streaming 时显示追加与停止按钮，不再显示发送按钮', () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    render(<Composer />);
    expect(screen.queryByTestId('pi-send')).toBeNull();
    expect(screen.getByTestId('pi-steer')).toBeInTheDocument();
    expect(screen.getByTestId('pi-stop')).toBeInTheDocument();
  });

  it('streaming 时按 Enter 走 steer（调用 sendPrompt），并清空草稿', async () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    const user = userEvent.setup();
    render(<Composer />);
    const box = screen.getByTestId('pi-prompt');
    await user.type(box, '补充一句{Enter}');
    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(sendSpy).toHaveBeenCalledWith('补充一句');
    expect(box).toHaveValue('');
  });

  it('streaming 时「追加」按钮调用 sendPrompt，空输入禁用', async () => {
    snapshotSpy.mockReturnValue(stateWith({ streamingTurnId: 'turn-1' }));
    const user = userEvent.setup();
    render(<Composer />);
    expect(screen.getByTestId('pi-steer')).toBeDisabled();
    await user.type(screen.getByTestId('pi-prompt'), '继续');
    await user.click(screen.getByTestId('pi-steer'));
    expect(sendSpy).toHaveBeenCalledWith('继续');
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

describe('Composer 运行态控制（模型 / 思考 / Plan / 重试 / 上下文）', () => {
  it('切换模型调用 selectModel(provider, id)', async () => {
    const selectSpy = vi.spyOn(appModel, 'selectModel').mockReturnValue(true);
    snapshotSpy.mockReturnValue(
      stateWith({
        availableModels: [
          { id: 'claude-sonnet', provider: 'anthropic', name: 'Sonnet' },
          { id: 'gpt-5', provider: 'openai', name: 'GPT-5' },
        ],
        sessionState: {
          type: 'session.state',
          projectId: 'proj-1',
          sessionId: 's-1',
          provider: 'anthropic',
          modelId: 'claude-sonnet',
          thinkingLevel: 'medium',
        },
      }),
    );
    const user = userEvent.setup();
    render(<Composer />);
    const select = screen.getByTestId('pi-model');
    await user.selectOptions(select, 'openai::gpt-5');
    expect(selectSpy).toHaveBeenCalledWith('openai', 'gpt-5');
    selectSpy.mockRestore();
  });

  it('切换思考等级调用 setThinkingLevel', async () => {
    const thinkSpy = vi.spyOn(appModel, 'setThinkingLevel').mockReturnValue(true);
    snapshotSpy.mockReturnValue(
      stateWith({
        sessionState: {
          type: 'session.state',
          projectId: 'proj-1',
          sessionId: 's-1',
          thinkingLevel: 'medium',
        },
      }),
    );
    const user = userEvent.setup();
    render(<Composer />);
    await user.selectOptions(screen.getByTestId('pi-thinking'), 'high');
    expect(thinkSpy).toHaveBeenCalledWith('high');
    thinkSpy.mockRestore();
  });

  it('勾选 Plan 开关调用 setPlanMode(true) 并显示提示条', async () => {
    const planSpy = vi.spyOn(appModel, 'setPlanMode').mockReturnValue(true);
    const user = userEvent.setup();
    const { rerender } = render(<Composer />);
    await user.click(screen.getByTestId('pi-plan-toggle'));
    expect(planSpy).toHaveBeenCalledWith(true);
    planSpy.mockRestore();

    snapshotSpy.mockReturnValue(stateWith({ planMode: true }));
    rerender(<Composer />);
    expect(screen.getByTestId('pi-plan-banner')).toBeInTheDocument();
  });

  it('上一轮出错后可点击「重试本轮」', async () => {
    const retrySpy = vi.spyOn(appModel, 'retryLastTurn').mockReturnValue(true);
    snapshotSpy.mockReturnValue(stateWith({ canRetryLastTurn: true }));
    const user = userEvent.setup();
    render(<Composer />);
    expect(screen.getByTestId('pi-retry-banner')).toBeInTheDocument();
    await user.click(screen.getByTestId('pi-retry'));
    expect(retrySpy).toHaveBeenCalledTimes(1);
    retrySpy.mockRestore();
  });

  it('上下文占用 >= 80% 显示预警样式与百分比', () => {
    snapshotSpy.mockReturnValue(
      stateWith({
        sessionUsage: {
          type: 'usage.session',
          projectId: 'proj-1',
          contextPercent: 86,
          contextTokens: 172000,
          contextWindow: 200000,
        },
      }),
    );
    render(<Composer />);
    const chip = screen.getByTestId('pi-context');
    expect(chip).toHaveTextContent('86%');
    expect(chip.className).toContain('warn');
  });

  it('压缩按钮调用 compactSession，只读时禁用', async () => {
    const compactSpy = vi.spyOn(appModel, 'compactSession').mockImplementation(() => undefined);
    const user = userEvent.setup();
    const { rerender } = render(<Composer />);
    await user.click(screen.getByTestId('pi-compact'));
    expect(compactSpy).toHaveBeenCalledTimes(1);

    snapshotSpy.mockReturnValue(stateWith({ readonly: true }));
    rerender(<Composer />);
    expect(screen.getByTestId('pi-compact')).toBeDisabled();
    compactSpy.mockRestore();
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
