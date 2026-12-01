import { describe, expect, it } from 'vitest'
import { SeqLedger } from '../src/lib/ledger'

describe('SeqLedger 的去重与覆盖', () => {
  it('同 seq 重复到达返回 false，不再计数', () => {
    const ledger = new SeqLedger()
    expect(ledger.accept('m1', 1, '甲', 'text')).toBe(true)
    expect(ledger.accept('m1', 1, '甲', 'text')).toBe(false)
  })

  it('同 seq 内容变了视为修正，覆盖写', () => {
    const ledger = new SeqLedger()
    ledger.accept('m1', 2, '旧', 'text')
    expect(ledger.accept('m1', 2, '新', 'text')).toBe(true)
    expect(ledger.render('m1').text).toBe('新')
  })

  it('非法 seq / 空 messageId 一律拒绝', () => {
    const ledger = new SeqLedger()
    expect(ledger.accept('', 1, 'x', 'text')).toBe(false)
    expect(ledger.accept('m1', 0, 'x', 'text')).toBe(false)
    expect(ledger.accept('m1', NaN, 'x', 'text')).toBe(false)
  })
})

describe('SeqLedger 的重建', () => {
  it('按 seq 升序拼接，不按到达顺序', () => {
    const ledger = new SeqLedger()
    ledger.accept('m1', 2, '世界', 'text')
    ledger.accept('m1', 1, '你好', 'text')
    expect(ledger.render('m1').text).toBe('你好世界')
  })

  it('同 kind 合并成一段，换 kind 另起一段', () => {
    const ledger = new SeqLedger()
    ledger.accept('m1', 1, '想', 'thinking')
    ledger.accept('m1', 2, '话', 'text')
    const rendered = ledger.render('m1')
    expect(rendered.parts.map((p) => p.kind)).toEqual(['thinking', 'text'])
    expect(rendered.thinking).toBe('想')
    expect(rendered.text).toBe('话')
  })

  it('开头有缺口时 offset 暴露缺口长度', () => {
    const ledger = new SeqLedger()
    ledger.accept('m1', 3, 'c', 'text')
    expect(ledger.render('m1').offset).toBe(2)
  })

  it('未知 message 返回空结构而不是抛错', () => {
    expect(new SeqLedger().render('nope')).toEqual({
      text: '', thinking: '', tool: '', parts: [], maxSeq: 0, offset: 0,
    })
  })
})

describe('SeqLedger 的续传水位', () => {
  it('lastSeq 必须是「连续到手的最大 seq」，中间有洞不能算', () => {
    const ledger = new SeqLedger()
    ledger.accept('m1', 1, 'a', 'text')
    ledger.accept('m1', 3, 'c', 'text')   // seq=2 缺失
    // 类注释写的是"只上报真正连续到手的最大 seq"：缺口之后的水位若报 3，
    // 服务端会认为 1..3 都到了，2 永远不会补发 → 正文静默缺一段。
    expect(ledger.lastSeqMap().m1).toBe(1)
  })
})
