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
    if (!text.trim() || disabled) return;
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
        <button type="button" className="btn stop" onClick={() => appModel.abort()}>
          停止
        </button>
      ) : (
        <button type="button" className="btn primary" disabled={disabled || !text.trim()} onClick={submit}>
          发送
        </button>
      )}
    </div>
  );
}
