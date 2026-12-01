/**
 * WS 桥接客户端：握手、心跳、断线重连、按 lastSeq 续传。
 *
 * 设计要点（对齐 macos 端 ``BridgeClient`` 的行为，避免两端语义漂移）：
 * - 握手必须收到 ``hello.ack`` 才算连上，10s 超时按失败处理并重连；
 * - 重连不新建台账：``lastSeq`` 由调用方（模型层）提供，服务端据此补发缺口；
 * - 服务端主动下发 ``stream.resend`` 时原样交给模型层，不在客户端做文本拼接；
 * - 心跳每 15s 一次 ``ping``，40s 收不到任何帧即判定连接僵死，主动关闭触发重连。
 */

import { websocketUrl, type Connection } from '../lib/connection';
import type { ServerFrame } from '../protocol';

export type ConnStatus = 'idle' | 'connecting' | 'handshaking' | 'connected' | 'reconnecting' | 'closed';

export interface BridgeHandlers {
  onFrame: (frame: ServerFrame) => void;
  onStatus: (status: ConnStatus, detail?: string) => void;
  lastSeq: () => Record<string, number>;
  /** 断点续传必需的上下文：服务端只在 hello 带 projectId（+ turnId）时才补发缺口。 */
  projectId: () => string | undefined;
  turnId: () => string | undefined;
}

const HELLO_TIMEOUT_MS = 10_000;
const PING_INTERVAL_MS = 15_000;
const SILENCE_TIMEOUT_MS = 40_000;
const MAX_BACKOFF_MS = 8_000;

let idCounter = 0;

function nextId(prefix: string): string {
  idCounter += 1;
  return `${prefix}-${Date.now().toString(36)}-${idCounter}`;
}

export class BridgeClient {
  private socket: WebSocket | null = null;
  private helloAcked = false;
  /** 本次握手声明了 lastSeq，服务端应回 stream.resend 补发缺口。 */
  private pendingResend = false;
  private manualClose = false;
  private attempt = 0;
  private reconnectTimer: number | null = null;
  private helloTimer: number | null = null;
  private pingTimer: number | null = null;
  private lastFrameAt = 0;
  private readonly connection: Connection;
  private readonly handlers: BridgeHandlers;

  constructor(connection: Connection, handlers: BridgeHandlers) {
    this.connection = connection;
    this.handlers = handlers;
  }

  get connected(): boolean {
    return this.socket?.readyState === WebSocket.OPEN && this.helloAcked;
  }

  start(): void {
    this.manualClose = false;
    this.open('connecting');
  }

  stop(): void {
    this.manualClose = true;
    this.clearTimers();
    if (this.socket) {
      try {
        this.socket.close(1000, 'client-stop');
      } catch {
        // 已关闭，忽略。
      }
      this.socket = null;
    }
    this.helloAcked = false;
    this.handlers.onStatus('closed');
  }

  /** 强制重连（用户点“重试”时不用重新输入 token）。 */
  restart(): void {
    this.attempt = 0;
    this.stop();
    this.start();
  }

  send(frame: Record<string, unknown>): boolean {
    if (!this.socket || this.socket.readyState !== WebSocket.OPEN) return false;
    const payload = { ts: Date.now() / 1000, ...frame, id: (frame.id as string | undefined) ?? nextId(String(frame.type ?? 'msg')) };
    try {
      this.socket.send(JSON.stringify(payload));
      return true;
    } catch {
      return false;
    }
  }

  private open(status: ConnStatus): void {
    this.clearTimers();
    this.helloAcked = false;
    this.handlers.onStatus(status);
    let socket: WebSocket;
    try {
      socket = new WebSocket(websocketUrl(this.connection.baseUrl, this.connection.token));
    } catch (error) {
      this.handlers.onStatus('closed', `无法建立连接：${(error as Error).message}`);
      this.scheduleReconnect();
      return;
    }
    this.socket = socket;

    socket.onopen = () => {
      this.handlers.onStatus('handshaking');
      this.sendHello();
      this.helloTimer = window.setTimeout(() => {
        if (!this.helloAcked) {
          this.handlers.onStatus('reconnecting', '握手超时：10 秒内未收到 hello.ack');
          this.forceClose();
        }
      }, HELLO_TIMEOUT_MS);
    };

    socket.onmessage = (event: MessageEvent<string>) => {
      this.lastFrameAt = Date.now();
      if (typeof event.data !== 'string') return;
      let frame: ServerFrame;
      try {
        frame = JSON.parse(event.data) as ServerFrame;
      } catch {
        return;
      }
      if (frame.type === 'hello.ack') {
        this.helloAcked = true;
        this.attempt = 0;
        if (this.helloTimer !== null) {
          window.clearTimeout(this.helloTimer);
          this.helloTimer = null;
        }
        this.startHeartbeat();
        // 带 lastSeq 的重连由服务端回 stream.resend 补发缺口，横幅据此提示，避免"已连上但内容有洞"的错觉
        this.handlers.onStatus('connected', this.pendingResend ? '已重连，正在按 lastSeq 补发缺口' : undefined);
      }
      if (frame.type === 'stream.resend' || frame.type === 'stream.delta') this.pendingResend = false;
      this.handlers.onFrame(frame);
    };

    socket.onerror = () => {
      // 具体原因由 onclose 统一处理，避免双重重连。
    };

    socket.onclose = () => {
      this.helloAcked = false;
      this.clearTimers();
      if (this.manualClose) {
        this.handlers.onStatus('closed');
        return;
      }
      this.scheduleReconnect();
    };
  }

  private sendHello(): void {
    const capabilities = { stream: true, ui: true, fs: true, session: true, turn: true, git: true };
    const lastSeq = this.handlers.lastSeq();
    const projectId = this.handlers.projectId();
    const turnId = this.handlers.turnId();
    const hello: Record<string, unknown> = {
      type: 'hello',
      protocolVersion: '1.0',
      clientKind: 'pwa',
      clientVersion: 'pimac-web/1.0.0',
      deviceId: this.deviceId(),
      capabilities,
      lastSeq,
    };
    // 只有真正有缺口上下文时才带上，避免新建连接凭空声明项目/轮次
    if (projectId) hello.projectId = projectId;
    if (turnId) hello.turnId = turnId;
    this.pendingResend = Object.keys(lastSeq).length > 0 && Boolean(projectId);
    this.send(hello);
  }

  private deviceId(): string {
    const key = 'pimac.deviceId';
    try {
      const existing = window.localStorage.getItem(key);
      if (existing) return existing;
      const generated = `pwa-${Math.random().toString(36).slice(2, 10)}`;
      window.localStorage.setItem(key, generated);
      return generated;
    } catch {
      return 'pwa-anonymous';
    }
  }

  private startHeartbeat(): void {
    this.lastFrameAt = Date.now();
    this.pingTimer = window.setInterval(() => {
      if (Date.now() - this.lastFrameAt > SILENCE_TIMEOUT_MS) {
        this.forceClose();
        return;
      }
      this.send({ type: 'ping' });
    }, PING_INTERVAL_MS);
  }

  private forceClose(): void {
    const socket = this.socket;
    this.socket = null;
    this.helloAcked = false;
    if (socket) {
      socket.onclose = null;
      socket.onmessage = null;
      socket.onerror = null;
      try {
        socket.close(4000, 'client-timeout');
      } catch {
        // 忽略。
      }
    }
    this.scheduleReconnect();
  }

  private scheduleReconnect(): void {
    if (this.manualClose) return;
    this.clearTimers();
    this.attempt += 1;
    const base = Math.min(MAX_BACKOFF_MS, 500 * 2 ** (this.attempt - 1));
    const delay = Math.round(base * (0.8 + Math.random() * 0.4));
    this.handlers.onStatus('reconnecting', `${(delay / 1000).toFixed(1)} 秒后重连（第 ${this.attempt} 次）`);
    if (this.reconnectTimer !== null) window.clearTimeout(this.reconnectTimer);
    this.reconnectTimer = window.setTimeout(() => {
      this.reconnectTimer = null;
      this.open('reconnecting');
    }, delay);
  }

  private clearTimers(): void {
    if (this.reconnectTimer !== null) {
      window.clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.helloTimer !== null) {
      window.clearTimeout(this.helloTimer);
      this.helloTimer = null;
    }
    if (this.pingTimer !== null) {
      window.clearInterval(this.pingTimer);
      this.pingTimer = null;
    }
  }
}
