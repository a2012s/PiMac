import type { ReactElement } from 'react';
import { appModel } from '../state/model';
import { useModel } from '../hooks/useModel';

function parentPath(path: string): string {
  const trimmed = path.replace(/\/+$/, '');
  const index = trimmed.lastIndexOf('/');
  return index <= 0 ? '' : trimmed.slice(0, index);
}

function formatSize(bytes?: number): string {
  if (!bytes) return '';
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
}

export function FilesScreen(): ReactElement | null {
  const state = useModel();
  if (!state.filesOpen) return null;

  const preview = state.filePreview;

  return (
    <div className="overlay" role="dialog" aria-modal="true">
      <header className="overlay-head">
        <button type="button" className="btn ghost small" onClick={() => appModel.closeFiles()}>
          返回
        </button>
        <h2>只读浏览</h2>
        <span className="badge">只读</span>
      </header>

      <div className="tabs">
        <button
          type="button"
          className={state.filesTab === 'files' ? 'tab active' : 'tab'}
          onClick={() => appModel.setFilesTab('files')}
        >
          文件
        </button>
        <button
          type="button"
          className={state.filesTab === 'diff' ? 'tab active' : 'tab'}
          onClick={() => appModel.setFilesTab('diff')}
        >
          改动 {state.changes.length > 0 ? `(${state.changes.length})` : ''}
        </button>
      </div>

      {state.filesTab === 'files' ? (
        <div className="overlay-body">
          <div className="breadcrumb">
            <button type="button" className="btn ghost small" onClick={() => void appModel.loadFiles('')}>
              /
            </button>
            <span className="path mono">{state.filesPath ? `/${state.filesPath}` : '/'}</span>
            {state.filesPath ? (
              <button type="button" className="btn ghost small" onClick={() => void appModel.loadFiles(parentPath(state.filesPath))}>
                上一级
              </button>
            ) : null}
          </div>

          {state.filesLoading ? <p className="field-hint">读取中…</p> : null}
          {state.filesError ? <p className="form-error">{state.filesError}</p> : null}

          <ul className="file-list">
            {state.files.map((entry) => (
              <li key={entry.path}>
                <button
                  type="button"
                  className="file-row"
                  onClick={() => (entry.type === 'directory' ? void appModel.loadFiles(entry.path) : void appModel.openFile(entry.path))}
                >
                  <span className="file-icon">{entry.type === 'directory' ? '📁' : '📄'}</span>
                  <span className="file-name">{entry.name}</span>
                  <span className="file-size">{entry.type === 'directory' ? '' : formatSize(entry.size)}</span>
                </button>
              </li>
            ))}
          </ul>
          {!state.filesLoading && state.files.length === 0 && !state.filesError ? <p className="field-hint">目录为空。</p> : null}
        </div>
      ) : (
        <div className="overlay-body">
          <div className="drawer-actions">
            <button type="button" className="btn ghost small" onClick={() => void appModel.loadChanges()}>
              刷新改动
            </button>
            {state.changesLoading ? <span className="field-hint">读取中…</span> : null}
          </div>
          {state.changesError ? <p className="field-hint">{state.changesError}</p> : null}
          {state.changes.length === 0 && !state.changesLoading && !state.changesError ? (
            <p className="field-hint">工作区没有未提交改动。</p>
          ) : null}
          <ul className="file-list">
            {state.changes.map((change) => (
              <li key={`${change.status}-${change.path}`}>
                <button type="button" className="file-row" onClick={() => void appModel.loadDiff(change.path)}>
                  <span className={`stat stat-${change.status?.[0] ?? '?'}`}>{change.status}</span>
                  <span className="file-name mono">{change.path}</span>
                  <span className="file-size">
                    {change.additions ? `+${change.additions}` : ''} {change.deletions ? `-${change.deletions}` : ''}
                  </span>
                </button>
              </li>
            ))}
          </ul>

          {state.diffLoading ? <p className="field-hint">读取 diff…</p> : null}
          {state.diff ? (
            <div className="diff">
              <div className="diff-head mono">
                {state.diff.path} · {state.diff.lineCount} 行{state.diff.truncated ? '（已截断）' : ''}
              </div>
              <pre className="diff-body mono">
                {state.diff.diff.split('\n').map((line, index) => {
                  const kind = line.startsWith('+++') || line.startsWith('---')
                    ? 'meta'
                    : line.startsWith('@@')
                      ? 'hunk'
                      : line.startsWith('+')
                        ? 'add'
                        : line.startsWith('-')
                          ? 'del'
                          : 'ctx';
                  return (
                    // eslint-disable-next-line react/no-array-index-key
                    <span key={`${index}-${kind}`} className={`diff-line ${kind}`}>
                      {line || ' '}
                      {'\n'}
                    </span>
                  );
                })}
              </pre>
            </div>
          ) : null}
        </div>
      )}

      {preview ? (
        <div className="preview-layer" role="dialog" aria-modal="true">
          <header className="overlay-head">
            <button type="button" className="btn ghost small" onClick={() => appModel.closePreview()}>
              关闭
            </button>
            <h3 className="mono ellipsis">{preview.path}</h3>
            <span className="badge">
              {preview.mime} · {formatSize(preview.size)}
            </span>
          </header>
          <pre className="preview-body mono">
            {preview.text}
            {preview.truncated ? '\n…（服务端返回已截断）' : ''}
          </pre>
        </div>
      ) : null}
    </div>
  );
}
