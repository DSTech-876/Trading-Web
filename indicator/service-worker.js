/* IT Guru – Service Worker (Feature 14: PWA / Push Notifications)
 *
 * Responsibilities:
 *  1. Cache static assets for offline access (App Shell strategy).
 *  2. Serve cached assets when the network is unavailable.
 *  3. Expose a push-notification path so the Web Push API can deliver
 *     true background notifications even when the browser tab is closed.
 */

/* Bump on every deploy that changes the app shell. The activate handler
 * deletes every other cache so clients never keep serving stale code. */
const CACHE_NAME = "itguru-indicator-v2";

/* Static assets to pre-cache during install */
const PRECACHE_URLS = [
  "./",
  "./index.html",
  "./style.css",
  "./indicator.js",
  "./manifest.json"
];

/* Only the app shell is cached. API calls, auth and market data are always live. */
const NEVER_CACHE = [/\/api\//, /\.php(\?|$)/, /\/mt5\//];
const APP_SHELL_EXT = /\.(?:html|js|css|json)$/;

/* ---- Install: pre-cache shell assets ---- */
self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME).then((cache) => cache.addAll(PRECACHE_URLS))
  );
  self.skipWaiting();
});

/* ---- Activate: clean up old caches ---- */
self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys().then((names) =>
      Promise.all(
        names
          .filter((name) => name !== CACHE_NAME)
          .map((name) => caches.delete(name))
      )
    )
  );
  self.clients.claim();
});

/* ---- Fetch ----
 * App shell (HTML/JS/CSS/JSON): NETWORK-FIRST, cache as offline fallback.
 *   The previous cache-first policy kept serving an old indicator.js after a
 *   deploy — the trading logic in the browser silently lagged the server, and
 *   the only cure was a manual cache clear. Network-first guarantees the live
 *   code once online while still working offline.
 * Everything else same-origin (images, fonts): cache-first.
 * API / PHP / MT5 bridge: never intercepted.
 */
self.addEventListener("fetch", (event) => {
  if (event.request.method !== "GET") return;
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return;
  if (NEVER_CACHE.some((re) => re.test(url.pathname))) return;

  const isShell = event.request.mode === "navigate" || APP_SHELL_EXT.test(url.pathname) || url.pathname.endsWith("/");
  event.respondWith(isShell ? networkFirst(event.request) : cacheFirst(event.request));
});

function cacheable(response) {
  return response && response.status === 200 && response.type !== "opaque";
}

async function networkFirst(request) {
  const cache = await caches.open(CACHE_NAME);
  try {
    const response = await fetch(request, { cache: "no-cache" });
    if (cacheable(response)) cache.put(request, response.clone());
    return response;
  } catch (e) {
    const cached = await cache.match(request, { ignoreSearch: true });
    if (cached) return cached;
    throw e;
  }
}

async function cacheFirst(request) {
  const cached = await caches.match(request);
  if (cached) return cached;
  const response = await fetch(request);
  if (cacheable(response)) {
    const cache = await caches.open(CACHE_NAME);
    cache.put(request, response.clone());
  }
  return response;
}

/* ---- Push: handle incoming push messages ---- */
self.addEventListener("push", (event) => {
  let data = { title: "IT Guru Alert", body: "A new trading signal has fired.", icon: "./favicon.ico", badge: "./favicon.ico" };
  try {
    if (event.data) data = { ...data, ...event.data.json() };
  } catch (e) { /* malformed JSON — use defaults */ }

  event.waitUntil(
    self.registration.showNotification(data.title, {
      body:    data.body,
      icon:    data.icon,
      badge:   data.badge,
      tag:     data.tag    || "itguru-signal",
      data:    data.url    || "/indicator/",
      vibrate: [200, 100, 200],
      requireInteraction: data.requireInteraction || false
    })
  );
});

/* ---- Notification click: focus / open the indicator tab ---- */
self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const targetUrl = event.notification.data || "/indicator/";
  event.waitUntil(
    self.clients.matchAll({ type: "window", includeUncontrolled: true }).then((clientList) => {
      for (const client of clientList) {
        if (client.url.includes("/indicator/") && "focus" in client) return client.focus();
      }
      return self.clients.openWindow(targetUrl);
    })
  );
});
