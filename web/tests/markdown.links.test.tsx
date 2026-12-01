/**
 * Markdown 链接渲染的 XSS fixture（评审 P1）。
 *
 * 断言方式刻意不看 `sanitizeHref` 的实现细节，只看渲染结果：
 * 1. 危险协议不得产出任何 `<a href>`；
 * 2. 危险 URL 原文不得出现在 innerHTML 里（否则用户仍能复制粘贴到地址栏）；
 * 3. 正常链接必须照旧可点。
 */
import { describe, expect, it } from 'vitest'
import { render } from '@testing-library/react'

import { Markdown } from '../src/lib/markdown'

const renderMarkdown = (source: string) => render(<Markdown text={source} />).container

const DANGEROUS = [
  'javascript:alert(1)',
  'JaVaScRiPt:alert(1)',
  'javascript:void(0)',
  'javascript:alert%281%29',
  'data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==',
  'vbscript:msgbox(1)',
  'file:///etc/passwd',
]

describe('Markdown 链接：危险协议一律不出可点击出口', () => {
  it.each(DANGEROUS)('%s 不产生 a[href]', (payload) => {
    const container = renderMarkdown(`[点我](${payload})`)

    expect(container.querySelectorAll('a')).toHaveLength(0)
    // 原始 URL 不能被渲染成可复制的链接文本
    expect(container.innerHTML.toLowerCase()).not.toContain('javascript:')
    expect(container.innerHTML.toLowerCase()).not.toContain('data:text/html')
    expect(container.innerHTML.toLowerCase()).not.toContain('vbscript:')
    expect(container.innerHTML.toLowerCase()).not.toContain('file:///etc/passwd')
  })

  it('被拦截的链接仍保留可读文字，并标记为 blocked', () => {
    const container = renderMarkdown('[点我](javascript:alert(1))')

    const blocked = container.querySelector('.md-link-blocked')
    expect(blocked).not.toBeNull()
    expect(blocked).toHaveTextContent('点我')
    expect(blocked).toHaveAttribute('title', '已拦截不安全的链接协议')
  })

  it('正文里夹带危险链接时，其余文字不受影响', () => {
    const container = renderMarkdown('前文 [点我](javascript:alert(1)) 后文')

    expect(container.textContent).toContain('前文')
    expect(container.textContent).toContain('后文')
    expect(container.querySelectorAll('a')).toHaveLength(0)
  })

  it('行内代码里的 javascript: 照旧原样展示（不是链接）', () => {
    const container = renderMarkdown('示例 `javascript:alert(1)` 结束')

    expect(container.querySelectorAll('a')).toHaveLength(0)
    expect(container.querySelector('code')?.textContent).toBe('javascript:alert(1)')
  })
})

describe('Markdown 链接：正常协议照旧可点', () => {
  it.each([
    ['https://example.com/a?b=1', 'https://example.com/a?b=1'],
    ['http://127.0.0.1:8787/health', 'http://127.0.0.1:8787/health'],
    ['mailto:a@b.co', 'mailto:a@b.co'],
    ['tel:+8613800000000', 'tel:+8613800000000'],
    ['/docs/a.md', '/docs/a.md'],
    ['#anchor', '#anchor'],
  ])('%s 渲染为 a[href]', (payload, expected) => {
    const container = renderMarkdown(`[链接](${payload})`)
    const anchor = container.querySelector('a')

    expect(anchor).not.toBeNull()
    expect(anchor).toHaveAttribute('href', expected)
    expect(anchor).toHaveAttribute('rel', 'noreferrer noopener')
    expect(anchor).toHaveAttribute('target', '_blank')
  })

  it('同一段落里的正常链接与危险链接互不影响', () => {
    const container = renderMarkdown('[ok](https://example.com) 与 [bad](javascript:alert(1))')

    const anchors = container.querySelectorAll('a')
    expect(anchors).toHaveLength(1)
    expect(anchors[0]).toHaveAttribute('href', 'https://example.com')
    expect(container.querySelector('.md-link-blocked')).toHaveTextContent('bad')
  })
})
