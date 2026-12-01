/**
 * seq 台账：断点续传的客户端半边。
 *
 * 服务端对同一 ``messageId`` 的 ``stream.delta`` 自 1 单调递增；断线重连后按
 * ``hello.lastSeq`` 补发缺口。因此客户端必须按 **seq → 片段** 记账，
 * 而不是按到达顺序拼接字符串：补发会与已到达片段重叠，直接拼接会重复。
 *
 * 不变式：
 * - 同 seq 重复到达 → 覆盖写，不重复计数；
 * - ``fromSeq`` 之前的片段已在台账里，补发的重叠部分不会丢前缀；
 * - 每个 message 的台账有上限，超限只淘汰最老的 message（保留当前 turn）。
 */

import type { StreamKind } from '../protocol';

export interface Chunk {
  seq: number;
  text: string;
  kind: StreamKind;
}

export interface MessageText {
  text: string;
  thinking: string;
  tool: string;
  parts: { kind: StreamKind; text: string }[];
  maxSeq: number;
  offset: number;
}

const MAX_MESSAGES = 256;
const MAX_CHUNKS_PER_MESSAGE = 4096;

export class SeqLedger {
  private readonly chunks = new Map<string, Map<number, Chunk>>();

  accept(messageId: string, seq: number, text: string, kind: StreamKind): boolean {
    if (!messageId || !Number.isFinite(seq) || seq < 1) return false;
    let bucket = this.chunks.get(messageId);
    if (!bucket) {
      bucket = new Map();
      this.chunks.set(messageId, bucket);
      this.trimMessages();
    }
    const previous = bucket.get(seq);
    if (previous && previous.text === text && previous.kind === kind) return false;
    bucket.set(seq, { seq, text, kind });
    if (bucket.size > MAX_CHUNKS_PER_MESSAGE) {
      const oldest = Math.min(...bucket.keys());
      bucket.delete(oldest);
    }
    return true;
  }

  acceptMany(messageId: string, deltas: { seq: number; text: string; kind: StreamKind }[]): boolean {
    let changed = false;
    for (const delta of deltas) {
      changed = this.accept(messageId, delta.seq, delta.text, delta.kind) || changed;
    }
    return changed;
  }

  /** 重建正文：按 seq 升序，把同 kind 的连续片段并成一段。 */
  render(messageId: string): MessageText {
    const bucket = this.chunks.get(messageId);
    if (!bucket || bucket.size === 0) {
      return { text: '', thinking: '', tool: '', parts: [], maxSeq: 0, offset: 0 };
    }
    const ordered = [...bucket.values()].sort((a, b) => a.seq - b.seq);
    const parts: { kind: StreamKind; text: string }[] = [];
    for (const chunk of ordered) {
      const last = parts[parts.length - 1];
      if (last && last.kind === chunk.kind) {
        last.text += chunk.text;
      } else {
        parts.push({ kind: chunk.kind, text: chunk.text });
      }
    }
    let text = '';
    let thinking = '';
    let tool = '';
    for (const part of parts) {
      if (part.kind === 'text') text += part.text;
      else if (part.kind === 'thinking') thinking += part.text;
      else tool += part.text;
    }
    const seqs = ordered.map((chunk) => chunk.seq);
    const maxSeq = seqs[seqs.length - 1] ?? 0;
    const minSeq = seqs[0] ?? 0;
    // offset 表示"前缀是否连续"：最小 seq 不是 1 说明开头有缺口。
    return { text, thinking, tool, parts, maxSeq, offset: minSeq > 1 ? minSeq - 1 : 0 };
  }

  /** hello.lastSeq：只上报真正连续到手的最大 seq。 */
  lastSeqMap(): Record<string, number> {
    const result: Record<string, number> = {};
    for (const [messageId, bucket] of this.chunks) {
      // 必须是「从 1 起连续到手」的最大 seq，不能取最大值：
      // 服务端 stream.py 的补发契约是 lastSeq < n 即表示 lastSeq+1..n 全缺，
      // 若这里有洞却报最大值（如收到 1 和 3），seq=2 永远不会被补发，正文静默缺一段。
      let seq = 0;
      while (bucket.has(seq + 1)) seq += 1;
      if (seq > 0) result[messageId] = seq;
    }
    return result;
  }

  has(messageId: string): boolean {
    return this.chunks.has(messageId);
  }

  reset(): void {
    this.chunks.clear();
  }

  private trimMessages(): void {
    if (this.chunks.size <= MAX_MESSAGES) return;
    const overflow = this.chunks.size - MAX_MESSAGES;
    let removed = 0;
    for (const key of this.chunks.keys()) {
      this.chunks.delete(key);
      removed += 1;
      if (removed >= overflow) break;
    }
  }
}
