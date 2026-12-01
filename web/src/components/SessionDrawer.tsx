import type { ReactElement } from 'react';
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
  if (!state.sessionsOpen) return null;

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

        <div className="drawer-actions">
          <button type="button" className="btn primary small" data-testid="pi-new-session" onClick={() => void appModel.newSession()}>
            新建会话
          </button>
          <button type="button" className="btn ghost small" data-testid="pi-refresh-sessions" onClick={() => void appModel.refreshSessions()}>
            刷新
          </button>
        </div>

        <div className="session-list">
          {state.sessionsLoading ? <p className="field-hint">正在读取会话…</p> : null}
          {!state.sessionsLoading && state.sessions.length === 0 ? <p className="field-hint">暂无历史会话。</p> : null}
          {state.sessions.map((session) => (
            <button
              key={session.sessionId}
              type="button"
              className={session.sessionId === state.activeSessionId ? 'session active' : 'session'}
              onClick={() => void appModel.selectSession(session.sessionId)}
            >
              <span className="session-title">{session.title || session.sessionId}</span>
              <span className="session-meta">
                {formatDate(session.updatedAt)} · {session.messageCount ?? 0} 条
              </span>
            </button>
          ))}
        </div>
      </aside>
    </div>
  );
}
