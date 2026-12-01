import { describe, expect, it } from 'vitest'
import { parseMarkdown } from '../src/lib/markdown'

type Block = { kind: string; [k: string]: unknown }

const kinds = (src: string) => (parseMarkdown(src) as Block[]).map((b) => b.kind)

describe('parseMarkdown 块级解析', () => {
  it('标题按 # 数量分级', () => {
    const blocks = parseMarkdown('## 二级') as Block[]
    expect(blocks[0]).toMatchObject({ kind: 'heading', level: 2, text: '二级' })
  })

  it('围栏代码块保留语言与原文', () => {
    const blocks = parseMarkdown('```ts\nconst a = 1\n```') as Block[]
    expect(blocks[0]).toMatchObject({ kind: 'code', lang: 'ts', text: 'const a = 1' })
  })

  it('未闭合围栏整段降级为等宽文本，内容一字不丢', () => {
    // 实现选择：没有闭合围栏时无法判断代码在哪结束，所以整段（到文末）按原文等宽呈现。
    // 这比"猜一个结束点"安全：内容不会被切掉，只是排版降级。
    const blocks = parseMarkdown('```ts\nconst a = 1\n\n后面还有正文') as Block[]
    expect(blocks[0].kind).toBe('mono')
    expect(blocks[0].text).toContain('后面还有正文')
  })

  it('$$ 块公式渲染为等宽原文（评审 B6：不做 KaTeX）', () => {
    expect(kinds('$$\nE=mc^2\n$$')).toContain('math')
  })

  it('无序与有序列表分别识别', () => {
    const ul = parseMarkdown('- 甲\n- 乙') as Block[]
    expect(ul[0]).toMatchObject({ kind: 'list', ordered: false })
    const ol = parseMarkdown('1. 甲\n2. 乙') as Block[]
    expect(ol[0]).toMatchObject({ kind: 'list', ordered: true })
  })

  it('CRLF 输入与 LF 输入结果一致', () => {
    expect(parseMarkdown('# 标题\r\n正文')).toEqual(parseMarkdown('# 标题\n正文'))
  })
})
