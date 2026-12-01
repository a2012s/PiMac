import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { PermissionCard } from '../src/components/PermissionCard';
import { appModel, type PermissionState } from '../src/state/model';
import type { UiPayload, UiRequest } from '../src/protocol';

/**
 * 权限审批卡的安全语义测试。
 *
 * 这张卡是"人在环路"的唯一入口，出错的方式都很贵：改写了选项文案会让
 * 服务端 validate_decision 校验失败（用户点了却提示非法），默认项选错等于
 * 替用户做了不该做的决定，回调重复触发会把同一决策提交两次。所以这里只测
 * 这几件事，不去追样式细节。
 */

let answerSpy: MockInstance;
const PERM = 'perm-1';

function makeState(payload: UiPayload, patch: Partial<UiRequest> = {}, state: Partial<PermissionState> = {}): PermissionState {
  const request: UiRequest = {
    type: 'ui.request',
    permissionId: PERM,
    projectId: 'proj-1',
    createdAt: Math.floor(Date.now() / 1000),
    deadlineAt: Math.floor(Date.now() / 1000) + 120,
    payload,
    ...patch,
  };
  return { request, ...state };
}

/** 取选项按钮里 .option-text 的原始 textContent：不经 RTL 的空白归一化，才能验证"逐字" */
function rawOptionText(container: HTMLElement, index: number): string {
  const node = container.querySelector(`[data-testid="pi-option-${index}"] .option-text`);
  return node?.textContent ?? '';
}

beforeEach(() => {
  // 组件通过 appModel.answerPermission 提交决策；这里只记录调用，不碰网络层
  answerSpy = vi.spyOn(appModel, 'answerPermission').mockImplementation(() => undefined);
});

afterEach(() => {
  answerSpy.mockRestore();
});

describe('PermissionCard 选项文案逐字呈现', () => {
  it('四类 kind 的徽标用固定中文标签，未知 kind 落到"交互"', () => {
    const kinds: Array<[UiPayload['kind'], string]> = [
      ['select', '选择'],
      ['confirm', '确认'],
      ['input', '输入'],
      ['editor', '编辑'],
    ];
    for (const [kind, label] of kinds) {
      const payload: UiPayload =
        kind === 'select'
          ? { kind, title: 't', options: [{ value: 'a' }] }
          : kind === 'confirm'
            ? { kind, title: 't' }
            : kind === 'input'
              ? { kind, title: 't' }
              : { kind, title: 't' };
      const { unmount } = render(<PermissionCard state={makeState(payload)} />);
      expect(screen.getByText(label)).toBeInTheDocument();
      unmount();
    }
  });

  it('select 选项标签原样输出：空白、全角、大小写、标点都不改写', () => {
    const labels = ['允许一次（Allow once）', '  前后各留两个空格  ', 'Deny / 拒绝 ALLOW', 'Ａｌｌｏｗ 全角'];
    const { container } = render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: '请选择',
          options: labels.map((label, index) => ({ value: `v${index}`, label })),
        })}
      />,
    );
    labels.forEach((label, index) => {
      expect(rawOptionText(container, index)).toBe(label);
    });
  });

  it('label 缺失时回落 value，value 也空时才用"选项 N"占位', () => {
    const { container } = render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: 't',
          options: [{ value: 'fallback-value' }, { value: '' }],
        })}
      />,
    );
    expect(rawOptionText(container, 0)).toBe('fallback-value');
    expect(rawOptionText(container, 1)).toBe('选项 2');
  });

  it('confirm 的自定义按钮文案原样呈现，不做中文兜底', () => {
    render(
      <PermissionCard
        state={makeState({
          kind: 'confirm',
          title: '执行命令？',
          confirmLabel: 'Run: rm -rf build',
          cancelLabel: 'No, keep it',
        })}
      />,
    );
    expect(screen.getByRole('button', { name: 'Run: rm -rf build' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'No, keep it' })).toBeInTheDocument();
  });
});

describe('PermissionCard 默认选中项', () => {
  it('select 的 defaultIndex 是服务端指定的保守项，渲染时即为选中态', () => {
    const { container } = render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: 't',
          defaultIndex: 1,
          options: [{ value: 'allow', label: '允许' }, { value: 'deny', label: '拒绝' }, { value: 'ask', label: '再问' }],
        })}
      />,
    );
    expect(container.querySelector('[data-testid="pi-option-1"]')?.className).toContain('chosen');
    expect(container.querySelector('[data-testid="pi-option-0"]')?.className).not.toContain('chosen');
    expect(container.querySelector('[data-testid="pi-option-2"]')?.className).not.toContain('chosen');
  });

  it('未给 defaultIndex 时没有任何预选项（不替用户拿主意）', () => {
    const { container } = render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: 't',
          options: [{ value: 'allow', label: '允许' }, { value: 'deny', label: '拒绝' }],
        })}
      />,
    );
    expect(container.querySelectorAll('.option.chosen')).toHaveLength(0);
  });

  it('multiSelect 的 defaultIndex 以勾选态呈现，空选择时提交按钮禁用', () => {
    const { container } = render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: 't',
          multiSelect: true,
          defaultIndex: 0,
          options: [{ value: 'read', label: '读' }, { value: 'write', label: '写' }],
        })}
      />,
    );
    expect(container.querySelector('[data-testid="pi-option-0"]')?.textContent).toContain('☑');
    expect(container.querySelector('[data-testid="pi-option-1"]')?.textContent).toContain('☐');
    expect(screen.getByRole('button', { name: '提交所选（1）' })).toBeEnabled();
  });

  it('confirm 的 default=false 时把拒绝侧标为服务端建议的保守选项', () => {
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't', default: false })} />);
    expect(screen.getByText('服务端建议的保守选项：拒绝')).toBeInTheDocument();
  });

  it('confirm 的 default=true 时提示指向确认侧', () => {
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't', default: true })} />);
    expect(screen.getByText('服务端建议的保守选项：允许')).toBeInTheDocument();
  });

  it('confirm 未给 default 时不出现建议提示', () => {
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't' })} />);
    expect(screen.queryByText(/服务端建议的保守选项/)).toBeNull();
  });
});

describe('PermissionCard approve/deny 只触发一次', () => {
  it('approve 一次点击只产生一次应答，回传 confirmLabel 原文', async () => {
    const user = userEvent.setup();
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't', confirmLabel: '允许' })} />);
    await user.click(screen.getByRole('button', { name: '允许' }));
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, true, '允许');
  });

  it('deny 一次点击只产生一次应答，回传 cancelLabel 原文', async () => {
    const user = userEvent.setup();
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't', confirmLabel: '允许', cancelLabel: '拒绝' })} />);
    await user.click(screen.getByRole('button', { name: '拒绝' }));
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, false, '拒绝');
  });

  it('已决态（answeredLabel）只显示结果，不再暴露可点击的应答按钮', () => {
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't' }, {}, { answeredLabel: '允许' })} />);
    expect(screen.getByText('允许', { selector: 'strong' })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: '允许' })).toBeNull();
    expect(screen.queryByRole('button', { name: '拒绝' })).toBeNull();
    expect(screen.queryByRole('button', { name: '取消本次交互' })).toBeNull();
    expect(answerSpy).not.toHaveBeenCalled();
  });

  it('已决且 cancelled 时额外标注"（已取消）"', () => {
    render(
      <PermissionCard state={makeState({ kind: 'input', title: 't' }, {}, { answeredLabel: '取消', cancelled: true })} />,
    );
    const done = document.querySelector('.permission-done');
    expect(done?.textContent).toBe('已提交：取消（已取消）');
  });

  it('select 单选点击回传原始 option.value，不是显示文案', async () => {
    const user = userEvent.setup();
    render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: 't',
          options: [{ value: 'allow-once', label: '允许一次' }, { value: 'deny', label: '拒绝' }],
        })}
      />,
    );
    await user.click(screen.getByTestId('pi-option-0'));
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, 'allow-once', '允许一次');
  });

  it('multiSelect 只在点提交时回传一次，值是选中项 value 的数组', async () => {
    const user = userEvent.setup();
    render(
      <PermissionCard
        state={makeState({
          kind: 'select',
          title: 't',
          multiSelect: true,
          options: [{ value: 'read', label: '读' }, { value: 'write', label: '写' }],
        })}
      />,
    );
    await user.click(screen.getByTestId('pi-option-0'));
    await user.click(screen.getByTestId('pi-option-1'));
    expect(answerSpy).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: '提交所选（2）' }));
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, ['read', 'write'], '读、写');
  });

  it('取消按钮回传 null + cancelled=true', async () => {
    const user = userEvent.setup();
    render(<PermissionCard state={makeState({ kind: 'input', title: 't' })} />);
    await user.click(screen.getByRole('button', { name: '取消本次交互' }));
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, null, '取消', true);
  });
});

describe('PermissionCard 超时态禁用', () => {
  const expiredPatch = { deadlineAt: Math.floor(Date.now() / 1000) - 30 };

  it('deadlineAt 已过时显示"已超时"，confirm 两个按钮都禁用且点击无效', async () => {
    const user = userEvent.setup();
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't' }, expiredPatch)} />);
    expect(screen.getByText('已超时')).toBeInTheDocument();
    const allow = screen.getByRole('button', { name: '允许' });
    const deny = screen.getByRole('button', { name: '拒绝' });
    expect(allow).toBeDisabled();
    expect(deny).toBeDisabled();
    await user.click(allow);
    await user.click(deny);
    expect(answerSpy).not.toHaveBeenCalled();
  });

  it('超时态 select 选项禁用，连点两次也不产生应答', async () => {
    const user = userEvent.setup();
    const { container } = render(
      <PermissionCard
        state={makeState({ kind: 'select', title: 't', options: [{ value: 'allow', label: '允许' }] }, expiredPatch)}
      />,
    );
    const option = screen.getByTestId('pi-option-0');
    expect(option).toBeDisabled();
    await user.click(option);
    await user.dblClick(option);
    expect(answerSpy).not.toHaveBeenCalled();
    expect(container.querySelector('.countdown')?.className).toContain('expired');
  });

  it('超时态 input/editor 的提交与取消按钮全部禁用', () => {
    const { unmount } = render(
      <PermissionCard state={makeState({ kind: 'input', title: 't', default: 'preset' }, expiredPatch)} />,
    );
    expect(screen.getByRole('button', { name: '提交' })).toBeDisabled();
    expect(screen.getByRole('button', { name: '取消本次交互' })).toBeDisabled();
    unmount();

    render(<PermissionCard state={makeState({ kind: 'editor', title: 't', initialText: 'x' }, expiredPatch)} />);
    expect(screen.getByRole('button', { name: '提交编辑内容' })).toBeDisabled();
    expect(screen.getByRole('button', { name: '取消本次交互' })).toBeDisabled();
  });

  it('未超时的倒计时显示剩余秒数，不显示"已超时"', () => {
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't' }, { deadlineAt: Math.floor(Date.now() / 1000) + 60 })} />);
    expect(screen.queryByText('已超时')).toBeNull();
    expect(screen.getByText(/^\d+s$/)).toBeInTheDocument();
  });
});

describe('PermissionCard input / editor 提交约束', () => {
  it('input 默认值为空时提交按钮禁用，输入后可提交', async () => {
    const user = userEvent.setup();
    render(<PermissionCard state={makeState({ kind: 'input', title: 't', placeholder: '请输入分支名' })} />);
    const submit = screen.getByRole('button', { name: '提交' });
    expect(submit).toBeDisabled();
    await user.type(screen.getByPlaceholderText('请输入分支名'), 'feat/x');
    expect(submit).toBeEnabled();
    await user.click(submit);
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, 'feat/x', 'feat/x');
  });

  it('secret 输入用 password 类型渲染，提交时标签隐藏内容', async () => {
    const user = userEvent.setup();
    const { container } = render(<PermissionCard state={makeState({ kind: 'input', title: 't', secret: true })} />);
    const field = container.querySelector('input');
    expect(field).toHaveAttribute('type', 'password');
    expect(screen.getByText(/敏感输入/)).toBeInTheDocument();
    await user.type(field as HTMLInputElement, 'sk-123');
    await user.click(screen.getByRole('button', { name: '提交' }));
    expect(answerSpy).toHaveBeenCalledWith(PERM, 'sk-123', '已提交（内容隐藏）');
  });

  it('input 的默认值直接进输入框且占位符不改写', () => {
    render(<PermissionCard state={makeState({ kind: 'input', title: 't', default: 'main', placeholder: 'Paste token here' })} />);
    expect(screen.getByPlaceholderText('Paste token here')).toHaveValue('main');
  });

  it('editor 提交带上字符数标签，语言与字节上限原样提示', async () => {
    const user = userEvent.setup();
    render(
      <PermissionCard
        state={makeState({ kind: 'editor', title: 't', initialText: 'a\nb', language: 'python', maxBytes: 4096 })}
      />,
    );
    expect(screen.getByText('语言：python · 上限 4096 字节')).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: '提交编辑内容' }));
    expect(answerSpy).toHaveBeenCalledTimes(1);
    expect(answerSpy).toHaveBeenCalledWith(PERM, 'a\nb', '已提交 3 字符');
  });

  it('editor 未给 language 时回落 plaintext 文案（英文分支不加粗体样式）', () => {
    const { container } = render(<PermissionCard state={makeState({ kind: 'editor', title: 't' })} />);
    expect(screen.getByText('语言：plaintext')).toBeInTheDocument();
    expect(container.querySelector('textarea')?.className).not.toContain('mono');
  });

  it('explain 逐键展开，跳过空值', () => {
    render(
      <PermissionCard
        state={makeState({ kind: 'confirm', title: 't' }, { explain: { cwd: '/tmp/x', empty: '', none: null, nested: { a: 1 } } })}
      />,
    );
    const node = document.querySelector('.permission-explain');
    expect(node?.textContent).toBe('cwd: /tmp/x\nnested: {"a":1}');
  });

  it('explain 里不可序列化的值降级为占位文案，不让整张卡崩掉', () => {
    const circular: Record<string, unknown> = { name: 'loop' };
    circular.self = circular;
    render(<PermissionCard state={makeState({ kind: 'confirm', title: 't' }, { explain: { bad: circular } })} />);
    expect(document.querySelector('.permission-explain')?.textContent).toBe('bad: [无法序列化]');
  });

  it('未知 kind 走降级分支：徽标与标题都落到"交互"，不抛异常', () => {
    // 服务端将来加了新 kind，旧客户端必须还能把卡片渲染出来，而不是白屏
    const unknown = { kind: 'future-kind', title: '' } as unknown as UiPayload;
    const { container } = render(<PermissionCard state={makeState(unknown)} />);
    expect(screen.getByRole('heading', { name: '交互' })).toBeInTheDocument();
    expect(container.querySelector('.badge')?.textContent).toBe('交互');
    // 四类已知 body 都不匹配时落到 editor 分支，至少留下一个可见输入区
    expect(container.querySelector('textarea')).not.toBeNull();
  });

  it('payload.title 为空时用 kind 标签兜底，不出现空标题', () => {
    render(<PermissionCard state={makeState({ kind: 'confirm', title: '' })} />);
    expect(screen.getByRole('heading', { name: '确认' })).toBeInTheDocument();
  });
});
