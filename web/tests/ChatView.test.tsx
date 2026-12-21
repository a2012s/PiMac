import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ChatView } from '../src/components/ChatView';
import { appModel, type AppState, type ChatEntry, type ToolRun } from '../src/state/model';

/**
 * 对话区的渲染语义。
 *
 * 这块之前行覆盖 0，但它承载了「崩溃/报错提示」和「工具执行结果」两条主线：
 * 一旦 entry 字段（thinking / tools / usage / origin）渲染断了，用户看到的就是
 * 空白气泡，而门禁不会红。这里按 entry 形状逐个钉断言。
 */

const baseState: AppState = appModel.getSnapshot();

let snapshotSpy: MockInstance;

function entry(patch: Partial<ChatEntry>): ChatEntry {
  return {
    key: patch.key ?? 'k-1',
    role: patch.role ?? 'assistant',
    text: patch.text ?? '',
    thinking: patch.thinking ?? '',
    toolStream: patch.toolStream ?? '',
    tools: patch.tools ?? [],
    streaming: patch.streaming ?? false,
    at: patch.at ?? 1766300000,
    ...patch,
  } as ChatEntry;
}

function tool(patch: Partial<ToolRun>): ToolRun {
  return {
    toolCallId: patch.toolCallId ?? 'call-1',
    name: patch.name ?? 'read_file',
    phase: patch.phase ?? 'done',
    updatedAt: 1766300000,
    ...patch,
  } as ToolRun;
}

function renderChat(patch: Partial<AppState>): void {
  snapshotSpy.mockReturnValue({ ...baseState, ...patch });
  render(<ChatView />);
}

beforeEach(() => {
  snapshotSpy = vi.spyOn(appModel, 'getSnapshot');
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe('ChatView 空态', () => {
  it('没有项目时提示先去 Mac 端打开项目', () => {
    renderChat({ entries: [], activeProjectId: '', planMode: false });
    expect(screen.getByText('还没有对话内容。')).toBeInTheDocument();
    expect(screen.getByText(/当前 PiCore 尚未登记项目/)).toBeInTheDocument();
  });

  it('有项目时提示可以直接输入', () => {
    renderChat({ entries: [], activeProjectId: 'proj-1', planMode: false });
    expect(screen.getByText(/在下方输入第一句 prompt/)).toBeInTheDocument();
  });

  it('空态不显示会话错误提示', () => {
    renderChat({ entries: [], planMode: false });
    expect(screen.queryByText(/崩溃/)).toBeNull();
  });
});

describe('ChatView Plan 模式提示', () => {
  it('planMode 为 true 时常驻提示条', () => {
    renderChat({ entries: [], planMode: true });
    expect(screen.getByTestId('pi-chat-plan-hint')).toBeInTheDocument();
  });

  it('planMode 为 false 时没有提示条', () => {
    renderChat({ entries: [], planMode: false });
    expect(screen.queryByTestId('pi-chat-plan-hint')).toBeNull();
  });
});

describe('ChatView 消息条目', () => {
  it('本机来源的用户消息不打「来自」标签', () => {
    renderChat({ entries: [entry({ role: 'user', text: '看下 git status', origin: 'mac' })] });
    expect(screen.getByText('看下 git status')).toBeInTheDocument();
    expect(screen.queryByTitle(/来自/)).toBeNull();
  });

  it('别的端发来的用户消息标出处，避免看成自己说的', () => {
    renderChat({ entries: [entry({ role: 'user', text: '重启一下 runtime', origin: 'pwa', originLabel: '手机' })] });
    expect(screen.getByTitle('来自手机')).toHaveTextContent('来自手机');
  });

  it('来源没有展示名时回落到 origin 键', () => {
    renderChat({ entries: [entry({ role: 'user', text: 'hi', origin: 'cli' })] });
    expect(screen.getByTitle('来自cli')).toHaveTextContent('来自cli');
  });

  it('system 通知按 notice 区分样式（error 要能一眼看出是报错）', () => {
    renderChat({
      entries: [
        entry({ role: 'system', text: '本轮失败：进程崩了', notice: 'error' }),
        entry({ key: 'k-2', role: 'system', text: '已切换到新会话', notice: 'info' }),
      ],
    });
    expect(screen.getByText('本轮失败：进程崩了')).toHaveClass('error');
    expect(screen.getByText('已切换到新会话')).not.toHaveClass('error');
  });

  it('assistant 正文走 Markdown 渲染，流式时有光标', () => {
    renderChat({ entries: [entry({ text: '**完成**', streaming: true })] });
    expect(screen.getByText('完成').tagName).toBe('STRONG');
    expect(document.querySelector('.caret')).not.toBeNull();
  });

  it('模型与用量附在气泡尾部', () => {
    renderChat({
      entries: [
        entry({
          text: 'ok',
          model: 'claude-sonnet-4.5',
          usage: { input: 1200, output: 340, totalTokens: 1540 },
        }),
      ],
    });
    const usage = screen.getByTestId('pi-msg-usage');
    expect(within(usage).getByText('claude-sonnet-4.5')).toBeInTheDocument();
    expect(usage.textContent).toContain('1');
  });

  it('没有 model / usage 时不出用量条', () => {
    renderChat({ entries: [entry({ text: 'ok' })] });
    expect(screen.queryByTestId('pi-msg-usage')).toBeNull();
  });
});

describe('ChatView 工具与思考折叠', () => {
  it('工具行默认折叠，点开后展示参数与结果', async () => {
    const user = userEvent.setup();
    renderChat({
      entries: [
        entry({
          tools: [tool({ args: { path: 'a.ts' }, result: 'file body' })],
        }),
      ],
    });
    const head = screen.getByRole('button', { name: /read_file/ });
    expect(head).toHaveAttribute('aria-expanded', 'false');
    expect(screen.queryByText('file body')).toBeNull();
    await user.click(head);
    expect(head).toHaveAttribute('aria-expanded', 'true');
    expect(screen.getByText('参数')).toBeInTheDocument();
    expect(screen.getByText('结果')).toBeInTheDocument();
  });

  it('工具失败时展示错误块与「失败」徽章', async () => {
    const user = userEvent.setup();
    renderChat({
      entries: [entry({ tools: [tool({ phase: 'error', error: 'command not found' })] })],
    });
    expect(screen.getByText('失败')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: /read_file/ }));
    expect(screen.getByText('错误')).toBeInTheDocument();
    expect(screen.getByText('command not found')).toBeInTheDocument();
  });

  it('执行中的工具徽章是「执行中」', () => {
    renderChat({ entries: [entry({ tools: [tool({ phase: 'running' })] })] });
    expect(screen.getByText('执行中')).toBeInTheDocument();
  });

  it('超长工具结果按上限截断，不把整段塞进 DOM', async () => {
    const user = userEvent.setup();
    const long = 'x'.repeat(5000);
    renderChat({ entries: [entry({ tools: [tool({ result: long })] })] });
    await user.click(screen.getByRole('button', { name: /read_file/ }));
    const pre = screen.getByText(/…（已截断）$/);
    expect(pre.textContent).toContain('…（已截断）');
    expect(pre.textContent?.length).toBeLessThan(4100);
  });

  it('思考过程折叠展示，标记字符数', async () => {
    const user = userEvent.setup();
    renderChat({ entries: [entry({ thinking: '先看目录结构' })] });
    const head = screen.getByRole('button', { name: /思考过程/ });
    expect(screen.queryByText('先看目录结构')).toBeNull();
    await user.click(head);
    expect(screen.getByText('先看目录结构')).toBeInTheDocument();
  });

  it('toolStream 原样展示为等宽块', () => {
    renderChat({ entries: [entry({ toolStream: '$ ls -la' })] });
    expect(screen.getByText('$ ls -la')).toBeInTheDocument();
  });
});
