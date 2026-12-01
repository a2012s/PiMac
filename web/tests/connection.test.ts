import { beforeEach, describe, expect, it } from 'vitest'
import {
  clearConnection,
  httpUrl,
  loadConnection,
  normalizeBaseUrl,
  saveConnection,
  websocketUrl,
} from '../src/lib/connection'

beforeEach(() => localStorage.clear())

describe('normalizeBaseUrl', () => {
  it('留空时回落到当前页面同源', () => {
    expect(normalizeBaseUrl('   ')).toBe(window.location.origin)
  })

  it('host:port 补 http://（局域网桥接是明文）', () => {
    expect(normalizeBaseUrl('192.168.1.5:7788')).toBe('http://192.168.1.5:7788')
    expect(normalizeBaseUrl('localhost:7788')).toBe('http://localhost:7788')
  })

  it('不带端口的域名补 https://（tailscale serve 形态）', () => {
    expect(normalizeBaseUrl('pimac.tailnet.ts.net')).toBe('https://pimac.tailnet.ts.net')
  })

  it('已带协议则保留，并去掉尾部斜杠', () => {
    expect(normalizeBaseUrl('https://example.com/')).toBe('https://example.com')
    expect(normalizeBaseUrl('http://a.b:1/path//')).toBe('http://a.b:1/path')
  })
})

describe('websocketUrl', () => {
  it('http 换 ws 并拼 /api/ws，token 转义', () => {
    const url = websocketUrl('http://127.0.0.1:7788', 'a b&c')
    expect(url.startsWith('ws://127.0.0.1:7788/api/ws')).toBe(true)
    expect(url).toContain('token=a%20b%26c')
  })

  it('无 token 时不带 query', () => {
    expect(websocketUrl('http://127.0.0.1:7788', '')).not.toContain('token=')
  })

  it('baseUrl 带路径时保留路径前缀', () => {
    expect(websocketUrl('http://h:1/pimac', 't')).toContain('/pimac/api/ws')
  })
})

describe('httpUrl', () => {
  it('补前导斜杠，跳过 undefined 与空串', () => {
    const url = httpUrl('http://h:1', 'api/sessions', { limit: 5, skip: undefined, empty: '' })
    expect(url).toContain('/api/sessions')
    expect(url).toContain('limit=5')
    expect(url).not.toContain('skip=')
    expect(url).not.toContain('empty=')
  })
})

describe('连接持久化', () => {
  it('写入后可原样读回', () => {
    saveConnection({ baseUrl: 'http://h:1', token: 'tok', deviceName: 'iPhone' })
    expect(loadConnection()).toEqual({ baseUrl: 'http://h:1', token: 'tok', deviceName: 'iPhone' })
  })

  it('损坏的 JSON 不抛异常，按未配置处理', () => {
    localStorage.setItem('pimac.connection.v1', '{not json')
    expect(loadConnection()).toBeNull()
  })

  it('clear 之后读到 null', () => {
    saveConnection({ baseUrl: 'http://h:1', token: 't', deviceName: 'd' })
    clearConnection()
    expect(loadConnection()).toBeNull()
  })
})
