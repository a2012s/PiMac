import { useRef, useState, type KeyboardEvent, type ReactElement } from 'react';
import { appModel } from '../state/model';
import { useModel } from '../hooks/useModel';
import { contextLabel, isContextHigh, sessionUsageTitle } from '../lib/usage';

const THINKING_LEVELS: { value: string; label: string }[] = [
  { value: 'off', label: '关闭' },
  { value: 'minimal', label: '极简' },
  { value: 'low', label: '低' },
  { value: 'medium', label: '中' },
  { value: 'high', label: '高' },
  { value: 'xhigh', label: '极高' },
];

function modelKeyOf(provider?: string, id?: string): string {
  if (!id) return '';
  return `${provider ?? ''}::${id}`;
}

export function Composer(): ReactElement {
  const state = useModel();
  const [text, setText] = useState('');
  const textareaRef = useRef<HTMLTextAreaElement | null>(null);
  const streaming = state.streamingTurnId !== null;
  const disabled = !state.activeProjectId || state.readonly;
  const current = state.sessionState;
  const currentKey = modelKeyOf(current?.provider, current?.modelId);
  const modelValue = state.availableModels.some((option) => modelKeyOf(option.provider, option.id) === currentKey)
    ? currentKey
    : '';
  const thinkingValue = current?.thinkingLevel ?? '';
  const usage = state.sessionUsage;
  const usageText = contextLabel(usage);
  const usageHigh = isContextHigh(usage);

  const submit = (): void => {
    if (!text.trim() || disabled) return;
    // streaming 中 sendPrompt 走 steer 追加指令（不打断当前轮），空闲时开新 turn。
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

  const onModelChange = (value: string): void => {
    const option = state.availableModels.find((item) => modelKeyOf(item.provider, item.id) === value);
    if (option) appModel.selectModel(option.provider, option.id);
  };

  return (
    <div className="composer-wrap">
      {state.canRetryLastTurn ? (
        <div className="banner retry" data-testid="pi-retry-banner">
          <span>上一轮未完成，可一键重试。</span>
          <button type="button" className="btn ghost small" data-testid="pi-retry" onClick={() => appModel.retryLastTurn()}>
            重试本轮
          </button>
        </div>
      ) : null}

      {state.planMode ? (
        <div className="banner plan" data-testid="pi-plan-banner">
          Plan 模式：下一轮只输出计划，不修改文件。
        </div>
      ) : null}

      <div className="composer-bar">
        <select
          className="mini-select"
          data-testid="pi-model"
          aria-label="模型"
          value={modelValue}
          disabled={disabled || state.availableModels.length === 0}
          onChange={(event) => onModelChange(event.target.value)}
        >
          {modelValue === '' ? (
            <option value="">{current?.modelName || current?.modelId || '默认模型'}</option>
          ) : null}
          {state.availableModels.map((option) => (
            <option key={modelKeyOf(option.provider, option.id)} value={modelKeyOf(option.provider, option.id)}>
              {option.name || option.id}
            </option>
          ))}
        </select>

        <select
          className="mini-select"
          data-testid="pi-thinking"
          aria-label="思考等级"
          value={thinkingValue}
          disabled={disabled}
          onChange={(event) => appModel.setThinkingLevel(event.target.value)}
        >
          {thinkingValue === '' ? <option value="">思考：默认</option> : null}
          {THINKING_LEVELS.map((level) => (
            <option key={level.value} value={level.value}>
              {`思考：${level.label}`}
            </option>
          ))}
        </select>

        <label className={state.planMode ? 'toggle active' : 'toggle'}>
          <input
            type="checkbox"
            data-testid="pi-plan-toggle"
            checked={state.planMode}
            disabled={disabled}
            onChange={(event) => appModel.setPlanMode(event.target.checked)}
          />
          Plan
        </label>

        <button
          type="button"
          className="btn ghost small"
          data-testid="pi-compact"
          disabled={disabled || streaming}
          onClick={() => appModel.compactSession()}
        >
          压缩
        </button>

        {usage && usageText ? (
          <span
            className={usageHigh ? 'usage-chip warn' : 'usage-chip'}
            data-testid="pi-context"
            title={sessionUsageTitle(usage)}
          >
            上下文 {usageText}
            {usageHigh ? ' ⚠' : ''}
          </span>
        ) : null}
      </div>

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
              : !state.activeProjectId
                ? '尚未登记项目，无法发送'
                : streaming
                  ? '运行中：Enter 追加指令（steer），Shift+Enter 换行'
                  : '输入 prompt（Enter 发送，Shift+Enter 换行）'
          }
          onChange={(event) => setText(event.target.value)}
          onKeyDown={onKeyDown}
        />
        {streaming ? (
          <>
            <button
              type="button"
              className="btn primary"
              data-testid="pi-steer"
              disabled={disabled || !text.trim()}
              onClick={submit}
            >
              追加
            </button>
            <button type="button" className="btn stop" data-testid="pi-stop" onClick={() => appModel.abort()}>
              停止
            </button>
          </>
        ) : (
          <button
            type="button"
            className="btn primary"
            data-testid="pi-send"
            disabled={disabled || !text.trim()}
            onClick={submit}
          >
            发送
          </button>
        )}
      </div>
    </div>
  );
}
