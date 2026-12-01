/**
 * `safeHref` 单测（评审 P1）。
 *
 * 这些用例是"可点击出口"的白名单前哨：只要有一条 `javascript:` 能从
 * `sanitizeHref` 里原样通过，Markdown 渲染就又多了一个脚本执行面。
 */
import { describe, expect, it } from 'vitest'

import { ALLOWED_PROTOCOLS, sanitizeHref } from '../src/lib/safeHref'

describe('sanitizeHref 放行名单内协议', () => {
  it('http / https', () => {
    expect(sanitizeHref('https://example.com/a?b=1#c')).toBe('https://example.com/a?b=1#c')
    expect(sanitizeHref('http://127.0.0.1:8787/health')).toBe('http://127.0.0.1:8787/health')
  })

  it('mailto / tel', () => {
    expect(sanitizeHref('mailto:a@b.co')).toBe('mailto:a@b.co')
    expect(sanitizeHref('tel:+8613800000000')).toBe('tel:+8613800000000')
  })

  it('大小写不敏感，但仍原样返回（不做归一化改写）', () => {
    expect(sanitizeHref('HTTPS://Example.COM/x')).toBe('HTTPS://Example.COM/x')
    expect(sanitizeHref('MailTo:a@b.co')).toBe('MailTo:a@b.co')
  })

  it('无协议的相对地址与锚点', () => {
    for (const value of ['#anchor', '/docs/a.md', './rel/path', '../up/path', '?q=1', '//cdn.example.com/x.js']) {
      expect(sanitizeHref(value)).toBe(value)
    }
  })

  it('前后空白被裁掉', () => {
    expect(sanitizeHref('  https://example.com  ')).toBe('https://example.com')
  })

  it('白名单常量本身不含需要拦截的协议', () => {
    for (const scheme of ['javascript:', 'data:', 'vbscript:', 'file:', 'blob:']) {
      expect(ALLOWED_PROTOCOLS as readonly string[]).not.toContain(scheme)
    }
  })
})

describe('sanitizeHref 拦下危险协议', () => {
  const blocked = [
    'javascript:alert(1)',
    'JavaScript:alert(1)',
    'JAVASCRIPT:alert(1)',
    ' javascript:alert(1)',
    'java\tscript:alert(1)',
    'java\nscript:alert(1)',
    'java\rscript:alert(1)',
    '\u0000javascript:alert(1)',
    'vbscript:msgbox(1)',
    'data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==',
    'file:///etc/passwd',
    'blob:https://example.com/not-a-real-blob',
    'chrome://settings',
    'about:blank',
  ]

  it.each(blocked)('%s 返回 null', (payload) => {
    expect(sanitizeHref(payload)).toBeNull()
  })

  it('空输入返回 null', () => {
    expect(sanitizeHref('')).toBeNull()
    expect(sanitizeHref('   ')).toBeNull()
    expect(sanitizeHref(null)).toBeNull()
    expect(sanitizeHref(undefined)).toBeNull()
  })

  it('纯控制字符返回 null', () => {
    expect(sanitizeHref('\u0000\t\n')).toBeNull()
  })
})
