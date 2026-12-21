import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';

/**
 * 入口引导（main.tsx）：挂载 #root + 注册 service worker。
 *
 * 这段代码在别处都是行覆盖 0 的空白区，但它有两个「静默全废」的失败模式：
 * 一是 #root 缺失时直接抛错（页面上什么都看不到，控制台才有线索），
 * 二是 service worker 注册失败若不吞异常，会打断主流程。
 * 另外 SW 只在 load 之后注册、且只在安全上下文注册 —— 这条也要钉住，
 * 否则在纯 http 的局域网地址上会悄悄注册失败。
 */

let renderSpy: MockInstance;
let getElementSpy: MockInstance;
let registerSpy: MockInstance;
let loadHandlers: Array<() => void>;

/**
 * 派发 load 会连带触发前一个用例残留的匿名监听器（模块被 resetModules 重载过，
 * 但 window 上的旧回调不会自动解绑），所以这里改成自己收下注册的 load 回调再手动调用。
 */
function fireLoad(): void {
  for (const handler of loadHandlers) handler();
}

function mountRoot(): HTMLElement {
  const root = document.createElement('div');
  root.id = 'root';
  document.body.appendChild(root);
  return root;
}

function setSecureContext(secure: boolean): void {
  Object.defineProperty(window, 'isSecureContext', { value: secure, configurable: true });
}

beforeEach(() => {
  vi.resetModules();
  loadHandlers = [];
  const originalAdd = window.addEventListener.bind(window);
  // 只接管 'load'：把回调收进 loadHandlers（见 fireLoad），其余事件原样透传。
  // 这里必须保留 addEventListener 的真实重载签名，否则 spyOn 的类型对不上。
  vi.spyOn(window, 'addEventListener').mockImplementation(((...args: Parameters<typeof originalAdd>) => {
    const [type, handler] = args;
    if (type === 'load') loadHandlers.push(handler as unknown as () => void);
    else originalAdd(...args);
  }) as typeof window.addEventListener);
  document.body.innerHTML = '';
  renderSpy = vi.fn();
  registerSpy = vi.fn().mockResolvedValue({ scope: '/' });
  vi.doMock('react-dom/client', () => ({
    createRoot: vi.fn(() => ({ render: renderSpy, unmount: vi.fn() })),
  }));
  Object.defineProperty(navigator, 'serviceWorker', {
    value: { register: registerSpy },
    configurable: true,
  });
  getElementSpy = vi.spyOn(document, 'getElementById');
});

afterEach(() => {
  vi.doUnmock('react-dom/client');
  vi.restoreAllMocks();
  delete (navigator as unknown as Record<string, unknown>).serviceWorker;
  setSecureContext(true);
});

describe('main.tsx 挂载', () => {
  it('把 App 渲染进 #root', async () => {
    setSecureContext(true);
    mountRoot();
    await import('../src/main');
    expect(getElementSpy).toHaveBeenCalledWith('root');
    expect(renderSpy).toHaveBeenCalledTimes(1);
  });

  it('#root 缺失时立刻抛错，而不是留一片白屏', async () => {
    setSecureContext(true);
    await expect(import('../src/main')).rejects.toThrow('缺少 #root 挂载点');
    expect(renderSpy).not.toHaveBeenCalled();
  });
});

describe('main.tsx service worker', () => {
  it('load 之后才注册，避免和首屏抢带宽', async () => {
    setSecureContext(true);
    mountRoot();
    await import('../src/main');
    expect(registerSpy).not.toHaveBeenCalled();
    fireLoad();
    expect(registerSpy).toHaveBeenCalledWith('./sw.js');
  });

  it('非安全上下文不注册（纯 http 局域网上注定失败，不必报错）', async () => {
    setSecureContext(false);
    mountRoot();
    await import('../src/main');
    fireLoad();
    expect(registerSpy).not.toHaveBeenCalled();
  });

  it('注册失败被吞掉，不影响已挂载的界面', async () => {
    setSecureContext(true);
    registerSpy.mockRejectedValue(new Error('SecurityError'));
    mountRoot();
    await import('../src/main');
    expect(() => fireLoad()).not.toThrow();
    expect(renderSpy).toHaveBeenCalledTimes(1);
  });
});
