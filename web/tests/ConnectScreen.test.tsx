import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { ConnectScreen } from '../src/components/ConnectScreen';
import { appModel, type AppState, type PairRuntimeState } from '../src/state/model';

/**
 * 连接页：两种入网方式（地址 + token、一次性配对码）。
 *
 * 这是用户从手机第一次接触 PiMac 的唯一入口，出错就完全进不去。组件此前行覆盖 0，
 * 意味着「token 为空却放行」「地址没补协议」「配对码透传错位」这类问题都只能靠手测。
 * 这里钉住：必填校验、地址归一化、设备名兜底、忙态禁用，以及配对提示卡片的开合。
 */

const baseState: AppState = appModel.getSnapshot();

let snapshotSpy: MockInstance;
let connectSpy: MockInstance;
let claimSpy: MockInstance;
let requestSpy: MockInstance;
let clearSpy: MockInstance;

function idlePair(patch: Partial<PairRuntimeState> = {}): PairRuntimeState {
  return { phase: 'idle', message: '', ...patch };
}

function stateWith(patch: Partial<AppState>): AppState {
  return {
    ...baseState,
    connection: null,
    status: 'idle',
    statusDetail: '',
    pair: idlePair(),
    ...patch,
  } as AppState;
}

function renderWith(patch: Partial<AppState> = {}): void {
  snapshotSpy.mockReturnValue(stateWith(patch));
  render(<ConnectScreen />);
}

beforeEach(() => {
  localStorage.clear();
  snapshotSpy = vi.spyOn(appModel, 'getSnapshot');
  connectSpy = vi.spyOn(appModel, 'connect').mockImplementation(() => undefined);
  claimSpy = vi.spyOn(appModel, 'claimPairCode').mockResolvedValue();
  requestSpy = vi.spyOn(appModel, 'requestPairCode').mockResolvedValue();
  clearSpy = vi.spyOn(appModel, 'clearPairState').mockImplementation(() => undefined);
});

afterEach(() => {
  vi.restoreAllMocks();
});

describe('ConnectScreen 默认形态', () => {
  it('默认停在「地址 + Token」，只渲染 token 输入', () => {
    renderWith();
    expect(screen.getByTestId('pi-tab-token')).toHaveAttribute('aria-selected', 'true');
    expect(screen.getByTestId('pi-token')).toBeInTheDocument();
    expect(screen.queryByTestId('pi-pair-code')).toBeNull();
  });

  it('设备名默认 PiMac PWA（首次使用不必填）', () => {
    renderWith();
    expect(screen.getByPlaceholderText('PiMac PWA')).toHaveValue('PiMac PWA');
  });

  it('切到配对码模式后换成配对码输入，且出现「生成配对码」入口', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.click(screen.getByTestId('pi-tab-pair'));
    expect(screen.getByTestId('pi-pair-code')).toBeInTheDocument();
    expect(screen.queryByTestId('pi-token')).toBeNull();
    expect(screen.getByRole('button', { name: /在 Mac 端生成配对码/ })).toBeInTheDocument();
  });
});

describe('ConnectScreen token 方式', () => {
  it('token 为空时拦下并给出可操作提示，不发连接请求', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy).not.toHaveBeenCalled();
    expect(screen.getByText(/请填写 token/)).toBeInTheDocument();
  });

  it('只填空格也算没填', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.type(screen.getByTestId('pi-token'), '   ');
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy).not.toHaveBeenCalled();
  });

  it('填了 token 就带上地址与设备名发起连接，token 去空格', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.type(screen.getByTestId('pi-token'), ' tok-123 ');
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy).toHaveBeenCalledWith({
      baseUrl: window.location.origin,
      token: 'tok-123',
      deviceName: 'PiMac PWA',
    });
  });

  it('地址留空表示同源，不拼出空的 baseUrl', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.type(screen.getByTestId('pi-token'), 'tok');
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy.mock.calls[0][0].baseUrl).toBe(window.location.origin);
  });

  it('host:port 自动补 http://（用户不必记协议）', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.type(screen.getByTestId('pi-address'), '192.168.1.20:8787');
    await user.type(screen.getByTestId('pi-token'), 'tok');
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy.mock.calls[0][0].baseUrl).toBe('http://192.168.1.20:8787');
  });

  it('裸域名按 tailscale 习惯补 https://', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.type(screen.getByTestId('pi-address'), 'mac.tailnet.ts.net');
    await user.type(screen.getByTestId('pi-token'), 'tok');
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy.mock.calls[0][0].baseUrl).toBe('https://mac.tailnet.ts.net');
  });

  it('设备名清空后回落到默认名，不让空字符串进服务端', async () => {
    const user = userEvent.setup();
    renderWith();
    const device = screen.getByPlaceholderText('PiMac PWA');
    await user.clear(device);
    await user.type(screen.getByTestId('pi-token'), 'tok');
    await user.click(screen.getByTestId('pi-connect'));
    expect(connectSpy.mock.calls[0][0].deviceName).toBe('PiMac PWA');
  });

  it('错误提示在成功提交后被清掉（避免旧错误残留）', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.click(screen.getByTestId('pi-connect'));
    expect(screen.getByText(/请填写 token/)).toBeInTheDocument();
    await user.type(screen.getByTestId('pi-token'), 'tok');
    await user.click(screen.getByTestId('pi-connect'));
    expect(screen.queryByText(/请填写 token/)).toBeNull();
  });
});

describe('ConnectScreen 忙态', () => {
  it('连接中按钮禁用并改文案，防重复提交', () => {
    renderWith({ status: 'connecting' });
    expect(screen.getByTestId('pi-connect')).toBeDisabled();
    expect(screen.getByTestId('pi-connect')).toHaveTextContent('连接中…');
  });

  it('握手中同样禁用', () => {
    renderWith({ status: 'handshaking' });
    expect(screen.getByTestId('pi-connect')).toBeDisabled();
  });

  it('statusDetail 直接展示给用户（否则连不上只能是干等）', () => {
    renderWith({ statusDetail: 'token 校验失败：401' });
    expect(screen.getByText('token 校验失败：401')).toBeInTheDocument();
  });
});

describe('ConnectScreen 配对码方式', () => {
  it('配对码为空时拦下，不发请求', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.click(screen.getByTestId('pi-tab-pair'));
    await user.click(screen.getByTestId('pi-connect'));
    expect(claimSpy).not.toHaveBeenCalled();
    expect(screen.getByText(/请填写 Mac 端显示的一次性配对码/)).toBeInTheDocument();
  });

  it('填码提交后带归一化地址、码与设备名', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.click(screen.getByTestId('pi-tab-pair'));
    await user.type(screen.getByTestId('pi-address'), '127.0.0.1:8787');
    await user.type(screen.getByTestId('pi-pair-code'), ' 482913 ');
    await user.click(screen.getByTestId('pi-connect'));
    expect(claimSpy).toHaveBeenCalledWith('http://127.0.0.1:8787', '482913', 'PiMac PWA');
  });

  it('「生成配对码」只申请、不提交，且地址同样归一化', async () => {
    const user = userEvent.setup();
    renderWith();
    await user.click(screen.getByTestId('pi-tab-pair'));
    await user.type(screen.getByTestId('pi-address'), '192.168.1.20:8787');
    await user.click(screen.getByRole('button', { name: /生成配对码/ }));
    expect(requestSpy).toHaveBeenCalledWith('http://192.168.1.20:8787');
    expect(claimSpy).not.toHaveBeenCalled();
  });
});

describe('ConnectScreen 配对提示卡片', () => {
  it('无提示时不渲染卡片', () => {
    renderWith({ pair: idlePair() });
    expect(screen.queryByText('配对码', { selector: 'dt' })).toBeNull();
  });

  it('新码卡片展示码与过期时间', () => {
    renderWith({
      pair: idlePair({
        phase: 'waiting',
        message: '请在 Mac 上核对 4 位校验码',
        newCode: { code: '482913', expiresAt: 1766300000, pairingId: 'pair-1' } as never,
      }),
    });
    expect(screen.getByText('请在 Mac 上核对 4 位校验码')).toBeInTheDocument();
    expect(screen.getByText('482913')).toBeInTheDocument();
    expect(screen.getByText('配对码')).toBeInTheDocument();
  });

  it('失败态带 error 类，并可点「关闭提示」收敛', async () => {
    const user = userEvent.setup();
    renderWith({ pair: idlePair({ phase: 'failed', message: '配对失败：码已过期' }) });
    const note = screen.getByText('配对失败：码已过期').closest('div')!;
    expect(note.className).toContain('error');
    await user.click(screen.getByRole('button', { name: '关闭提示' }));
    expect(clearSpy).toHaveBeenCalledTimes(1);
  });

  it('等待中不给「关闭提示」按钮（此时关掉会丢轮询上下文）', () => {
    renderWith({ pair: idlePair({ phase: 'waiting', message: '等待 Mac 批准…' }) });
    expect(screen.queryByRole('button', { name: '关闭提示' })).toBeNull();
  });

  it('批准态也提供关闭入口', () => {
    renderWith({ pair: idlePair({ phase: 'approved', message: '已获得 token，正在连接…' }) });
    expect(screen.getByRole('button', { name: '关闭提示' })).toBeInTheDocument();
  });

  it('过期时间缺失时回落成占位符，不渲染 Invalid Date', () => {
    renderWith({
      pair: idlePair({ phase: 'waiting', message: 'x', newCode: { code: '111111' } as never }),
    });
    expect(screen.getByText('—')).toBeInTheDocument();
    expect(screen.queryByText(/Invalid Date/)).toBeNull();
  });
});
