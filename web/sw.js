/* Travel Cat service worker — offline shell cache.
 * NOTE: service workers require a secure context. Served over plain http://travel.cat
 * this file never registers (app.js skips it there); it is the offline shell for when
 * Travel Cat is fronted by TLS (and on localhost, where the web sim exercises it).
 * Chrome's install checks do not look at it — the secure origin is what they require.
 * See docs/DESIGN.md §7. */
const BUILD = '__BUILD_ID__';
const CACHE = 'travelcat-shell-v4-' + BUILD;
const SHELL = [
  './',
  'index.html',
  'css/app.css?v=' + BUILD,
  'js/app.js?v=' + BUILD,
  'manifest.webmanifest',
  'icons/icon.svg',
  'icons/icon-192.png',
  'icons/icon-512.png',
  'icons/maskable-192.png',
  'icons/maskable-512.png',
  'icons/apple-touch-icon.png'
];

self.addEventListener('install', (e) => {
  e.waitUntil(
    caches.open(CACHE)
      .then((c) => c.addAll(SHELL))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (e) => {
  e.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

function cachePut(req, res) {
  if (!res || !res.ok) return;
  let copy;
  try { copy = res.clone(); } catch (err) { return; }
  caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {});
}

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  // The router's state API is live truth: always network, never cached.
  if (url.pathname.includes('/cgi-bin/')) return;

  if (req.mode === 'navigate') {
    // Network-first for pages so app updates land; cached shell only as a fallback.
    e.respondWith(
      fetch(req)
        .then((res) => { cachePut(req, res); return res; })
        .catch(() => caches.match(new URL('./', self.location).href, { ignoreSearch: true })
          .then((hit) => hit || caches.match(new URL('index.html', self.location).href, { ignoreSearch: true })))
    );
    return;
  }

  // An extra's page script is versioned (?v=) and an update changes it under the same address: the bundle is
  // asked first, so a new version is never answered from an old copy; the cached copy only covers no internet.
  if (url.pathname.includes('/travelcat/extras/')) {
    e.respondWith(fetch(req).catch(() => caches.match(req)));
    return;
  }

  e.respondWith(
    caches.match(req, { ignoreSearch: true }).then((hit) => hit || fetch(req).then((res) => {
      cachePut(req, res);
      return res;
    }))
  );
});
