/**
 * 应用模型：把 WS/HTTP 的原始帧折叠成界面状态。
 *
 * 分层原则：
 * - ``BridgeClient`` 只管连接（握手/心跳/重连），不理解业务；
 * - ``SeqLedger`` 只管 seq 记账与正文重建；
 * - 本文件是唯一把二者拼成 ``entries``（对话流）、``permissions``（审批卡）的地方，
 *   组件只读状态、只调动作，不做协议解析。
 */

import { BridgeClient, type ConnStatus } from '../bridge/client';
import { clearConnection, saveConnection, type Connection } from '../lib/connection';
import { SeqLedger } from '../lib/ledger';
import {
  ApiError,
  fetchFilePreview,
  fetchFiles,
  fetchGitChanges,
  fetchGitDiff,
  fetchProjects,
  fetchSessions,
  fetchTranscript,
  pairClaim,
  pairNew,
  pairStatus,
  type FsEntry,
  type GitChange,
  type GitDiff,
  type PairNewPayload,
} from '../lib/http';
import type {
  HelloAck,
  ProjectInfo,
  ServerFrame,
  SessionSummary,
  StreamKind,
  TranscriptEntry,
  UiRequest,
} from '../protocol';

export interface ToolRun {
  toolCallId: string;
  name: string;
  args?: unknown;
  result?: unknown;
  error?: unknown;
  phase: 'running' | 'done' | 'error';
  updatedAt: number;
}

export interface ChatEntry {
  key: string;
  role: 'user' | 'assistant' | 'system';
  text: string;
  thinking: string;
  toolStream: string;
  tools: ToolRun[];
  streaming: boolean;
  messageId?: string;
  turnId?: string;
  notice?: 'error' | 'info';
  at: number;
}

export interface PermissionState {
  request: UiRequest;
  answeredLabel?: string;
  cancelled?: boolean;
}

export interface Toast {
  kind: 'error' | 'info';
  text: string;
}

export interface PairRuntimeState {
  phase: 'idle' | 'requesting' | 'claiming' | 'waiting' | 'approved' | 'failed';
  message: string;
  pairingId?: string;
  code?: string;
  verifyCode?: string;
  newCode?: PairNewPayload;
}

export interface AppState {
  connection: Connection | null;
  status: ConnStatus;
  statusDetail: string;
  ack: HelloAck | null;
  readonly: boolean;
  connectedAt: number | null;
  projects: ProjectInfo[];
  activeProjectId: string;
  sessions: SessionSummary[];
  sessionsLoading: boolean;
  activeSessionId: string;
  entries: ChatEntry[];
  permissions: Record<string, PermissionState>;
  streamingTurnId: string | null;
  sending: boolean;
  toast: Toast | null;
  sessionsOpen: boolean;
  filesOpen: boolean;
  filesPath: string;
  files: FsEntry[];
  filesLoading: boolean;
  filesError: string | null;
  filePreview: { path: string; text: string; mime: string; size: number; truncated: boolean } | null;
  changes: GitChange[];
  changesLoading: boolean;
  diff: GitDiff | null;
  diffPath: string;
  diffLoading: boolean;
  filesTab: 'files' | 'diff';
  pair: PairRuntimeState;
}

const initialState: AppState = {
  connection: null,
  status: 'idle',
  statusDetail: '',
  ack: null,
  readonly: false,
  connectedAt: null,
  projects: [],
  activeProjectId: '',
  sessions: [],
  sessionsLoading: false,
  activeSessionId: '',
  entries: [],
  permissions: {},
  streamingTurnId: null,
  sending: false,
  toast: null,
  sessionsOpen: false,
  filesOpen: false,
  filesPath: '',
  files: [],
  filesLoading: false,
  filesError: null,
  filePreview: null,
  changes: [],
  changesLoading: false,
  diff: null,
  diffPath: '',
  diffLoading: false,
  filesTab: 'files',
  pair: { phase: 'idle', message: '' },
};

const STREAM_KINDS: StreamKind[] = ['text', 'thinking', 'tool'];

function asStreamKind(value: unknown): StreamKind {
  return STREAM_KINDS.includes(value as StreamKind) ? (value as StreamKind) : 'text';
}

function describeError(error: unknown): string {
  if (error instanceof ApiError) return `${error.message}（${error.code}）`;
  if (error instanceof Error) return error.message;
  return String(error);
}

let entrySeq = 0;

function nextKey(prefix: string): string {
  entrySeq += 1;
  return `${prefix}-${entrySeq}`;
}

function textFromContent(content: unknown): { text: string; tools: { toolCallId: string; name: string; args?: unknown; result?: unknown }[] } {
  if (typeof content === 'string') return { text: content, tools: [] };
  if (!Array.isArray(content)) return { text: '', tools: [] };
  let text = '';
  const tools: { toolCallId: string; name: string; args?: unknown; result?: unknown }[] = [];
  for (const raw of content) {
    const part = raw as Record<string, unknown>;
    if (!part || typeof part !== 'object') continue;
    const type = String(part.type ?? '');
    if (type === 'text' && typeof part.text === 'string') {
      text += part.text;
    } else if (type === 'toolCall' || type === 'tool_call') {
      tools.push({
        toolCallId: String(part.id ?? part.toolCallId ?? nextKey('call')),
        name: String(part.name ?? 'tool'),
        args: part.args ?? part.arguments,
      });
    } else if (type === 'toolResult' || type === 'tool_result') {
      const id = String(part.toolCallId ?? part.id ?? '');
      const existing = tools.find((item) => item.toolCallId === id);
      if (existing) existing.result = part.result ?? part.content;
    } else if (typeof part.text === 'string') {
      text += part.text;
    }
  }
  return { text, tools };
}

export function transcriptToEntries(messages: TranscriptEntry[]): ChatEntry[] {
  const entries: ChatEntry[] = [];
  for (const message of messages) {
    if (!message || typeof message !== 'object') continue;
    const type = String(message.type ?? '');
    if (type === 'unparsed') {
      entries.push({
        key: nextKey('unparsed'),
        role: 'system',
        text: `无法解析的转录行：${String(message.raw ?? '').slice(0, 200)}`,
        thinking: '',
        toolStream: '',
        tools: [],
        streaming: false,
        notice: 'info',
        at: Date.now(),
      });
      continue;
    }
    const role = String(message.role ?? '');
    if (role !== 'user' && role !== 'assistant') continue;
    const { text, tools } = textFromContent(message.content);
    entries.push({
      key: nextKey(role),
      role,
      text,
      thinking: '',
      toolStream: '',
      tools: tools.map((tool) => ({
        toolCallId: tool.toolCallId,
        name: tool.name,
        args: tool.args,
        result: tool.result,
        phase: 'done' as const,
        updatedAt: Date.now(),
      })),
      streaming: false,
      at: typeof message.createdAt === 'number' ? message.createdAt * 1000 : Date.now(),
    });
  }
  return entries;
}

export class AppModel {
  private state: AppState = initialState;
  private readonly listeners = new Set<() => void>();
  private client: BridgeClient | null = null;
  private ledger = new SeqLedger();
  private turnMessageId = new Map<string, string>();
  private pairTimer: number | null = null;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  getSnapshot = (): AppState => this.state;

  private patch(partial: Partial<AppState>): void {
    this.state = { ...this.state, ...partial };
    for (const listener of this.listeners) listener();
  }

  // ---- 连接 -----------------------------------------------------------
  connect(connection: Connection): void {
    const normalized: Connection = {
      baseUrl: connection.baseUrl,
      token: connection.token,
      deviceName: connection.deviceName || 'PiMac PWA',
    };
    saveConnection(normalized);
    this.closeClient();
    this.ledger = new SeqLedger();
    this.turnMessageId.clear();
    this.patch({
      ...initialState,
      connection: normalized,
      status: 'connecting',
      pair: { phase: 'idle', message: '' },
    });
    const client = new BridgeClient(normalized, {
      onFrame: (frame) => this.handleFrame(frame),
      onStatus: (status, detail) => {
        this.patch({
          status,
          statusDetail: detail ?? '',
          connectedAt: status === 'connected' ? Date.now() : this.state.connectedAt,
        });
        if (status === 'reconnecting') {
          this.patch({ sending: false });
        }
      },
      lastSeq: () => this.ledger.lastSeqMap(),
    });
    this.client = client;
    client.start();
  }

  disconnect(): void {
    this.closeClient();
    clearConnection();
    this.ledger.reset();
    this.patch({ ...initialState, status: 'idle', pair: { phase: 'idle', message: '' } });
  }

  private closeClient(): void {
    if (this.client) {
      this.client.stop();
      this.client = null;
    }
    if (this.pairTimer !== null) {
      window.clearInterval(this.pairTimer);
      this.pairTimer = null;
    }
  }

  retry(): void {
    if (!this.state.connection) return;
    this.client?.restart() ?? this.connect(this.state.connection);
  }

  dismissToast(): void {
    this.patch({ toast: null });
  }

  private toast(kind: Toast['kind'], text: string): void {
    this.patch({ toast: { kind, text } });
  }

  // ---- 帧处理 ---------------------------------------------------------
  private handleFrame(frame: ServerFrame): void {
    switch (frame.type) {
      case 'hello.ack': {
        const ack = frame as HelloAck;
        this.patch({ ack, readonly: ack.mode === 'readonly' });
        void this.bootstrap();
        return;
      }
      case 'stream.delta': {
        const delta = frame as Extract<ServerFrame, { type: 'stream.delta' }>;
        this.ledger.accept(delta.messageId, delta.seq, delta.text, asStreamKind(delta.kind));
        this.turnMessageId.set(delta.turnId, delta.messageId);
        this.applyStream(delta.messageId, delta.turnId);
        return;
      }
      case 'stream.resend': {
        const resend = frame as Extract<ServerFrame, { type: 'stream.resend' }>;
        this.ledger.acceptMany(
          resend.messageId,
          resend.deltas.map((item) => ({ seq: item.seq, text: item.text, kind: asStreamKind(item.kind) })),
        );
        this.turnMessageId.set(resend.turnId, resend.messageId);
        this.applyStream(resend.messageId, resend.turnId);
        return;
      }
      case 'turn.started': {
        const started = frame as Extract<ServerFrame, { type: 'turn.started' }>;
        this.patch({ streamingTurnId: started.turnId, sending: true });
        this.upsertAssistant(
          `turn-${started.turnId}`,
          (entry) => ({ ...entry, turnId: started.turnId, streaming: true }),
          started.turnId,
        );
        return;
      }
      case 'turn.ended': {
        const ended = frame as Extract<ServerFrame, { type: 'turn.ended' }>;
        this.patch({
          streamingTurnId: this.state.streamingTurnId === ended.turnId ? null : this.state.streamingTurnId,
          sending: false,
        });
        this.patch({
          entries: this.state.entries.map((entry) =>
            entry.turnId === ended.turnId ? { ...entry, streaming: false } : entry,
          ),
        });
        if (ended.status === 'error') {
          this.toast('error', ended.error?.message ? `本轮出错：${ended.error.message}` : '本轮出错');
        }
        void this.refreshSessions();
        return;
      }
      case 'ui.request': {
        const request = frame as UiRequest;
        const permissions = { ...this.state.permissions };
        if (!permissions[request.permissionId]) {
          permissions[request.permissionId] = { request };
          this.patch({ permissions });
        }
        return;
      }
      case 'event': {
        this.handleEvent(frame as Extract<ServerFrame, { type: 'event' }>);
        return;
      }
      case 'result': {
        const result = frame as Extract<ServerFrame, { type: 'result' }>;
        if (result.permissionId && result.action === 'ui.response') {
          this.markPermissionAnswered(result.permissionId);
        }
        if (result.action === 'switch_session' || result.action === 'new_session') {
          this.patch({ sending: false });
        }
        return;
      }
      case 'error': {
        const error = frame as Extract<ServerFrame, { type: 'error' }>;
        this.toast('error', `${error.error?.message ?? '服务端返回错误'}（${error.error?.code ?? 'UNKNOWN'}）`);
        this.patch({ sending: false });
        return;
      }
      case 'session.list': {
        const list = frame as Extract<ServerFrame, { type: 'session.list' }>;
        this.patch({ sessions: list.sessions ?? [] });
        return;
      }
      case 'messages.result': {
        const result = frame as Extract<ServerFrame, { type: 'messages.result' }>;
        this.patch({ entries: transcriptToEntries(result.messages ?? []), sending: false });
        return;
      }
      default:
        return;
    }
  }

  private handleEvent(frame: Extract<ServerFrame, { type: 'event' }>): void {
    const payload = (frame.payload ?? {}) as Record<string, unknown>;
    if (frame.event === 'tool_execution_start' || frame.event === 'tool_execution_update' || frame.event === 'tool_execution_end') {
      const toolCallId = String(payload.toolCallId ?? '');
      if (!toolCallId) return;
      const phase = frame.event === 'tool_execution_end' ? (payload.error ? 'error' : 'done') : 'running';
      const messageId = frame.turnId ? this.turnMessageId.get(frame.turnId) : undefined;
      const target = messageId ?? this.lastAssistantMessageId();
      const apply = (entry: ChatEntry): ChatEntry => {
        const tools = [...entry.tools];
        const index = tools.findIndex((tool) => tool.toolCallId === toolCallId);
        const next: ToolRun = {
          toolCallId,
          name: String(payload.name ?? tools[index]?.name ?? 'tool'),
          args: payload.args ?? tools[index]?.args,
          result: payload.result ?? tools[index]?.result,
          error: payload.error ?? tools[index]?.error,
          phase: phase as ToolRun['phase'],
          updatedAt: Date.now(),
        };
        if (index >= 0) tools[index] = next;
        else tools.push(next);
        return { ...entry, tools };
      };
      if (target) {
        this.upsertAssistant(target, apply, frame.turnId ?? undefined);
      } else {
        const entry: ChatEntry = {
          key: nextKey('tool'),
          role: 'assistant',
          text: '',
          thinking: '',
          toolStream: '',
          tools: [],
          streaming: true,
          at: Date.now(),
          turnId: frame.turnId ?? undefined,
        };
        this.patch({ entries: [...this.state.entries, apply(entry)] });
      }
      return;
    }
    if (frame.event === 'ui.unsupported') {
      this.toast('error', '服务端不支持这种交互类型，已忽略一条扩展请求。');
      return;
    }
    if (frame.event === 'pi.exit') {
      this.toast('error', 'pi 进程已退出，本轮对话中断。');
      this.patch({ sending: false });
      return;
    }
  }

  private lastAssistantMessageId(): string | undefined {
    for (let index = this.state.entries.length - 1; index >= 0; index -= 1) {
      const entry = this.state.entries[index];
      if (entry.role === 'assistant' && entry.messageId) return entry.messageId;
      if (entry.role === 'assistant' && entry.turnId) return `turn-${entry.turnId}`;
    }
    return undefined;
  }

  private applyStream(messageId: string, turnId: string): void {
    const rendered = this.ledger.render(messageId);
    this.upsertAssistant(
      messageId,
      (entry) => ({
        ...entry,
        text: rendered.text,
        thinking: rendered.thinking,
        toolStream: rendered.tool,
        streaming: this.state.streamingTurnId === turnId || this.state.streamingTurnId === null,
        turnId,
      }),
      turnId,
    );
  }

  private upsertAssistant(messageId: string, update: (entry: ChatEntry) => ChatEntry, turnId?: string): void {
    const index = this.state.entries.findIndex(
      (entry) => entry.messageId === messageId || (turnId !== undefined && entry.turnId === turnId && entry.role === 'assistant' && !entry.messageId),
    );
    if (index >= 0) {
      const entries = [...this.state.entries];
      entries[index] = update({ ...entries[index], messageId });
      this.patch({ entries });
      return;
    }
    const base: ChatEntry = {
      key: nextKey('assistant'),
      role: 'assistant',
      text: '',
      thinking: '',
      toolStream: '',
      tools: [],
      streaming: true,
      messageId,
      turnId,
      at: Date.now(),
    };
    this.patch({ entries: [...this.state.entries, update(base)] });
  }

  private markPermissionAnswered(permissionId: string): void {
    const permissions = { ...this.state.permissions };
    const current = permissions[permissionId];
    if (!current) return;
    permissions[permissionId] = { ...current, answeredLabel: current.answeredLabel ?? '已提交' };
    this.patch({ permissions });
  }

  // ---- 启动流程 -------------------------------------------------------
  private async bootstrap(): Promise<void> {
    if (!this.state.connection) return;
    const connection = this.state.connection;
    try {
      const projects = await fetchProjects(connection);
      const activeProjectId = this.state.activeProjectId || projects[0]?.projectId || '';
      this.patch({ projects, activeProjectId });
    } catch (error) {
      this.toast('error', `读取项目失败：${describeError(error)}`);
    }
    await this.refreshSessions();
  }

  async refreshSessions(): Promise<void> {
    const connection = this.state.connection;
    if (!connection) return;
    this.patch({ sessionsLoading: true });
    try {
      const sessions = await fetchSessions(connection);
      let activeSessionId = this.state.activeSessionId;
      if (!activeSessionId || !sessions.some((item) => item.sessionId === activeSessionId)) {
        activeSessionId = sessions[0]?.sessionId ?? '';
      }
      this.patch({ sessions, sessionsLoading: false, activeSessionId });
      if (activeSessionId && this.state.entries.length === 0) {
        await this.loadTranscript(activeSessionId);
      }
    } catch (error) {
      this.patch({ sessionsLoading: false });
      this.toast('error', `读取会话失败：${describeError(error)}`);
    }
  }

  async loadTranscript(sessionId: string): Promise<void> {
    const connection = this.state.connection;
    if (!connection || !sessionId) return;
    try {
      const messages = await fetchTranscript(connection, sessionId);
      this.patch({ entries: transcriptToEntries(messages) });
    } catch (error) {
      this.toast('error', `读取转录失败：${describeError(error)}`);
    }
  }

  async selectSession(sessionId: string): Promise<void> {
    if (!sessionId) return;
    this.ledger = new SeqLedger();
    this.turnMessageId.clear();
    this.patch({ activeSessionId: sessionId, entries: [], permissions: {}, sessionsOpen: false });
    const projectId = this.state.activeProjectId;
    if (this.client && projectId) {
      this.client.send({ type: 'switch_session', projectId, sessionId });
    }
    await this.loadTranscript(sessionId);
  }

  async newSession(): Promise<void> {
    const projectId = this.state.activeProjectId;
    if (!projectId || !this.client) {
      this.toast('error', '尚未登记项目，无法新建会话。');
      return;
    }
    this.ledger = new SeqLedger();
    this.turnMessageId.clear();
    this.patch({ entries: [], activeSessionId: '', permissions: {}, sessionsOpen: false });
    this.client.send({ type: 'new_session', projectId });
  }

  async selectProject(projectId: string): Promise<void> {
    if (!projectId || projectId === this.state.activeProjectId) return;
    this.ledger = new SeqLedger();
    this.turnMessageId.clear();
    this.patch({
      activeProjectId: projectId,
      entries: [],
      permissions: {},
      sessions: [],
      activeSessionId: '',
      files: [],
      filesPath: '',
      changes: [],
      diff: null,
    });
    await this.refreshSessions();
  }

  // ---- 对话动作 -------------------------------------------------------
  sendPrompt(text: string): boolean {
    const trimmed = text.trim();
    if (!trimmed) return false;
    const projectId = this.state.activeProjectId;
    if (!projectId) {
      this.toast('error', '尚未登记项目：请先在 Mac 端登记项目。');
      return false;
    }
    if (!this.client) {
      this.toast('error', '尚未连接 PiCore。');
      return false;
    }
    if (this.state.readonly) {
      this.toast('error', '当前为只读模式，服务端拒绝执行类请求。');
      return false;
    }
    const entry: ChatEntry = {
      key: nextKey('user'),
      role: 'user',
      text: trimmed,
      thinking: '',
      toolStream: '',
      tools: [],
      streaming: false,
      at: Date.now(),
    };
    this.patch({ entries: [...this.state.entries, entry], sending: true });
    const sent = this.client.send({
      type: 'prompt',
      projectId,
      text: trimmed,
      sessionId: this.state.activeSessionId || null,
    });
    if (!sent) {
      this.patch({ sending: false });
      this.toast('error', '连接已断开，消息未发出。');
    }
    return sent;
  }

  abort(): void {
    const projectId = this.state.activeProjectId;
    if (!this.client || !projectId) return;
    this.client.send({ type: 'abort', projectId });
  }

  answerPermission(permissionId: string, value: unknown, label: string, cancelled = false): void {
    const permission = this.state.permissions[permissionId];
    if (!permission) return;
    const projectId = permission.request.projectId || this.state.activeProjectId;
    const sent = this.client?.send({
      type: 'ui.response',
      projectId: projectId || null,
      permissionId,
      value,
      cancelled,
    });
    if (!sent) {
      this.toast('error', '连接已断开，应答未发出。');
      return;
    }
    const permissions = { ...this.state.permissions };
    permissions[permissionId] = { request: permission.request, answeredLabel: label, cancelled };
    this.patch({ permissions });
  }

  // ---- 文件与 Diff ----------------------------------------------------
  openFiles(): void {
    this.patch({ filesOpen: true, filesTab: 'files', filePreview: null });
    void this.loadFiles('');
    void this.loadChanges();
  }

  closeFiles(): void {
    this.patch({ filesOpen: false, filePreview: null, diff: null });
  }

  setFilesTab(tab: 'files' | 'diff'): void {
    this.patch({ filesTab: tab });
    if (tab === 'diff' && this.state.changes.length === 0) void this.loadChanges();
  }

  async loadFiles(path: string): Promise<void> {
    const connection = this.state.connection;
    const projectId = this.state.activeProjectId;
    if (!connection || !projectId) {
      this.patch({ filesError: '尚未登记项目，无法浏览文件。' });
      return;
    }
    this.patch({ filesLoading: true, filesError: null });
    try {
      const listing = await fetchFiles(connection, projectId, path);
      this.patch({ files: listing.entries, filesPath: listing.path, filesLoading: false });
    } catch (error) {
      this.patch({ filesLoading: false, filesError: describeError(error) });
    }
  }

  async openFile(path: string): Promise<void> {
    const connection = this.state.connection;
    const projectId = this.state.activeProjectId;
    if (!connection || !projectId) return;
    this.patch({ filesError: null });
    try {
      const preview = await fetchFilePreview(connection, projectId, path);
      this.patch({ filePreview: { path, ...preview } });
    } catch (error) {
      this.patch({ filesError: `读取文件失败：${describeError(error)}` });
    }
  }

  closePreview(): void {
    this.patch({ filePreview: null });
  }

  async loadChanges(): Promise<void> {
    const connection = this.state.connection;
    const projectId = this.state.activeProjectId;
    if (!connection || !projectId) return;
    this.patch({ changesLoading: true });
    try {
      const changes = await fetchGitChanges(connection, projectId);
      this.patch({ changes, changesLoading: false });
    } catch (error) {
      this.patch({ changesLoading: false });
      this.toast('error', `读取改动失败：${describeError(error)}`);
    }
  }

  async loadDiff(path: string): Promise<void> {
    const connection = this.state.connection;
    const projectId = this.state.activeProjectId;
    if (!connection || !projectId) return;
    this.patch({ diffLoading: true, diffPath: path, diff: null });
    try {
      const diff = await fetchGitDiff(connection, projectId, path);
      this.patch({ diff, diffLoading: false });
    } catch (error) {
      this.patch({ diffLoading: false });
      this.toast('error', `读取 diff 失败：${describeError(error)}`);
    }
  }

  // ---- 配对 -----------------------------------------------------------
  async requestPairCode(baseUrl: string): Promise<void> {
    this.patch({ pair: { phase: 'requesting', message: '正在申请配对码…' } });
    try {
      const payload = await pairNew({ baseUrl, token: '', deviceName: this.state.connection?.deviceName ?? 'PiMac PWA' });
      this.patch({
        pair: {
          phase: 'idle',
          message: '已在 Mac 端生成配对码，请在 Mac 上确认 4 位校验码。',
          pairingId: payload.pairingId,
          newCode: payload,
        },
      });
    } catch (error) {
      this.patch({ pair: { phase: 'failed', message: `申请配对码失败：${describeError(error)}（/api/pair/new 仅本机可调用）` } });
    }
  }

  async claimPairCode(baseUrl: string, code: string, deviceName: string): Promise<void> {
    this.patch({ pair: { phase: 'claiming', message: '正在提交配对码…' } });
    try {
      const claim = await pairClaim(baseUrl, code, deviceName);
      this.patch({
        pair: {
          phase: 'waiting',
          message: `已提交，请在 Mac 上核对校验码 ${claim.verifyCode} 并批准。`,
          pairingId: claim.pairingId,
          code,
          verifyCode: claim.verifyCode,
        },
      });
      this.pollPairStatus(baseUrl, claim.pairingId, deviceName);
    } catch (error) {
      this.patch({ pair: { phase: 'failed', message: `配对失败：${describeError(error)}` } });
    }
  }

  private pollPairStatus(baseUrl: string, pairingId: string, deviceName: string): void {
    if (this.pairTimer !== null) window.clearInterval(this.pairTimer);
    let elapsed = 0;
    this.pairTimer = window.setInterval(() => {
      elapsed += 1500;
      void (async () => {
        try {
          const status = await pairStatus(baseUrl, pairingId);
          if (status.token) {
            if (this.pairTimer !== null) window.clearInterval(this.pairTimer);
            this.pairTimer = null;
            this.patch({ pair: { ...this.state.pair, phase: 'approved', message: '已获得 token，正在连接…' } });
            this.connect({ baseUrl, token: status.token, deviceName });
            return;
          }
          if (status.state === 'denied' || status.state === 'expired' || status.state === 'closed') {
            if (this.pairTimer !== null) window.clearInterval(this.pairTimer);
            this.pairTimer = null;
            this.patch({ pair: { phase: 'failed', message: `配对未通过（状态：${status.state}）` } });
          }
        } catch (error) {
          if (elapsed > 20_000) {
            if (this.pairTimer !== null) window.clearInterval(this.pairTimer);
            this.pairTimer = null;
            this.patch({ pair: { phase: 'failed', message: `查询配对状态失败：${describeError(error)}` } });
          }
        }
      })();
    }, 1500);
  }

  clearPairState(): void {
    if (this.pairTimer !== null) {
      window.clearInterval(this.pairTimer);
      this.pairTimer = null;
    }
    this.patch({ pair: { phase: 'idle', message: '' } });
  }

  openSessions(open: boolean): void {
    this.patch({ sessionsOpen: open });
  }
}

export const appModel = new AppModel();
