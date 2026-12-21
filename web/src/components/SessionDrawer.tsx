import { useEffect, useState, type ReactElement } from 'react';
import { appModel } from '../state/model';
import { useModel } from '../hooks/useModel';

function formatDate(unixSeconds?: number): string {
  if (!unixSeconds) return '';
  const date = new Date(unixSeconds * 1000);
  const pad = (value: number): string => String(value).padStart(2, '0');
  return `${date.getMonth() + 1}/${date.getDate()} ${pad(date.getHours())}:${pad(date.getMinutes())}`;
}

export function SessionDrawer(): ReactElement | null {
  const state = useModel();
  const [keyword, setKeyword] = useState(state.searchKeyword);
  const [menuId, setMenuId] = useState<string | null>(null);
  const [renamingId, setRenamingId] = useState<string | null>(null);
  const [renameText, setRenameText] = useState('');
  const [confirmDeleteId, setConfirmDeleteId] = useState<string | null>(null);

  // 搜索防抖：输入停顿 250ms 再请求服务端（服务端按标题/路径匹配）。
  useEffect(() => {
    const timer = window.setTimeout(() => {
      void appModel.searchSessions(keyword.trim());
    }, 250);
    return () => window.clearTimeout(timer);
  }, [keyword]);

  // 关闭抽屉时收起临时菜单，并同步项目切换后的搜索词。
  useEffect(() => {
    if (!state.sessionsOpen) {
      setMenuId(null);
      setRenamingId(null);
      setConfirmDeleteId(null);
      setKeyword(state.searchKeyword);
    }
  }, [state.sessionsOpen, state.searchKeyword]);

  if (!state.sessionsOpen) return null;

  const submitRename = (sessionId: string): void => {
    const next = renameText.trim();
    if (!next) return;
    void appModel.renameSession(sessionId, next);
    setRenamingId(null);
  };

  return (
    <div className="drawer-layer" role="dialog" aria-modal="true">
      <button type="button" className="drawer-backdrop" aria-label="关闭" onClick={() => appModel.openSessions(false)} />
      <aside className="drawer">
        <header className="drawer-head">
          <h2>会话</h2>
          <button type="button" className="btn ghost small" onClick={() => appModel.openSessions(false)}>
            关闭
          </button>
        </header>

        {state.projects.length > 1 ? (
          <label className="field drawer-field">
            <span className="field-label">项目</span>
            <select value={state.activeProjectId} onChange={(event) => void appModel.selectProject(event.target.value)}>
              {state.projects.map((project) => (
                <option key={project.projectId} value={project.projectId}>
                  {project.name || project.path || project.projectId}
                </option>
              ))}
            </select>
          </label>
        ) : null}

        <label className="field drawer-field">
          <span className="field-label">搜索会话</span>
          <input
            type="search"
            data-testid="pi-session-search"
            value={keyword}
            placeholder="标题 / 路径关键词"
            onChange={(event) => setKeyword(event.target.value)}
          />
        </label>

        <div className="drawer-actions">
          <button type="button" className="btn primary small" data-testid="pi-new-session" onClick={() => void appModel.newSession()}>
            新建会话
          </button>
          <button type="button" className="btn ghost small" data-testid="pi-refresh-sessions" onClick={() => void appModel.refreshSessions()}>
            刷新
          </button>
          <button
            type="button"
            className="btn ghost small"
            data-testid="pi-compact-session"
            disabled={state.readonly || !state.activeProjectId}
            onClick={() => appModel.compactSession()}
          >
            压缩上下文
          </button>
        </div>

        <div className="session-list">
          {state.sessionsLoading ? <p className="field-hint">正在读取会话…</p> : null}
          {!state.sessionsLoading && state.sessions.length === 0 ? (
            <p className="field-hint">{state.searchKeyword.trim() ? '没有匹配的会话。' : '暂无历史会话。'}</p>
          ) : null}
          {state.sessions.map((session) => (
            <div key={session.sessionId} className="session-row">
              <button
                type="button"
                className={session.sessionId === state.activeSessionId ? 'session active' : 'session'}
                onClick={() => void appModel.selectSession(session.sessionId)}
              >
                <span className="session-title">{session.title || session.sessionId}</span>
                <span className="session-meta">
                  {formatDate(session.updatedAt)} · {session.messageCount ?? 0} 条
                </span>
              </button>
              <button
                type="button"
                className="btn ghost small session-more"
                aria-label="会话操作"
                data-testid={`pi-session-menu-${session.sessionId}`}
                onClick={() => {
                  setMenuId(menuId === session.sessionId ? null : session.sessionId);
                  setConfirmDeleteId(null);
                  setRenamingId(null);
                }}
              >
                ⋯
              </button>

              {menuId === session.sessionId ? (
                <div className="session-actions">
                  {renamingId === session.sessionId ? (
                    <div className="session-rename">
                      <input
                        type="text"
                        data-testid="pi-session-rename-input"
                        value={renameText}
                        placeholder="新会话名"
                        onChange={(event) => setRenameText(event.target.value)}
                        onKeyDown={(event) => {
                          if (event.key === 'Enter') submitRename(session.sessionId);
                          if (event.key === 'Escape') setRenamingId(null);
                        }}
                      />
                      <button
                        type="button"
                        className="btn primary small"
                        data-testid="pi-session-rename-save"
                        disabled={!renameText.trim()}
                        onClick={() => submitRename(session.sessionId)}
                      >
                        保存
                      </button>
                      <button type="button" className="btn ghost small" onClick={() => setRenamingId(null)}>
                        取消
                      </button>
                    </div>
                  ) : (
                    <>
                      <button
                        type="button"
                        className="btn ghost small"
                        data-testid="pi-session-rename"
                        onClick={() => {
                          setRenamingId(session.sessionId);
                          setRenameText(session.title ?? '');
                        }}
                      >
                        重命名
                      </button>
                      <button
                        type="button"
                        className="btn ghost small"
                        data-testid="pi-session-clone"
                        onClick={() => void appModel.cloneSession(session.sessionId)}
                      >
                        克隆
                      </button>
                      <button
                        type="button"
                        className="btn ghost small"
                        data-testid="pi-session-export"
                        onClick={() => void appModel.exportSession(session.sessionId)}
                      >
                        导出
                      </button>
                      {confirmDeleteId === session.sessionId ? (
                        <button
                          type="button"
                          className="btn stop small"
                          data-testid="pi-session-delete-confirm"
                          onClick={() => {
                            setConfirmDeleteId(null);
                            void appModel.deleteSession(session.sessionId);
                          }}
                        >
                          确认删除
                        </button>
                      ) : (
                        <button
                          type="button"
                          className="btn ghost small"
                          data-testid="pi-session-delete"
                          onClick={() => setConfirmDeleteId(session.sessionId)}
                        >
                          删除
                        </button>
                      )}
                    </>
                  )}
                </div>
              ) : null}
            </div>
          ))}
        </div>
      </aside>
    </div>
  );
}
