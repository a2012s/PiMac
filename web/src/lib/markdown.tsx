/**
 * 基础 Markdown 渲染器（零依赖、零 KaTeX、零 WebView）。
 *
 * 覆盖范围（对话流的实际需要，不做完整 CommonMark）：
 * 围栏代码块、标题、无序/有序列表、引用、分隔线、段落。
 *
 * 降级策略（评审 B6 的硬性约束在手机端的延续）：
 * - 行内公式 `$...$` / `\(...\)` 与块公式 `$$...$$` / `\[...\]` 一律渲染为
 *   **等宽原文**，不做排版 —— 手机上 KaTeX 体积与性能都不划算；
 * - 表格等未实现语法整体降级为等宽文本块，而不是硬解析出错位的表格。
 */

import type { ReactNode } from 'react';

import { sanitizeHref } from './safeHref';

type Block =
  | { kind: 'code'; lang: string; text: string }
  | { kind: 'math'; text: string }
  | { kind: 'heading'; level: number; text: string }
  | { kind: 'list'; ordered: boolean; items: string[] }
  | { kind: 'quote'; text: string }
  | { kind: 'hr' }
  | { kind: 'mono'; text: string }
  | { kind: 'para'; text: string };

const FENCE = /^```(.*)$/;
const HEADING = /^(#{1,6})\s+(.*)$/;
const UL_ITEM = /^[-*+]\s+/;
const OL_ITEM = /^\d+[.)]\s+/;
const HR = /^(-{3,}|\*{3,}|_{3,})$/;

export function parseMarkdown(source: string): Block[] {
  const blocks: Block[] = [];
  const lines = source.replace(/\r\n?/g, '\n').split('\n');
  let index = 0;

  while (index < lines.length) {
    const line = lines[index];

    if (!line.trim()) {
      index += 1;
      continue;
    }

    const fence = FENCE.exec(line);
    if (fence) {
      const lang = fence[1].trim().split(/\s+/)[0] ?? '';
      const body: string[] = [];
      index += 1;
      let closed = false;
      while (index < lines.length) {
        if (/^```/.test(lines[index])) {
          closed = true;
          index += 1;
          break;
        }
        body.push(lines[index]);
        index += 1;
      }
      if (closed) {
        blocks.push({ kind: 'code', lang, text: body.join('\n') });
      } else {
        // 未闭合围栏：整段降级为等宽文本，避免吞掉后续正文。
        blocks.push({ kind: 'mono', text: [`\`\`\`${lang}`, ...body].join('\n') });
      }
      continue;
    }

    if (/^\s*\$\$/.test(line)) {
      const body: string[] = [];
      let first = line.trim().replace(/^\$\$/, '');
      if (first.endsWith('$$') && first.length > 1) {
        body.push(first.slice(0, -2));
        index += 1;
      } else {
        if (first) body.push(first);
        index += 1;
        while (index < lines.length && !/\$\$\s*$/.test(lines[index])) {
          body.push(lines[index]);
          index += 1;
        }
        if (index < lines.length) {
          body.push(lines[index].replace(/\$\$\s*$/, ''));
          index += 1;
        }
      }
      blocks.push({ kind: 'math', text: body.join('\n').trim() });
      continue;
    }

    if (/^\s*\\\[/.test(line)) {
      const body: string[] = [];
      index += 1;
      while (index < lines.length && !/\\\]/.test(lines[index])) {
        body.push(lines[index]);
        index += 1;
      }
      index += 1;
      blocks.push({ kind: 'math', text: body.join('\n').trim() });
      continue;
    }

    const heading = HEADING.exec(line);
    if (heading) {
      blocks.push({ kind: 'heading', level: heading[1].length, text: heading[2].trim() });
      index += 1;
      continue;
    }

    if (HR.test(line.trim())) {
      blocks.push({ kind: 'hr' });
      index += 1;
      continue;
    }

    if (/^\s*>/.test(line)) {
      const body: string[] = [];
      while (index < lines.length && /^\s*>/.test(lines[index])) {
        body.push(lines[index].replace(/^\s*>\s?/, ''));
        index += 1;
      }
      blocks.push({ kind: 'quote', text: body.join('\n') });
      continue;
    }

    if (UL_ITEM.test(line) || OL_ITEM.test(line)) {
      const ordered = OL_ITEM.test(line) && !UL_ITEM.test(line);
      const items: string[] = [];
      while (index < lines.length) {
        const current = lines[index];
        const matches = ordered ? OL_ITEM.test(current) : UL_ITEM.test(current);
        if (matches) {
          items.push(current.replace(ordered ? OL_ITEM : UL_ITEM, ''));
          index += 1;
          continue;
        }
        if (!current.trim()) break;
        if (/^\s{2,}\S/.test(current) && items.length > 0) {
          items[items.length - 1] += ` ${current.trim()}`;
          index += 1;
          continue;
        }
        break;
      }
      blocks.push({ kind: 'list', ordered, items });
      continue;
    }

    // 表格等未实现语法：连续的竖线行整体降级为等宽文本。
    if (/^\s*\|/.test(line)) {
      const body: string[] = [];
      while (index < lines.length && /^\s*\|/.test(lines[index])) {
        body.push(lines[index]);
        index += 1;
      }
      blocks.push({ kind: 'mono', text: body.join('\n') });
      continue;
    }

    const paragraph: string[] = [];
    while (index < lines.length) {
      const current = lines[index];
      if (!current.trim()) break;
      if (FENCE.test(current) || HEADING.test(current) || HR.test(current) || /^\s*[>|]/.test(current)) break;
      if (UL_ITEM.test(current) || OL_ITEM.test(current)) break;
      paragraph.push(current);
      index += 1;
    }
    blocks.push({ kind: 'para', text: paragraph.join('\n') });
  }

  return blocks;
}

const INLINE_SOURCES = [
  '`[^`\\n]+`', // 1 行内代码
  '\\*\\*[^*\\n]+\\*\\*', // 2 粗体
  '__[^_\\n]+__', // 3 粗体（下划线）
  '~~[^~\\n]+~~', // 4 删除线
  '\\*[^*\\n]+\\*', // 5 斜体
  '_[^_\\n]+_', // 6 斜体（下划线）
  '\\[[^\\]\\n]+\\]\\([^)\\s]+\\)', // 7 链接
  '\\$[^$\\n]+\\$', // 8 行内公式 → 等宽
  '\\\\\\(.*?\\\\\\)', // 9 \( ... \) → 等宽
];

const INLINE_SOURCE = INLINE_SOURCES.map((source) => `(${source})`).join('|');

function renderInline(text: string, keyPrefix: string): ReactNode[] {
  // 每次调用都用独立的 g 正则实例：渲染是递归的（粗体里再套斜体/代码），
  // 共用模块级 g 正则会互相踩 lastIndex —— 内层扫完把 lastIndex 归零后，
  // 外层 exec 会从 0 重新命中同一片段，无限 push 直到浏览器/进程 OOM。
  const inline = new RegExp(INLINE_SOURCE, 'g');
  const nodes: ReactNode[] = [];
  let lastIndex = 0;
  let match: RegExpExecArray | null;
  let counter = 0;

  while ((match = inline.exec(text)) !== null) {
    if (match.index > lastIndex) {
      nodes.push(text.slice(lastIndex, match.index));
    }
    const token = match[0];
    const key = `${keyPrefix}-i${(counter += 1)}`;
    const group = match.findIndex((value, groupIndex) => groupIndex > 0 && (value as string | undefined) !== undefined);
    if (group === 1) {
      nodes.push(
        <code key={key} className="md-code">
          {token.slice(1, -1)}
        </code>,
      );
    } else if (group === 2 || group === 3) {
      nodes.push(<strong key={key}>{renderInline(token.slice(2, -2), key)}</strong>);
    } else if (group === 4) {
      nodes.push(<del key={key}>{renderInline(token.slice(2, -2), key)}</del>);
    } else if (group === 5 || group === 6) {
      nodes.push(<em key={key}>{renderInline(token.slice(1, -1), key)}</em>);
    } else if (group === 7) {
      const linkMatch = /^\[([^\]]+)\]\(([^)\s]+)\)$/.exec(token);
      const href = linkMatch ? sanitizeHref(linkMatch[2]) : null;
      if (linkMatch && href) {
        nodes.push(
          <a key={key} href={href} target="_blank" rel="noreferrer noopener">
            {linkMatch[1]}
          </a>,
        );
      } else if (linkMatch) {
        // 协议不在白名单（javascript: / data: / vbscript: / file: …）：保留可读文字，
        // 但不给任何可点击出口，也不把原始 URL 渲染成可选中复制的链接（评审 P1）。
        nodes.push(
          <span key={key} className="md-link-blocked" title="已拦截不安全的链接协议">
            {linkMatch[1]}
          </span>,
        );
      } else {
        nodes.push(token);
      }
    } else {
      // 公式（第 8、9 组）：等宽原文，可长按复制，不尝试排版。
      nodes.push(
        <code key={key} className="md-math">
          {token}
        </code>,
      );
    }
    lastIndex = inline.lastIndex;
  }

  if (lastIndex < text.length) nodes.push(text.slice(lastIndex));
  return nodes;
}

export function Markdown({ text, streaming }: { text: string; streaming?: boolean }): ReactNode {
  const blocks = parseMarkdown(text);
  return (
    <div className="md">
      {blocks.map((block, index) => {
        const key = `b${index}`;
        switch (block.kind) {
          case 'code':
            return (
              <div key={key} className="md-codeblock">
                {block.lang ? <div className="md-codeblock-lang">{block.lang}</div> : null}
                <pre>
                  <code>{block.text}</code>
                </pre>
              </div>
            );
          case 'math':
            return (
              <pre key={key} className="md-mathblock" title="公式降级为等宽原文">
                {block.text}
              </pre>
            );
          case 'heading': {
            const Tag = (`h${Math.min(block.level + 2, 6)}`) as 'h3';
            return (
              <Tag key={key} className="md-heading">
                {renderInline(block.text, key)}
              </Tag>
            );
          }
          case 'list':
            return block.ordered ? (
              <ol key={key} className="md-list">
                {block.items.map((item, itemIndex) => (
                  <li key={`${key}-${itemIndex}`}>{renderInline(item, `${key}-${itemIndex}`)}</li>
                ))}
              </ol>
            ) : (
              <ul key={key} className="md-list">
                {block.items.map((item, itemIndex) => (
                  <li key={`${key}-${itemIndex}`}>{renderInline(item, `${key}-${itemIndex}`)}</li>
                ))}
              </ul>
            );
          case 'quote':
            return (
              <blockquote key={key} className="md-quote">
                {renderInline(block.text, key)}
              </blockquote>
            );
          case 'hr':
            return <hr key={key} className="md-hr" />;
          case 'mono':
            return (
              <pre key={key} className="md-mono" title="未支持的语法，降级为等宽文本">
                {block.text}
              </pre>
            );
          default:
            return (
              <p key={key} className="md-para">
                {renderInline(block.text, key)}
                {streaming && index === blocks.length - 1 ? <span className="caret" /> : null}
              </p>
            );
        }
      })}
      {streaming && blocks.length === 0 ? <span className="caret" /> : null}
    </div>
  );
}
