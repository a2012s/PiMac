/**
 * 桥接协议类型（真源：``protocol/bridge.schema.json``，协议版本 1.0）。
 *
 * 只声明手机端真正消费的字段；未知字段一律容忍（服务端可能扩展），
 * 未知 ``type`` 由调用方降级处理，不做猜测性解析。
 */

export type StreamKind = 'text' | 'thinking' | 'tool';

export interface Envelope {
  type: string;
  id?: string;
  ts?: number;
  projectId?: string;
  replyTo?: string;
}

export interface HelloAck extends Envelope {
  type: 'hello.ack';
  protocolVersion: string;
  serverVersion: string;
  piVersion?: string | null;
  mode: 'full' | 'readonly';
  capabilities: Record<string, boolean>;
}

export interface StreamDelta extends Envelope {
  type: 'stream.delta';
  projectId: string;
  turnId: string;
  messageId: string;
  seq: number;
  text: string;
  kind: StreamKind;
}

export interface ResendDelta {
  seq: number;
  text: string;
  kind: StreamKind;
}

export interface StreamResend extends Envelope {
  type: 'stream.resend';
  projectId: string;
  turnId: string;
  messageId: string;
  fromSeq: number;
  /** ring 已淘汰缺口之前的片段：true 表示开头无法补齐。 */
  truncated?: boolean;
  deltas: ResendDelta[];
}

export interface UiOption {
  value: unknown;
  label?: string;
  description?: string;
}

export interface SelectPayload {
  kind: 'select';
  title: string;
  message?: string | null;
  options: UiOption[];
  defaultIndex?: number | null;
  allowCustom?: boolean;
  multiSelect?: boolean;
}

export interface ConfirmPayload {
  kind: 'confirm';
  title: string;
  message?: string | null;
  default?: boolean | null;
  danger?: boolean;
  confirmLabel?: string | null;
  cancelLabel?: string | null;
}

export interface InputPayload {
  kind: 'input';
  title: string;
  message?: string | null;
  placeholder?: string | null;
  secret?: boolean;
  default?: string | null;
  maxLength?: number | null;
}

export interface EditorPayload {
  kind: 'editor';
  title: string;
  message?: string | null;
  initialText?: string;
  language?: 'plaintext' | 'markdown' | 'json' | 'python' | 'shell' | 'diff' | null;
  maxBytes?: number | null;
}

export type UiPayload = SelectPayload | ConfirmPayload | InputPayload | EditorPayload;

export interface UiRequest extends Envelope {
  type: 'ui.request';
  permissionId: string;
  projectId: string;
  turnId?: string | null;
  messageId?: string | null;
  createdAt: number;
  deadlineAt: number;
  payload: UiPayload;
  explain?: Record<string, unknown> | null;
  status?: string;
}

/** 权限卡终态：服务端对同一 permissionId 只发一次 ui.request，后续状态变化走 ui.resolved。 */
export interface UiResolved extends Omit<Envelope, 'projectId'> {
  type: 'ui.resolved';
  permissionId: string;
  projectId?: string | null;
  turnId?: string | null;
  messageId?: string | null;
  status: 'answered' | 'closed' | 'expired' | string;
  answer?: Record<string, unknown> | null;
  closedReason?: string | null;
  resolvedAt?: number;
}

/** `message.user`：一轮里真正送进 pi 的用户消息（含手机端发来的），先于 turn.started 广播。 */
export interface MessageUserFrame extends Envelope {
  type: 'message.user';
  projectId: string;
  turnId?: string | null;
  messageId?: string | null;
  text: string;
  imageCount?: number | null;
  /** mac / pwa / cli / api / unknown */
  origin?: string | null;
  /** 「本机」「手机」或配对设备名 */
  originLabel?: string | null;
  at?: number | null;
  steer?: boolean | null;
}

export interface TurnStarted extends Envelope {
  type: 'turn.started';
  projectId: string;
  turnId: string;
  sessionId?: string | null;
  startedAt?: number;
}

export interface TurnEnded extends Envelope {
  type: 'turn.ended';
  projectId: string;
  turnId: string;
  status: 'done' | 'aborted' | 'error';
  /** done / settled / aborted / pi-crashed 等内部原因 */
  reason?: string;
  endedAt?: number;
  error?: { code?: string; message?: string } | null;
}

export interface TokenUsage {
  input?: number;
  output?: number;
  cacheRead?: number;
  cacheWrite?: number;
  totalTokens?: number;
  cost?: { total?: number; input?: number; output?: number; cacheRead?: number; cacheWrite?: number } | number;
}

export interface UsageMessageFrame extends Envelope {
  type: 'usage.message';
  projectId: string;
  turnId?: string;
  messageId?: string;
  model?: string;
  provider?: string;
  stopReason?: string;
  usage?: TokenUsage;
  contextWindow?: number;
}

export interface SessionUsageTotals {
  input?: number;
  output?: number;
  cacheRead?: number;
  cacheWrite?: number;
  totalTokens?: number;
  cost?: number;
  requests?: number;
}

export interface UsageSessionFrame extends Envelope {
  type: 'usage.session';
  projectId: string;
  sessionId?: string;
  model?: string;
  contextWindow?: number;
  contextTokens?: number;
  contextPercent?: number;
  usage?: SessionUsageTotals;
}

export interface SessionStateFrame extends Envelope {
  type: 'session.state';
  projectId: string;
  sessionId: string;
  modelId?: string;
  provider?: string;
  modelName?: string;
  thinkingLevel?: string;
  sessionName?: string;
  isStreaming?: boolean;
  isCompacting?: boolean;
  messageCount?: number;
  planMode?: boolean;
}

export interface ModelOption {
  id: string;
  provider: string;
  name: string;
}

export interface PiEvent extends Envelope {
  type: 'event';
  projectId: string;
  event: string;
  turnId?: string | null;
  payload?: Record<string, unknown>;
}

export interface ResultFrame extends Envelope {
  type: 'result';
  action?: string;
  turnId?: string | null;
  permissionId?: string | null;
  result?: Record<string, unknown>;
}

export interface ErrorObject {
  code?: string;
  message?: string;
  details?: unknown;
}

export interface ErrorFrame extends Envelope {
  type: 'error';
  error: ErrorObject;
}

export interface SessionSummary {
  sessionId: string;
  path?: string;
  title?: string | null;
  createdAt?: number;
  updatedAt?: number;
  size?: number;
  messageCount?: number;
  cwd?: string;
}

export interface ProjectInfo {
  projectId: string;
  name?: string;
  path?: string;
}

export interface TranscriptEntry {
  type?: string;
  role?: string;
  content?: unknown;
  createdAt?: number;
  [key: string]: unknown;
}

export interface SessionListFrame extends Envelope {
  type: 'session.list';
  projectId: string;
  sessions: SessionSummary[];
}

export interface MessagesResultFrame extends Envelope {
  type: 'messages.result';
  projectId: string;
  sessionId?: string | null;
  messages: TranscriptEntry[];
}

export type ServerFrame =
  | HelloAck
  | StreamDelta
  | StreamResend
  | UiRequest
  | UiResolved
  | MessageUserFrame
  | TurnStarted
  | TurnEnded
  | UsageMessageFrame
  | UsageSessionFrame
  | SessionStateFrame
  | PiEvent
  | ResultFrame
  | ErrorFrame
  | SessionListFrame
  | MessagesResultFrame
  | Envelope;
