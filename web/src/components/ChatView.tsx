import { useEffect, useRef, useState, type ReactElement } from 'react';
import { Markdown } from '../lib/markdown';
import { formatUsage } from '../lib/usage';
import { useModel } from '../hooks/useModel';
import type { ChatEntry, PermissionState, ToolRun } from '../state/model';
import { PermissionCard } from './PermissionCard';

function stringify(value: unknown, limit = 4000): string {
  if (value === undefined || value === null) return '';
  if (typeof value === 'string') return value.length > limit ? `${value.slice(0, limit)}\n…（已截断）` : value;
  try {
    const text = JSON.stringify(value, null, 2);
    return text.length > limit ? `${text.slice(0, limit)}\n…（已截断）` : text;
  } catch {
    return String(value);
  }
}

function ToolRow({ tool }: { tool: ToolRun }): ReactElement {
  const [open, setOpen] = useState(false);
  const badge = tool.phase === 'running' ? '执行中' : tool.phase === 'error' ? '失败' : '完成';
  return (
    <div className={`tool tool-${tool.phase}`}>
      <button type="button" className="tool-head" onClick={() => setOpen((value) => !value)} aria-expanded={open}>
        <span className="tool-caret">{open ? '▾' : '▸'}</span>
        <span className="tool-name">{tool.name}</span>
        <span className={`tool-badge ${tool.phase}`}>{badge}</span>
      </button>
      {open ? (
        <div className="tool-body">
          {tool.args !== undefined ? (
            <>
              <div className="tool-label">参数</div>
              <pre className="mono block">{stringify(tool.args)}</pre>
            </>
          ) : null}
          {tool.result !== undefined ? (
            <>
              <div className="tool-label">结果</div>
              <pre className="mono block">{stringify(tool.result)}</pre>
            </>
          ) : null}
          {tool.error !== undefined ? (
            <>
              <div className="tool-label">错误</div>
              <pre className="mono block error">{stringify(tool.error)}</pre>
            </>
          ) : null}
        </div>
      ) : null}
    </div>
  );
}

function ThinkingRow({ text }: { text: string }): ReactElement {
  const [open, setOpen] = useState(false);
  return (
    <div className="thinking">
      <button type="button" className="tool-head" onClick={() => setOpen((value) => !value)} aria-expanded={open}>
        <span className="tool-caret">{open ? '▾' : '▸'}</span>
        <span className="tool-name">思考过程</span>
        <span className="tool-badge running">{text.length}</span>
      </button>
      {open ? <pre className="mono block dim">{text}</pre> : null}
    </div>
  );
}

function EntryView({ entry }: { entry: ChatEntry }): ReactElement {
  if (entry.role === 'user') {
    // 非本机来源（手机 / 终端 / 接口）标一下出处，避免"这句话不是我在这儿说的"看起来像自己说的
    const tag = entry.origin && entry.origin !== 'mac' ? entry.originLabel || entry.origin : '';
    return (
      <article className="msg user">
        <div className="bubble">
          {tag ? <span className="origin-tag" title={`来自${tag}`}>来自{tag}</span> : null}
          {entry.text}
        </div>
      </article>
    );
  }
  if (entry.role === 'system') {
    return <p className={entry.notice === 'error' ? 'msg system error' : 'msg system'}>{entry.text}</p>;
  }
  return (
    <article className="msg assistant">
      {entry.thinking ? <ThinkingRow text={entry.thinking} /> : null}
      {entry.tools.length > 0 ? (
        <div className="tools">
          {entry.tools.map((tool) => (
            <ToolRow key={tool.toolCallId} tool={tool} />
          ))}
        </div>
      ) : null}
      {entry.toolStream ? <pre className="mono block dim">{entry.toolStream}</pre> : null}
      {entry.text ? <Markdown text={entry.text} streaming={entry.streaming} /> : entry.streaming ? <span className="caret" /> : null}
      {entry.usage || entry.model ? (
        <div className="msg-usage" data-testid="pi-msg-usage">
          {entry.model ? <span className="msg-model">{entry.model}</span> : null}
          {entry.usage ? <span>{formatUsage(entry.usage)}</span> : null}
        </div>
      ) : null}
    </article>
  );
}

export function ChatView(): ReactElement {
  const state = useModel();
  const bottomRef = useRef<HTMLDivElement | null>(null);
  const scrollerRef = useRef<HTMLDivElement | null>(null);
  const lastText = state.entries.length > 0 ? state.entries[state.entries.length - 1].text.length : 0;

  useEffect(() => {
    const scroller = scrollerRef.current;
    if (!scroller) return;
    const nearBottom = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < 160;
    if (nearBottom && bottomRef.current) {
      bottomRef.current.scrollIntoView({ block: 'end' });
    }
  }, [state.entries.length, lastText, state.streamingTurnId]);

  // 待办卡片常驻；已作答的卡片保留到本轮流式结束，给用户一个「已提交」的回执。
  const pending = Object.values(state.permissions)
    .filter((item: PermissionState) =>
      !item.answeredLabel || (Boolean(state.streamingTurnId) && item.request.turnId === state.streamingTurnId),
    )
    .sort((left, right) => (left.request.createdAt ?? 0) - (right.request.createdAt ?? 0));

  return (
    <div className="chat-scroll" ref={scrollerRef}>
      {state.planMode ? (
        <p className="msg system" data-testid="pi-chat-plan-hint">Plan 模式已开启：本轮只输出计划，不修改文件。</p>
      ) : null}
      {state.entries.length === 0 ? (
        <div className="empty">
          <p>还没有对话内容。</p>
          <p className="field-hint">
            {state.activeProjectId
              ? '在下方输入第一句 prompt，或切换到右侧「会话」选择历史会话。'
              : '当前 PiCore 尚未登记项目：请先在 Mac 端打开项目。'}
          </p>
        </div>
      ) : (
        state.entries.map((entry) => <EntryView key={entry.key} entry={entry} />)
      )}

      {pending.map((item) => (
        <PermissionCard key={item.request.permissionId} state={item} />
      ))}

      <div ref={bottomRef} />
    </div>
  );
}
