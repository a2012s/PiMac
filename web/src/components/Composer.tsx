import { useRef, useState, type KeyboardEvent, type ReactElement } from 'react';
import { appModel } from '../state/model';
import { useModel } from '../hooks/useModel';

export function Composer(): ReactElement {
  const state = useModel();
  const [text, setText] = useState('');
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const streaming = state.streamingTurnId !== null;
  const disabled = !state.activeProjectId || state.readonly;

  const submit = (): void => {
    // streaming 中把按钮换成了"停止"，但 Enter 仍会走到这里：
    // 一轮没结束时不允许再塞 prompt，否则服务端会把新请求当成打断/排队，
    // 用户看到的却是"消息发出去了却没回应"。
    if (streaming || !text.trim() || disabled) return;
    if (appModel.sendPrompt(text)) {
      setText('');
      textareaRef.current?.focus();
    }
  };

  const onKeyDown = (event: KeyboardEvent<HTMLTextAreaElement>): void => {
    if (event.key === 'Enter' && !event.shiftKey && !event.nativeEvent.isComposing) {
      event.preventDefault();
      submit();
    }
  };

  return (
    <div className="composer">
      <textarea
        ref={textareaRef}
        data-testid="pi-prompt"
        rows={2}
        value={text}
        disabled={disabled}
        placeholder={
          state.readonly
            ? '只读模式：服务端拒绝执行类请求'
            : state.activeProjectId
              ? '输入 prompt（Enter 发送，Shift+Enter 换行）'
              : '尚未登记项目，无法发送'
        }
        onChange={(event) => setText(event.target.value)}
        onKeyDown={onKeyDown}
      />
      {streaming ? (
        <button type="button" className="btn stop" data-testid="pi-stop" onClick={() => appModel.abort()}>
          停止
        </button>
      ) : (
        <button type="button" className="btn primary" data-testid="pi-send" disabled={disabled || !text.trim()} onClick={submit}>
          发送
        </button>
      )}
    </div>
  );
}
