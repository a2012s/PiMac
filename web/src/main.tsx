import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App';
import './styles.css';

const container = document.getElementById('root');
if (!container) throw new Error('缺少 #root 挂载点');

createRoot(container).render(
  <StrictMode>
    <App />
  </StrictMode>,
);

// service worker：只缓存静态外壳，API 响应永不写入缓存（见 public/sw.js）。
// isSecureContext 覆盖 https 与 localhost/127.0.0.1，本地跑预览也能验证 SW 缓存行为。
if ('serviceWorker' in navigator && window.isSecureContext) {
  window.addEventListener('load', () => {
    void navigator.serviceWorker.register('./sw.js').catch(() => {
      /* 注册失败不影响主流程，PWA 仅损失离线外壳 */
    });
  });
}
