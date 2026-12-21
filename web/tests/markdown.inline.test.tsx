import { describe, expect, it } from 'vitest';
import { render } from '@testing-library/react';
import { Markdown } from '../src/lib/markdown';

/**
 * 行内语法渲染的回归测试。
 *
 * 背景：行内渲染是递归的（粗体里还能有斜体、行内代码），早先的实现共用了一个
 * 模块级 /g 正则，内层扫完把 lastIndex 归零，外层 exec 于是从 0 重新命中同一片段，
 * 无限 push 直到进程 OOM。只测 parseMarkdown（块级）发现不了，必须真的渲染。
 *
 * 每个用例带 2 秒超时：一旦死循环复发，是超时失败而不是把跑测机器拖死。
 */

function html(text: string): string {
  const { container } = render(<Markdown text={text} />);
  return container.innerHTML;
}

const TIMEOUT = 2000;

describe('Markdown 行内语法', () => {
  it('粗体渲染成 strong', () => {
    expect(html('**完成**')).toContain('<strong>完成</strong>');
  }, TIMEOUT);

  it('下划线粗体同样生效', () => {
    expect(html('__重点__')).toContain('<strong>重点</strong>');
  }, TIMEOUT);

  it('斜体与删除线各自成标签', () => {
    expect(html('*偏移*')).toContain('<em>偏移</em>');
    expect(html('~~废弃~~')).toContain('<del>废弃</del>');
  }, TIMEOUT);

  it('粗体里嵌斜体：当前实现不认嵌套，但一个字都不吞、不死循环', () => {
    // 已知限制：粗体正则限定内部无 `*`，所以这里只有内部斜体生效，外层 `**` 留在正文。
    // 这条用例守的是"降级也要可读且不重复"——重复出现说明外层又命中了内层已消费的片段。
    const out = html('**真的很*重要*的结论**');
    expect(out).toContain('<em>');
    expect(out).toContain('真的很');
    expect(out).toContain('的结论');
    expect(out.split('重要').length).toBe(2);
  }, TIMEOUT);

  it('多个同类行内标记各渲染一次（不因全局状态错乱而重复）', () => {
    const out = html('**甲** 和 **乙** 还有 **丙**');
    expect(out.split('<strong>').length).toBe(4);
    expect(out).toContain('<strong>甲</strong>');
    expect(out).toContain('<strong>丙</strong>');
  }, TIMEOUT);

  it('旁边正文原样保留', () => {
    const out = html('前面 **中间** 后面');
    expect(out).toContain('前面');
    expect(out).toContain('后面');
  }, TIMEOUT);

  it('行内代码渲染成 code.md-code 且不再解析内部标记', () => {
    const out = html('`a **b** c`');
    expect(out).toContain('class="md-code"');
    expect(out).not.toContain('<strong>');
  }, TIMEOUT);

  it('行内公式降级为等宽原文', () => {
    expect(html('$E=mc^2$')).toContain('class="md-math"');
  }, TIMEOUT);

  it('安全链接可点击，危险协议只留文字不可点', () => {
    const safe = html('[文档](https://example.com/a)');
    expect(safe).toContain('href="https://example.com/a"');
    const bad = html('[点我](javascript:alert(1))');
    expect(bad).not.toContain('javascript:alert(1)"');
    expect(bad).toContain('md-link-blocked');
  }, TIMEOUT);

  it('流式时最后一段带光标，收尾后光标消失', () => {
    const { container, rerender } = render(<Markdown text="正在写" streaming />);
    expect(container.querySelector('.caret')).not.toBeNull();
    rerender(<Markdown text="正在写" />);
    expect(container.querySelector('.caret')).toBeNull();
  }, TIMEOUT);

  it('空文本流式时也出光标（等待首个 token 不至于界面死寂）', () => {
    const { container } = render(<Markdown text="" streaming />);
    expect(container.querySelector('.caret')).not.toBeNull();
  }, TIMEOUT);
});
