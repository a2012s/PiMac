"""内置最小前端（调试用）与静态资源。

v0.1 的正式 UI 在 Mac App / PWA 里，PiCore 只提供：

- ``GET /``：一个极简自检页（显示健康状态、连接状态、可直接粘贴 token 连 WS）；
- ``GET /manifest.webmanifest`` 与 ``GET /sw.js``：让 ``/`` 可作为可安装 PWA；
- ``GET /static/<path>``：若存在 ``picore/static`` 目录则挂载其内容。

**不渲染 SVG**（PRD FR-504），静态目录里出现 ``.svg`` 一律 404。
"""

from __future__ import annotations

import mimetypes
from pathlib import Path
from typing import Any

from fastapi import APIRouter, Response
from fastapi.responses import HTMLResponse, JSONResponse

STATIC_ROOT = Path(__file__).resolve().parent.parent / "static"

INDEX_HTML = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>PiCore 自检</title>
<style>
  :root { color-scheme: light dark; }
  body { font: 14px/1.6 -apple-system, "SF Mono", monospace; margin: 24px; max-width: 760px; }
  h1 { font-size: 18px; }
  pre { background: rgba(127,127,127,.12); padding: 12px; border-radius: 8px; overflow: auto; }
  input, button { font: inherit; padding: 4px 8px; }
</style>
</head>
<body>
<h1>PiCore 自检</h1>
<p>这是 PiCore 内置的最小调试页，正式界面请使用 PiMac App。</p>
<pre id="health">loading…</pre>
<h2>WebSocket 握手</h2>
<input id="token" placeholder="粘贴 token（可用 ?token= 传入）" size="48" />
<button id="connect">连接</button>
<pre id="ws">未连接</pre>
<script>
const params = new URLSearchParams(location.search);
const tokenInput = document.getElementById('token');
tokenInput.value = params.get('token') || '';
async function loadHealth() {
  const res = await fetch('/api/health');
  document.getElementById('health').textContent = JSON.stringify(await res.json(), null, 2);
}
document.getElementById('connect').addEventListener('click', () => {
  const scheme = location.protocol === 'https:' ? 'wss' : 'ws';
  const ws = new WebSocket(`${scheme}://${location.host}/api/ws?token=${encodeURIComponent(tokenInput.value)}`);
  const out = document.getElementById('ws');
  ws.onopen = () => {
    out.textContent = '已连接，发送握手…';
    ws.send(JSON.stringify({ type: 'client.hello', protocolVersion: '1.0', clientKind: 'debug-page' }));
  };
  ws.onmessage = (event) => { out.textContent += '\\n' + event.data; };
  ws.onerror = () => { out.textContent += '\\n连接错误（token 是否正确？）'; };
  ws.onclose = (event) => { out.textContent += `\\n已断开 code=${event.code}`; };
});
loadHealth();
</script>
</body>
</html>
"""

MANIFEST: dict[str, Any] = {
    "name": "PiCore 自检",
    "short_name": "PiCore",
    "start_url": "/",
    "display": "standalone",
    "background_color": "#111111",
    "theme_color": "#111111",
}

SERVICE_WORKER = """self.addEventListener('install', (event) => self.skipWaiting());
self.addEventListener('activate', (event) => self.clients.claim());
self.addEventListener('fetch', () => {});
"""


def create_static_router() -> APIRouter:
    router = APIRouter(include_in_schema=False)

    @router.get("/", response_class=HTMLResponse)
    def index() -> HTMLResponse:
        return HTMLResponse(INDEX_HTML)

    @router.get("/index.html", response_class=HTMLResponse)
    def index_html() -> HTMLResponse:
        return HTMLResponse(INDEX_HTML)

    @router.get("/manifest.webmanifest")
    def manifest() -> JSONResponse:
        return JSONResponse(MANIFEST, media_type="application/manifest+json")

    @router.get("/sw.js")
    def service_worker() -> Response:
        return Response(content=SERVICE_WORKER, media_type="application/javascript")

    @router.get("/static/{path:path}")
    def static_file(path: str) -> Response:
        if not STATIC_ROOT.is_dir():
            return JSONResponse({"error": {"code": "NOT_FOUND", "message": "未安装静态资源。"}}, status_code=404)
        target = (STATIC_ROOT / path).resolve()
        try:
            target.relative_to(STATIC_ROOT.resolve())
        except ValueError:
            return JSONResponse({"error": {"code": "PATH_ESCAPE", "message": "路径越界。"}}, status_code=403)
        if target.suffix.lower() == ".svg" or not target.is_file():
            return JSONResponse({"error": {"code": "NOT_FOUND", "message": "文件不存在。"}}, status_code=404)
        mime = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
        return Response(
            content=target.read_bytes(),
            media_type=mime,
            headers={"X-Content-Type-Options": "nosniff", "Cache-Control": "no-cache"},
        )

    return router
