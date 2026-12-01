import { describe, expect, it } from 'vitest'
import { transcriptToEntries } from '../src/state/model'

describe('transcriptToEntries', () => {
  it('字符串 content 直接作为正文', () => {
    const [entry] = transcriptToEntries([{ role: 'user', content: '你好' } as never])
    expect(entry.role).toBe('user')
    expect(entry.text).toBe('你好')
  })

  it('数组 content 的 text 片段按顺序拼接', () => {
    const [entry] = transcriptToEntries([
      { role: 'assistant', content: [{ type: 'text', text: '甲' }, { type: 'text', text: '乙' }] } as never,
    ])
    expect(entry.text).toBe('甲乙')
  })

  it('toolCall 与其 toolResult 按 id 配对', () => {
    const [entry] = transcriptToEntries([
      {
        role: 'assistant',
        content: [
          { type: 'toolCall', id: 'c1', name: 'bash', args: { cmd: 'ls' } },
          { type: 'toolResult', toolCallId: 'c1', result: 'ok' },
        ],
      } as never,
    ])
    expect(entry.tools).toHaveLength(1)
    expect(entry.tools[0]).toMatchObject({ toolCallId: 'c1', name: 'bash', result: 'ok', phase: 'done' })
  })

  it('unparsed 行转成 system 提示，不静默丢弃', () => {
    const [entry] = transcriptToEntries([{ type: 'unparsed', raw: '垃圾行' } as never])
    expect(entry.role).toBe('system')
    expect(entry.text).toContain('垃圾行')
    expect(entry.notice).toBe('info')
  })

  it('createdAt 秒级时间戳转毫秒', () => {
    const [entry] = transcriptToEntries([
      { role: 'user', content: 'x', createdAt: 1735689600 } as never,
    ])
    expect(entry.at).toBe(1735689600 * 1000)
  })

  it('未知角色与空行被跳过', () => {
    const entries = transcriptToEntries([
      null as never,
      { role: 'tool', content: 'x' } as never,
      { role: 'user', content: 'y' } as never,
    ])
    expect(entries).toHaveLength(1)
    expect(entries[0].text).toBe('y')
  })
})
