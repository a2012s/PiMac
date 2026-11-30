import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

/**
 * 手机端 PWA 的构建配置。
 *
 * 生产形态：PiCore 自己托管 `dist/`，页面与 `/api` 同源，无需代理。
 * 本地验证形态：`npm run preview` 起静态外壳，用代理把 `/api`（含 WebSocket 升级）
 * 转发到真实 PiCore，避免改动 picore 侧（本轮禁止修改 picore）。
 */
const proxyTarget = process.env.PIMAC_PROXY_TARGET ?? 'http://127.0.0.1:8787';

const proxy = {
  '/api': {
    target: proxyTarget,
    changeOrigin: false,
    ws: true,
  },
};

export default defineConfig({
  base: './',
  plugins: [react()],
  server: { host: '127.0.0.1', port: 5173, proxy },
  preview: { host: '127.0.0.1', port: 4173, proxy },
  build: {
    target: 'es2022',
    outDir: 'dist',
    sourcemap: false,
  },
});
