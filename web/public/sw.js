/*
 * PiMac PWA service worker —— 只缓存「静态外壳」，绝不缓存 API 响应。
 *
 * 硬约束（验收项）：
 * - ``/api/**`` 与 WebSocket 升级请求一律直通网络，既不读缓存也不写缓存；
 * - 只对同源的构建产物（js/css/png/svg/woff 等）做 cache-first；
 * - 导航请求 network-first，离线时回落到缓存的 index.html；
 * - 非 GET、跨域、带 Authorization 的请求一律不拦截。
 */

const VERSION = 'pimac-shell-v1';
const SCOPE = self.registration ? self.registration.scope : self.location.href;
const SHELL_URL = new URL('index.html', SCOPE).href;
const SHELL_CACHE = `${VERSION}-shell`;
const SHELL_ASSETS = ['./', './index.html', './manifest.webmanifest', './icons/icon-192.png'];

const STATIC_EXT = /\.(?:js|mjs|css|png|jpg|jpeg|svg|webp|ico|woff2?|ttf|json|webmanifest)$/i;

self.addEventListener('install', (event) => {
  event.waitUntil(
    (async () => {
      const cache = await caches.open(SHELL_CACHE);
      await cache.addAll(SHELL_ASSETS.map((path) => new URL(path, SCOPE).href)).catch(() => undefined);
      await self.skipWaiting();
    })(),
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    (async () => {
      const keys = await caches.keys();
      await Promise.all(keys.filter((key) => !key.startsWith(VERSION)).map((key) => caches.delete(key)));
      await self.clients.claim();
    })(),
  );
});

function isApiRequest(url) {
  return url.pathname === '/api' || url.pathname.startsWith('/api/');
}

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') return;

  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;
  // API 与 WS：永不缓存、永不回放旧响应。
  if (isApiRequest(url) || url.pathname.startsWith('/ws')) return;

  if (request.mode === 'navigate') {
    event.respondWith(
      (async () => {
        try {
          const fresh = await fetch(request);
          const cache = await caches.open(SHELL_CACHE);
          await cache.put(SHELL_URL, fresh.clone());
          return fresh;
        } catch {
          const cache = await caches.open(SHELL_CACHE);
          const cached = (await cache.match(SHELL_URL)) || (await cache.match(new URL('./', SCOPE).href));
          return cached || Response.error();
        }
      })(),
    );
    return;
  }

  if (STATIC_EXT.test(url.pathname)) {
    event.respondWith(
      (async () => {
        const cache = await caches.open(SHELL_CACHE);
        const cached = await cache.match(request);
        if (cached) return cached;
        const fresh = await fetch(request);
        if (fresh.ok) await cache.put(request, fresh.clone());
        return fresh;
      })(),
    );
  }
});
