/* Travel Cat service worker — shell cache.
 * NOTE: service workers require a secure context. Served over http://travel.cat
 * this file never registers (see app.js); it exists so the app is install-grade
 * if ever fronted by TLS. Design decision — see docs/DESIGN.md §7. */
const CACHE = 'travelcat-shell-v1';
const SHELL = [
  './',
  'index.html',
  'css/app.css',
  'js/app.js',
  'manifest.webmanifest',
  'icons/icon.svg',
  'icons/apple-touch-icon.png'
];

self.addEventListener('install', (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', (e) => {
  e.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

/* State API must always hit the network (it's the router's live truth);
 * the static shell is cache-first. */
self.addEventListener('fetch', (e) => {
  const url = new URL(e.request.url);
  if (url.pathname.startsWith('/cgi-bin/')) return; // network only
  e.respondWith(
    caches.match(e.request, { ignoreSearch: true }).then((hit) => hit || fetch(e.request))
  );
});
