/**
 * 连接参数：PiCore 地址 + token，持久化在 localStorage。
 *
 * 地址解析规则（手机输入框只让用户敲一次）：
 * - 留空 → 用当前页面同源（PiCore 自己托管 `dist/` 的形态，也用于本地预览代理）；
 * - 带 `http(s)://` → 原样使用；
 * - `host:port` / IP / 局域网名 → 补 `http://`；
 * - 不带端口的域名（典型 tailscale serve / MagicDNS）→ 补 `https://`。
 */

export interface Connection {
  baseUrl: string;
  token: string;
  deviceName: string;
}

const STORAGE_KEY = 'pimac.connection.v1';

export function normalizeBaseUrl(raw: string): string {
  const value = raw.trim();
  if (!value) {
    return window.location.origin;
  }
  let candidate = value;
  if (!/^https?:\/\//i.test(candidate)) {
    const hasPort = /:\d{1,5}(\/|$)/.test(candidate);
    const isLocalName = /^(localhost|127\.0\.0\.1|\[::1\]|::1)(:\d+)?$/i.test(candidate);
    candidate = hasPort || isLocalName ? `http://${candidate}` : `https://${candidate}`;
  }
  return candidate.replace(/\/+$/, '');
}

export function websocketUrl(baseUrl: string, token: string): string {
  const url = new URL(baseUrl.replace(/^http/i, 'ws'));
  url.pathname = `${url.pathname.replace(/\/$/, '')}/api/ws`;
  url.search = token ? `?token=${encodeURIComponent(token)}` : '';
  return url.toString();
}

export function httpUrl(baseUrl: string, path: string, params?: Record<string, string | number | boolean | undefined>): string {
  const url = new URL(`${baseUrl}${path.startsWith('/') ? path : `/${path}`}`);
  if (params) {
    for (const [key, value] of Object.entries(params)) {
      if (value === undefined || value === '') continue;
      url.searchParams.set(key, String(value));
    }
  }
  return url.toString();
}

export function loadConnection(): Connection | null {
  try {
    const raw = window.localStorage.getItem(STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<Connection>;
    if (!parsed || typeof parsed.token !== 'string' || typeof parsed.baseUrl !== 'string') return null;
    return {
      baseUrl: parsed.baseUrl,
      token: parsed.token,
      deviceName: typeof parsed.deviceName === 'string' && parsed.deviceName ? parsed.deviceName : 'PiMac PWA',
    };
  } catch {
    return null;
  }
}

export function saveConnection(connection: Connection): void {
  try {
    window.localStorage.setItem(STORAGE_KEY, JSON.stringify(connection));
  } catch {
    // 隐私模式下 localStorage 可能不可写：仅本次会话生效，不影响连接。
  }
}

export function clearConnection(): void {
  try {
    window.localStorage.removeItem(STORAGE_KEY);
  } catch {
    // 同上，忽略。
  }
}
