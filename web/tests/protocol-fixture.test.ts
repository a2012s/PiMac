/**
 * 三端共用协议样例（`protocol/fixtures/messages.json`）在 Web 端的契约测试。
 *
 * 目标：让 `protocol/bridge.schema.json` 的真源地位在手机端被真实守住 ——
 * 样例由 `scripts/gen-protocol-fixtures.mjs` 从 schema 生成，与 macos / picore
 * 读的是**同一份**文件；这里把样例原样喂给真实的收包链路
 * （`bridge/client.ts` 的 `socket.onmessage` → JSON.parse → `onFrame`），
 * 断言字段被正确读出，并按 `protocol.ts` 已声明的容忍策略验证未知字段不崩。
 *
 * 刻意不做 TS 源码字段与 schema 的文本比对：`protocol.ts` 只声明手机端真正
 * 消费的字段、显式容忍未知字段，全量比对必然误报。
 */

import { readFileSync } from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { BridgeClient } from '../src/bridge/client'
import { loadConnection, saveConnection, websocketUrl } from '../src/lib/connection'
import type { ServerFrame } from '../src/protocol'

interface FixtureDoc {
  schema: string
  protocolVersion: string
  fixtureCount: number
  fixtures: Record<string, Record<string, unknown>>
}

/** 直接读仓库里的同一份样例（不复制、不内联）。 */
// 注意：Vite 会把 `new URL('相对路径', import.meta.url)` 改写成开发服务器地址，
// 所以这里先用 fileURLToPath 拿到真实的目录再拼路径，保证读到的是仓库里的文件。
const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url))
const FIXTURE_PATH = path.resolve(TESTS_DIR, '../../protocol/fixtures/messages.json')
const doc = JSON.parse(readFileSync(FIXTURE_PATH, 'utf8')) as FixtureDoc

const UI_PAYLOAD_KINDS = ['select', 'confirm', 'input', 'editor'] as const

/** jsdom 里不真的建连接：只记录实例、手动触发事件。 */
class FakeWebSocket {
  static readonly CONNECTING = 0
  static readonly OPEN = 1
  static readonly CLOSING = 2
  static readonly CLOSED = 3
  static instances: FakeWebSocket[] = []

  readyState = FakeWebSocket.CONNECTING
  sent: string[] = []
  onopen: (() => void) | null = null
  onmessage: ((event: { data: string }) => void) | null = null
  onerror: (() => void) | null = null
  onclose: (() => void) | null = null

  constructor(readonly url: string) {
    FakeWebSocket.instances.push(this)
  }

  send(data: string): void {
    this.sent.push(data)
  }

  close(): void {
    this.readyState = FakeWebSocket.CLOSED
  }

  /** 测试驱动：模拟连接建立。 */
  fireOpen(): void {
    this.readyState = FakeWebSocket.OPEN
    this.onopen?.()
  }

  /** 测试驱动：模拟服务端下发一帧。 */
  deliver(frame: unknown): void {
    this.onmessage?.({ data: JSON.stringify(frame) })
  }
}

let client: BridgeClient | null = null
let frames: ServerFrame[] = []

function startClient(): FakeWebSocket {
  const connection = { baseUrl: 'http://192.168.1.5:7788', token: 'fixture-token', deviceName: 'fixture-device' }
  saveConnection(connection)
  const loaded = loadConnection()
  expect(loaded).not.toBeNull()

  frames = []
  client = new BridgeClient(loaded!, {
    onFrame: (frame) => frames.push(frame),
    onStatus: () => {},
    lastSeq: () => ({}),
    projectId: () => undefined,
    turnId: () => undefined,
  })
  client.start()

  const socket = FakeWebSocket.instances[FakeWebSocket.instances.length - 1]
  expect(socket.url).toBe(websocketUrl(loaded!.baseUrl, loaded!.token))
  socket.fireOpen()
  // 握手成功后才算 connected；否则 client.connected 一直为 false
  socket.deliver(doc.fixtures['hello.ack'])
  expect(client.connected).toBe(true)
  return socket
}

beforeEach(() => {
  localStorage.clear()
  FakeWebSocket.instances = []
  vi.stubGlobal('WebSocket', FakeWebSocket as unknown as typeof WebSocket)
})

afterEach(() => {
  client?.stop()
  client = null
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

describe('协议样例文件', () => {
  it('来自 protocol/bridge.schema.json，且条数与声明一致', () => {
    expect(doc.schema).toBe('protocol/bridge.schema.json')
    expect(doc.protocolVersion).toBe('1.0')
    expect(doc.fixtureCount).toBe(Object.keys(doc.fixtures).length)
    expect(Object.keys(doc.fixtures).length).toBeGreaterThan(30)
    expect(FIXTURE_PATH.endsWith('protocol/fixtures/messages.json')).toBe(true)
  })

  it('每条样例都带 envelope.type 与 id', () => {
    for (const [name, message] of Object.entries(doc.fixtures)) {
      expect(typeof message.type, `${name}: type 缺失`).toBe('string')
      expect((message.type as string).length).toBeGreaterThan(0)
      expect(typeof message.id, `${name}: envelope.id 缺失`).toBe('string')
    }
  })
})

describe('收包链路按 type 分发样例', () => {
  it('每条样例经 connection → client 后 type 与样例一致', () => {
    const socket = startClient()
    const names = Object.keys(doc.fixtures).sort()

    let delivered = 0
    for (const name of names) {
      frames = []
      socket.deliver(doc.fixtures[name])
      expect(frames.length, `${name}: 未产生 frame`).toBe(1)
      const frame = frames[0]
      expect(frame.type, `${name}: type 分发错误`).toBe(doc.fixtures[name].type)
      delivered += 1
    }
    expect(delivered).toBe(names.length)
  })

  it('stream.delta 的消费字段被正确读出', () => {
    const socket = startClient()
    frames = []
    socket.deliver(doc.fixtures['stream.delta'])

    const frame = frames[0] as { type: string; projectId: string; turnId: string; messageId: string; seq: number; text: string; kind: string }
    expect(frame.type).toBe('stream.delta')
    expect(frame.projectId).toBe(doc.fixtures['stream.delta'].projectId)
    expect(frame.turnId).toBe(doc.fixtures['stream.delta'].turnId)
    expect(frame.messageId).toBe(doc.fixtures['stream.delta'].messageId)
    expect(frame.seq).toBe(doc.fixtures['stream.delta'].seq)
    expect(typeof frame.seq).toBe('number')
    expect(frame.seq).toBeGreaterThanOrEqual(1)
    expect(frame.text).toBe(doc.fixtures['stream.delta'].text)
    expect(frame.text.length).toBeGreaterThan(0)
    expect(['text', 'thinking', 'tool']).toContain(frame.kind)
  })

  it('stream.resend 的补发片段被完整读出', () => {
    const socket = startClient()
    frames = []
    socket.deliver(doc.fixtures['stream.resend'])

    const frame = frames[0] as { type: string; fromSeq: number; deltas: Array<{ seq: number; text: string; kind: string }> }
    expect(frame.type).toBe('stream.resend')
    expect(frame.fromSeq).toBeGreaterThanOrEqual(0)
    expect(Array.isArray(frame.deltas)).toBe(true)
    expect(frame.deltas.length).toBeGreaterThan(0)
    expect(frame.deltas[0].seq).toBeGreaterThanOrEqual(1)
    expect(frame.deltas[0].text.length).toBeGreaterThan(0)
  })

  it('ui.request 的四种载荷都能被读出并区分 kind', () => {
    const socket = startClient()
    const variants = Object.keys(doc.fixtures).filter((name) => name === 'ui.request' || name.startsWith('ui.request/'))
    expect(variants.length).toBe(UI_PAYLOAD_KINDS.length)

    const kinds = new Set<string>()
    for (const name of variants.sort()) {
      frames = []
      socket.deliver(doc.fixtures[name])
      const frame = frames[0] as { type: string; permissionId: string; createdAt: number; deadlineAt: number; payload: { kind: string; title: string } }
      expect(frame.type).toBe('ui.request')
      expect(frame.permissionId.length).toBeGreaterThan(0)
      expect(typeof frame.createdAt).toBe('number')
      expect(typeof frame.deadlineAt).toBe('number')
      expect(frame.payload.title.length).toBeGreaterThan(0)

      const expected = name === 'ui.request' ? 'select' : name.split('/')[1]
      expect(frame.payload.kind).toBe(expected)
      kinds.add(frame.payload.kind)
    }
    expect([...kinds].sort()).toEqual([...UI_PAYLOAD_KINDS].sort())
  })

  it('error / turn.ended / event / session.created 的关键字段被读出', () => {
    const socket = startClient()

    frames = []
    socket.deliver(doc.fixtures['error'])
    const errorFrame = frames[0] as { type: string; error: { code: string; message: string } }
    expect(errorFrame.type).toBe('error')
    expect(errorFrame.error.code.length).toBeGreaterThan(0)

    frames = []
    socket.deliver(doc.fixtures['turn.ended'])
    const ended = frames[0] as { type: string; turnId: string; status: string }
    expect(ended.turnId.length).toBeGreaterThan(0)
    expect(['done', 'aborted', 'error']).toContain(ended.status)

    frames = []
    socket.deliver(doc.fixtures['event'])
    const eventFrame = frames[0] as { type: string; event: string }
    expect(eventFrame.event.length).toBeGreaterThan(0)

    frames = []
    socket.deliver(doc.fixtures['session.created'])
    const created = frames[0] as { type: string; sessionId: string }
    expect(created.sessionId.length).toBeGreaterThan(0)
  })
})

describe('容忍策略（protocol.ts 已声明：只声明消费字段，未知字段一律容忍）', () => {
  it('消息多一个未知字段时不崩溃，已有字段仍然正确', () => {
    const socket = startClient()
    const base = doc.fixtures['stream.delta']
    frames = []
    socket.deliver({ ...base, futureField: { nested: true }, protocolExtension: [1, 2, 3] })

    expect(frames.length).toBe(1)
    const frame = frames[0] as { type: string; seq: number; text: string }
    expect(frame.type).toBe('stream.delta')
    expect(frame.seq).toBe(base.seq)
    expect(frame.text).toBe(base.text)
  })

  it('payload 内多一个未知字段时 ui.request 仍可分发出 kind', () => {
    const socket = startClient()
    const base = doc.fixtures['ui.request/confirm']
    const payload = { ...(base.payload as Record<string, unknown>), futureOption: 'x' }
    frames = []
    socket.deliver({ ...base, payload })

    const frame = frames[0] as { type: string; payload: { kind: string } }
    expect(frame.type).toBe('ui.request')
    expect(frame.payload.kind).toBe('confirm')
  })

  it('未知 type 原样交给调用方降级，不抛异常（不做猜测性解析）', () => {
    const socket = startClient()
    frames = []
    expect(() => socket.deliver({ type: 'future.message', id: 'fx-unknown', payload: {} })).not.toThrow()
    expect(frames.length).toBe(1)
    expect(frames[0].type).toBe('future.message')
  })

  it('connection.ts 的存储解析同样容忍未知字段', () => {
    localStorage.setItem(
      'pimac.connection.v1',
      JSON.stringify({ baseUrl: 'http://10.0.0.2:7788', token: 't', deviceName: 'd', futureField: 1 }),
    )
    const loaded = loadConnection()
    expect(loaded).toEqual({ baseUrl: 'http://10.0.0.2:7788', token: 't', deviceName: 'd' })
  })
})
