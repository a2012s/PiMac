/**
 * Markdown 链接的协议白名单（评审 P1 修正项）。
 *
 * 背景：`markdown.tsx` 把 `[text](url)` 的 url 直接塞进 `<a href>`。React 对 `href`
 * **不做协议校验**，只做属性转义；所以 `javascript:` / `vbscript:` / `data:text/html`
 * 这类 URL 一旦被点开就是一段脚本执行面。Markdown 内容来自模型输出、粘贴内容和
 * 历史会话，属于"不完全可信输入"，不能假设里面没有这类链接。
 *
 * 策略：白名单，不做"清洗后继续可点"的折中 —— 协议不在名单里就直接判为不可链接，
 * 由调用方降级成纯文本。黑名单永远会漏（协议大小写、控制字符插空、新协议），
 * 白名单漏不掉。
 */

/** 只放行这四种显式协议；`file:` / `data:` / `javascript:` 一律不放。 */
export const ALLOWED_PROTOCOLS = ['http:', 'https:', 'mailto:', 'tel:'] as const;

/**
 * 浏览器解析 URL 时会忽略 C0 控制字符与空白（`java\tscript:` 与 `javascript:` 等价），
 * 所以判协议前先把它们整体删掉，避免 `\n` / `\t` / 换行插空绕过。
 * 注意：只用于"探测协议"，返回值仍是原始字符串。
 */
const CONTROL_AND_SPACE = /[\u0000-\u0020\u007f-\u009f]/g;

/** `scheme:` 前缀；scheme 语法见 RFC 3986 §3.1。 */
const SCHEME = /^([a-z][a-z0-9+.-]*):/i;

/**
 * 校验并归一化一个 Markdown 链接目标。
 *
 * @returns 可安全放进 `href` 的字符串；协议不在白名单（或输入为空）时返回 `null`。
 */
export function sanitizeHref(raw: string | null | undefined): string | null {
  if (!raw) return null;
  const value = raw.trim();
  if (!value) return null;

  const probe = value.replace(CONTROL_AND_SPACE, '');
  if (!probe) return null;

  const scheme = SCHEME.exec(probe);
  if (!scheme) {
    // 没有 scheme：`#anchor`、`/abs/path`、`./rel`、`../up`、`?query`、以及
    // `//host/path`（协议相对，浏览器按当前页协议解析，等价于普通外链）都放行。
    return value;
  }

  const normalized = `${scheme[1].toLowerCase()}:`;
  return (ALLOWED_PROTOCOLS as readonly string[]).includes(normalized) ? value : null;
}
