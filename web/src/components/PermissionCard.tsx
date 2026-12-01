import { useEffect, useMemo, useState, type ReactElement } from 'react';
import { appModel, type PermissionState } from '../state/model';
import type { ConfirmPayload, EditorPayload, InputPayload, SelectPayload, UiOption } from '../protocol';

function remainingSeconds(deadlineAt?: number, now = Date.now()): number | null {
  if (!deadlineAt) return null;
  return Math.max(0, Math.round(deadlineAt * 1000 - now) / 1000);
}

/**
 * 权限审批卡：四类对话框共用一张卡片。
 * 选项文案逐字呈现服务端原文，绝不改写、不翻译、不裁剪，
 * 因为服务端 ``validate_decision`` 会用原始 options 校验回传值。
 */
export function PermissionCard({ state }: { state: PermissionState }): ReactElement {
  const { request } = state;
  const payload = request.payload;
  const [now, setNow] = useState(() => Date.now());
  const answered = Boolean(state.answeredLabel);

  useEffect(() => {
    if (answered) return;
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [answered]);

  const remaining = remainingSeconds(request.deadlineAt, now);
  const expired = remaining !== null && remaining <= 0 && !answered;

  return (
    <section className={answered ? 'card permission answered' : 'card permission'} aria-live="polite">
      <header className="permission-head">
        <span className="badge">{kindLabel(payload.kind)}</span>
        {remaining !== null && !answered ? (
          <span className={expired ? 'countdown expired' : 'countdown'}>
            {expired ? '已超时' : `${Math.ceil(remaining)}s`}
          </span>
        ) : null}
      </header>

      <h3 className="permission-title">{payload.title || kindLabel(payload.kind)}</h3>
      {request.explain ? <p className="permission-explain">{explainText(request.explain)}</p> : null}

      {answered ? (
        <p className="permission-done">
          已提交：<strong>{state.answeredLabel}</strong>
          {state.cancelled ? '（已取消）' : ''}
        </p>
      ) : payload.kind === 'select' ? (
        <SelectBody payload={payload as SelectPayload} permissionId={request.permissionId} disabled={expired} />
      ) : payload.kind === 'confirm' ? (
        <ConfirmBody payload={payload as ConfirmPayload} permissionId={request.permissionId} disabled={expired} />
      ) : payload.kind === 'input' ? (
        <InputBody payload={payload as InputPayload} permissionId={request.permissionId} disabled={expired} />
      ) : (
        <EditorBody payload={payload as EditorPayload} permissionId={request.permissionId} disabled={expired} />
      )}
    </section>
  );
}

function explainText(explain: Record<string, unknown>): string {
  const parts: string[] = [];
  for (const [key, value] of Object.entries(explain)) {
    if (value === null || value === undefined || value === '') continue;
    if (typeof value === 'string' || typeof value === 'number' || typeof value === 'boolean') {
      parts.push(`${key}: ${value}`);
    } else {
      try {
        parts.push(`${key}: ${JSON.stringify(value)}`);
      } catch {
        parts.push(`${key}: [无法序列化]`);
      }
    }
  }
  return parts.join('\n');
}

function kindLabel(kind: string): string {
  switch (kind) {
    case 'select':
      return '选择';
    case 'confirm':
      return '确认';
    case 'input':
      return '输入';
    case 'editor':
      return '编辑';
    default:
      return '交互';
  }
}

function optionText(option: UiOption, index: number): string {
  const label = typeof option.label === 'string' && option.label.length > 0 ? option.label : undefined;
  const value = typeof option.value === 'string' ? option.value : String(option.value ?? '');
  return label ?? (value || `选项 ${index + 1}`);
}

function SelectBody({ payload, permissionId, disabled }: { payload: SelectPayload; permissionId: string; disabled: boolean }): ReactElement {
  const options = useMemo(() => payload.options ?? [], [payload.options]);
  const [picked, setPicked] = useState<number[]>(payload.defaultIndex !== undefined && payload.defaultIndex !== null ? [payload.defaultIndex] : []);

  const toggle = (index: number): void => {
    if (disabled) return;
    if (payload.multiSelect) {
      setPicked((current) => (current.includes(index) ? current.filter((item) => item !== index) : [...current, index]));
      return;
    }
    const option = options[index];
    appModel.answerPermission(permissionId, option?.value, optionText(option, index));
  };

  return (
    <div className="permission-body">
      <div className={payload.multiSelect ? 'options multi' : 'options'}>
        {options.map((option, index) => {
          const chosen = picked.includes(index);
          return (
            <button
              key={`${permissionId}-opt-${index}`}
              type="button"
              className={chosen ? 'option chosen' : 'option'}
              data-testid={`pi-option-${index}`}
              disabled={disabled}
              onClick={() => toggle(index)}
            >
              <span className="option-index">{payload.multiSelect ? (chosen ? '☑' : '☐') : `${index + 1}.`}</span>
              <span className="option-text">{optionText(option, index)}</span>
              {option.description ? <span className="option-desc">{option.description}</span> : null}
            </button>
          );
        })}
      </div>
      {payload.multiSelect ? (
        <button
          type="button"
          className="btn primary block"
          disabled={disabled || picked.length === 0}
          onClick={() => {
            const values = picked.map((index) => options[index]?.value);
            const labels = picked.map((index) => optionText(options[index], index)).join('、');
            appModel.answerPermission(permissionId, values, labels);
          }}
        >
          提交所选（{picked.length}）
        </button>
      ) : null}
      {payload.allowCustom ? <p className="field-hint">此对话框允许自定义输入，但手机端仅支持从选项中选择。</p> : null}
      <CancelButton permissionId={permissionId} disabled={disabled} />
    </div>
  );
}

function ConfirmBody({ payload, permissionId, disabled }: { payload: ConfirmPayload; permissionId: string; disabled: boolean }): ReactElement {
  const confirmLabel = payload.confirmLabel || '允许';
  const cancelLabel = payload.cancelLabel || '拒绝';
  return (
    <div className="permission-body">
      <div className="actions">
        <button
          type="button"
          className={payload.danger ? 'btn danger' : 'btn primary'}
          disabled={disabled}
          onClick={() => appModel.answerPermission(permissionId, true, confirmLabel)}
        >
          {confirmLabel}
        </button>
        <button
          type="button"
          className="btn ghost"
          disabled={disabled}
          onClick={() => appModel.answerPermission(permissionId, false, cancelLabel)}
        >
          {cancelLabel}
        </button>
      </div>
      {payload.default !== undefined ? (
        <p className="field-hint">服务端建议的保守选项：{payload.default ? confirmLabel : cancelLabel}</p>
      ) : null}
    </div>
  );
}

function InputBody({ payload, permissionId, disabled }: { payload: InputPayload; permissionId: string; disabled: boolean }): ReactElement {
  const [value, setValue] = useState(payload.default ?? '');
  const maxLength = payload.maxLength ?? 8192;
  return (
    <div className="permission-body">
      <input
        type={payload.secret ? 'password' : 'text'}
        autoCapitalize="none"
        autoCorrect="off"
        spellCheck={false}
        className="mono"
        placeholder={payload.placeholder ?? '请输入'}
        maxLength={maxLength}
        value={value}
        disabled={disabled}
        onChange={(event) => setValue(event.target.value)}
      />
      {payload.secret ? <p className="field-hint">敏感输入：仅提交给本机 PiCore，不写日志、不回显。</p> : null}
      <button
        type="button"
        className="btn primary block"
        disabled={disabled || value.length === 0}
        onClick={() => appModel.answerPermission(permissionId, value, payload.secret ? '已提交（内容隐藏）' : value)}
      >
        提交
      </button>
      <CancelButton permissionId={permissionId} disabled={disabled} />
    </div>
  );
}

function EditorBody({ payload, permissionId, disabled }: { payload: EditorPayload; permissionId: string; disabled: boolean }): ReactElement {
  const [text, setText] = useState(payload.initialText ?? '');
  // language 缺省等价于 plaintext（下面那行提示就是这么写的），
  // 否则同一张卡会出现"提示 plaintext、样式却是等宽代码体"的自相矛盾
  const language = payload.language ?? 'plaintext';
  const mono = language !== 'plaintext' && language !== 'markdown';
  return (
    <div className="permission-body">
      <textarea
        className={mono ? 'editor mono' : 'editor'}
        rows={Math.min(14, Math.max(6, text.split('\n').length + 1))}
        value={text}
        disabled={disabled}
        onChange={(event) => setText(event.target.value)}
      />
      <p className="field-hint">
        语言：{language}
        {payload.maxBytes ? ` · 上限 ${payload.maxBytes} 字节` : ''}
      </p>
      <button
        type="button"
        className="btn primary block"
        disabled={disabled}
        onClick={() => appModel.answerPermission(permissionId, text, `已提交 ${text.length} 字符`)}
      >
        提交编辑内容
      </button>
      <CancelButton permissionId={permissionId} disabled={disabled} />
    </div>
  );
}

function CancelButton({ permissionId, disabled }: { permissionId: string; disabled: boolean }): ReactElement {
  return (
    <button
      type="button"
      className="btn ghost block"
      disabled={disabled}
      onClick={() => appModel.answerPermission(permissionId, null, '取消', true)}
    >
      取消本次交互
    </button>
  );
}
