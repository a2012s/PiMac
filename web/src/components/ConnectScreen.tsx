import { useState, type FormEvent, type ReactElement } from 'react';
import { appModel } from '../state/model';
import { useModel } from '../hooks/useModel';
import { loadConnection, normalizeBaseUrl } from '../lib/connection';

type Mode = 'token' | 'pair';

export function ConnectScreen(): ReactElement {
  const state = useModel();
  const stored = state.connection ?? loadConnection();
  const [mode, setMode] = useState<Mode>('token');
  const [address, setAddress] = useState(stored?.baseUrl ?? '');
  const [token, setToken] = useState(stored?.token ?? '');
  const [deviceName, setDeviceName] = useState(stored?.deviceName ?? 'PiMac PWA');
  const [code, setCode] = useState('');
  const [formError, setFormError] = useState('');

  const busy = state.status === 'connecting' || state.status === 'handshaking';

  const submitToken = (event: FormEvent): void => {
    event.preventDefault();
    if (!token.trim()) {
      setFormError('请填写 token（在 Mac 端 PiMac 设置或 token 文件中查看）');
      return;
    }
    setFormError('');
    const baseUrl = normalizeBaseUrl(address);
    appModel.connect({ baseUrl, token: token.trim(), deviceName: deviceName.trim() || 'PiMac PWA' });
  };

  const submitPair = (event: FormEvent): void => {
    event.preventDefault();
    if (!code.trim()) {
      setFormError('请填写 Mac 端显示的一次性配对码');
      return;
    }
    setFormError('');
    void appModel.claimPairCode(normalizeBaseUrl(address), code.trim(), deviceName.trim() || 'PiMac PWA');
  };

  return (
    <div className="screen connect-screen">
      <header className="brand">
        <div className="brand-mark" aria-hidden="true">π</div>
        <div className="brand-text">
          <h1>PiMac 手机端</h1>
          <p className="brand-sub">通过 PiCore 桥接连到你的 Mac</p>
        </div>
      </header>

      <div className="tabs" role="tablist">
        <button
          type="button"
          role="tab"
          aria-selected={mode === 'token'}
          data-testid="pi-tab-token"
          className={mode === 'token' ? 'tab active' : 'tab'}
          onClick={() => setMode('token')}
        >
          地址 + Token
        </button>
        <button
          type="button"
          role="tab"
          aria-selected={mode === 'pair'}
          data-testid="pi-tab-pair"
          className={mode === 'pair' ? 'tab active' : 'tab'}
          onClick={() => setMode('pair')}
        >
          一次性配对码
        </button>
      </div>

      <form className="card form" onSubmit={mode === 'token' ? submitToken : submitPair}>
        <label className="field">
          <span className="field-label">PiCore 地址</span>
          <input
            type="text"
            inputMode="url"
            autoCapitalize="none"
            autoCorrect="off"
            spellCheck={false}
            data-testid="pi-address"
            placeholder="http://127.0.0.1:8787 或 https://mac.tailnet.ts.net"
            value={address}
            onChange={(event) => setAddress(event.target.value)}
          />
          <span className="field-hint">
            支持局域网 IP、主机名与 tailscale 域名；留空表示当前页面的同源地址。
          </span>
        </label>

        {mode === 'token' ? (
          <label className="field">
            <span className="field-label">Token</span>
            <input
              type="password"
              autoCapitalize="none"
              autoCorrect="off"
              spellCheck={false}
              autoComplete="off"
              data-testid="pi-token"
              placeholder="粘贴 PiMac 设置中的 token"
              value={token}
              onChange={(event) => setToken(event.target.value)}
            />
            <span className="field-hint">token 只保存在本机 localStorage，不会回传任何第三方。</span>
          </label>
        ) : (
          <label className="field">
            <span className="field-label">配对码</span>
            <input
              type="text"
              autoCapitalize="none"
              autoCorrect="off"
              spellCheck={false}
              data-testid="pi-pair-code"
              placeholder="Mac 端 /api/pair/new 生成的一次性配对码"
              value={code}
              onChange={(event) => setCode(event.target.value)}
            />
            <span className="field-hint">配对码一次性有效，提交后需要在 Mac 上核对 4 位校验码并批准。</span>
          </label>
        )}

        <label className="field">
          <span className="field-label">设备名称</span>
          <input
            type="text"
            value={deviceName}
            onChange={(event) => setDeviceName(event.target.value)}
            placeholder="PiMac PWA"
          />
        </label>

        {formError ? <p className="form-error">{formError}</p> : null}
        {state.statusDetail ? <p className="form-error">{state.statusDetail}</p> : null}

        <button type="submit" className="btn primary block" data-testid="pi-connect" disabled={busy}>
          {busy ? '连接中…' : mode === 'token' ? '连接 PiCore' : '提交配对码'}
        </button>

        {mode === 'pair' ? (
          <button
            type="button"
            className="btn ghost block"
            onClick={() => void appModel.requestPairCode(normalizeBaseUrl(address))}
          >
            在 Mac 端生成配对码（仅本机可用）
          </button>
        ) : null}
      </form>

      {state.pair.message ? (
        <div className={state.pair.phase === 'failed' ? 'card pair-note error' : 'card pair-note'}>
          <p>{state.pair.message}</p>
          {state.pair.newCode ? (
            <dl className="kv">
              <dt>配对码</dt>
              <dd className="mono strong">{state.pair.newCode.code}</dd>
              <dt>过期时间</dt>
              <dd>{formatTime(state.pair.newCode.expiresAt)}</dd>
            </dl>
          ) : null}
          {state.pair.phase === 'failed' || state.pair.phase === 'approved' ? (
            <button type="button" className="btn ghost" onClick={() => appModel.clearPairState()}>
              关闭提示
            </button>
          ) : null}
        </div>
      ) : null}

      <footer className="connect-footer">
        <p>前置条件：Mac 上已启动 PiCore 并登记项目；手机与 Mac 需在同一局域网或同一 tailnet。</p>
      </footer>
    </div>
  );
}

function formatTime(unixSeconds?: number): string {
  if (!unixSeconds) return '—';
  const date = new Date(unixSeconds * 1000);
  const pad = (value: number): string => String(value).padStart(2, '0');
  return `${date.getMonth() + 1}/${date.getDate()} ${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
}
