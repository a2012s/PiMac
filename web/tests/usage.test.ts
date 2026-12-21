import { describe, expect, it } from 'vitest';
import {
  contextLabel,
  costValue,
  formatTokens,
  formatUsage,
  isContextHigh,
  sessionUsageTitle,
} from '../src/lib/usage';

describe('formatTokens', () => {
  it('空值返回空串，不输出 undefined', () => {
    expect(formatTokens(undefined)).toBe('');
    expect(formatTokens(null)).toBe('');
  });

  it('按量级缩写', () => {
    expect(formatTokens(512)).toBe('512');
    expect(formatTokens(1500)).toBe('1.5k');
    expect(formatTokens(2_300_000)).toBe('2.30M');
  });
});

describe('formatUsage / costValue', () => {
  it('cost 同时兼容数字与对象两种形态', () => {
    expect(costValue(0.12)).toBe(0.12);
    expect(costValue({ total: 0.5 })).toBe(0.5);
    expect(costValue(undefined)).toBeUndefined();
  });

  it('拼出单条消息用量摘要', () => {
    expect(formatUsage({ input: 1200, output: 300, cacheRead: 4000, cost: { total: 0.0123 } })).toBe(
      '入 1.2k · 出 300 · 缓存 4.0k · $0.0123',
    );
    expect(formatUsage(undefined)).toBe('');
  });
});

describe('上下文占用', () => {
  it('优先百分比，缺失时回退到 tokens / window', () => {
    expect(contextLabel({ type: 'usage.session', projectId: 'p', contextPercent: 42 })).toBe('42%');
    expect(
      contextLabel({ type: 'usage.session', projectId: 'p', contextTokens: 20000, contextWindow: 200000 }),
    ).toBe('20.0k / 200.0k');
    expect(contextLabel(null)).toBe('');
  });

  it('>= 80% 视为偏高', () => {
    expect(isContextHigh({ type: 'usage.session', projectId: 'p', contextPercent: 79 })).toBe(false);
    expect(isContextHigh({ type: 'usage.session', projectId: 'p', contextPercent: 80 })).toBe(true);
    expect(isContextHigh(undefined)).toBe(false);
  });

  it('悬浮明细包含累计输入/输出/缓存/成本', () => {
    const title = sessionUsageTitle({
      type: 'usage.session',
      projectId: 'p',
      contextTokens: 1000,
      contextWindow: 200000,
      usage: { input: 5000, output: 800, cacheRead: 2000, cost: 0.0345 },
    });
    expect(title).toContain('上下文 1.0k / 200.0k');
    expect(title).toContain('累计输入 5.0k');
    expect(title).toContain('累计输出 800');
    expect(title).toContain('缓存读 2.0k');
    expect(title).toContain('$0.0345');
  });
});
