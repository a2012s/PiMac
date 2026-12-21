/**
 * 崩溃通知去重 + Plan 开关按请求回滚的回归测试。
 *
 * 这两条都是验收报告点名的「跨帧才暴露」的缺陷：
 * - 崩溃时服务端连发 turn.ended(error) 与 pi.exit，两个分支都通知就会弹两条；
 * - Plan 开关是乐观更新，只有**这条**请求自己的 error 才能回滚它，
 *   否则任意一条无关错误都会把开关莫名打回去。
 */
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { AppModel, planModeRollbackTarget } from '../src/state/model';
import type { ServerFrame } from '../src/protocol';

interface SentNotification {
  title: string;
  body?: string;
}

let sent: SentNotification[] = [];

class FakeNotification {
  static permission: NotificationPermission = 'granted';
  static requestPermission = async (): Promise<NotificationPermission> => 'granted';
  constructor(title: string, options?: { body?: string }) {
    sent.push({ title, body: options?.body });
  }
}

beforeEach(() => {
  sent = [];
  vi.stubGlobal('Notification', FakeNotification);
  // notify 只在页面不可见时发：jsdom 的 document.hidden 默认 false，这里改成 true。
  Object.defineProperty(document, 'hidden', { value: true, configurable: true });
  // 帧处理里会顺带 refreshSessions / refreshInbox，全部给个空响应兜住。
  vi.stubGlobal('fetch', vi.fn(async () => new Response('{}', {
    status: 200,
    headers: { 'Content-Type': 'application/json' },
  })));
});

afterEach(() => {
  vi.unstubAllGlobals();
  Object.defineProperty(document, 'hidden', { value: false, configurable: true });
});

function frames(model: AppModel, list: ServerFrame[]): void {
  for (const frame of list) model.ingestFrame(frame);
}

function crashFrames(errorMessage: string): ServerFrame[] {
  return [
    { type: 'turn.started', turnId: 'turn-1' },
    { type: 'turn.ended', turnId: 'turn-1', status: 'error', error: { code: 'PI_EXIT', message: errorMessage } },
    { type: 'event', event: 'pi.exit', payload: { code: 1 } },
  ] as ServerFrame[];
}

function titles(): string[] {
  return sent.map((item) => item.title);
}

describe('崩溃通知去重', () => {
  it('turn.ended(error) 紧跟 pi.exit：只通知一次', () => {
    const model = new AppModel();
    frames(model, crashFrames('模型调用失败'));
    expect(titles()).toEqual(['PiMac 本轮出错']);
  });

  it('上一轮出过错，但新一轮开始后 pi.exit 仍要单独通知', () => {
    const model = new AppModel();
    frames(model, crashFrames('模型调用失败'));
    sent = [];
    // 用户重试成功进入下一轮，然后 pi 空闲态自己崩了：这不是「同一次崩溃的重复」。
    frames(model, [
      { type: 'turn.started', turnId: 'turn-2' },
      { type: 'event', event: 'pi.exit', payload: { code: 1 } },
    ] as ServerFrame[]);
    expect(titles()).toEqual(['PiMac 进程崩溃']);
  });

  it('正常结束的一轮不参与崩溃去重', () => {
    const model = new AppModel();
    frames(model, [
      { type: 'turn.started', turnId: 'turn-1' },
      { type: 'turn.ended', turnId: 'turn-1', status: 'done' },
    ] as ServerFrame[]);
    sent = [];
    frames(model, [{ type: 'event', event: 'pi.exit', payload: { code: 1 } }] as ServerFrame[]);
    expect(titles()).toEqual(['PiMac 进程崩溃']);
  });
});

describe('planModeRollbackTarget', () => {
  const pending = { value: true, requestId: 'plan-1' };

  it('只有 replyTo 命中这条请求时才回滚', () => {
    expect(planModeRollbackTarget(pending, 'plan-1')).toBe(false);
  });

  it('无关错误（别的请求或没有 replyTo）不回滚', () => {
    expect(planModeRollbackTarget(pending, 'prompt-2')).toBeNull();
    expect(planModeRollbackTarget(pending, undefined)).toBeNull();
  });

  it('没有乐观更新在挂时永不回滚', () => {
    expect(planModeRollbackTarget(null, 'plan-1')).toBeNull();
  });

  it('关开关失败时回滚成 true', () => {
    expect(planModeRollbackTarget({ value: false, requestId: 'plan-2' }, 'plan-2')).toBe(true);
  });
});
