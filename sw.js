const CACHE_NAME = 'rewind-stoc-v8.20';
const SUPABASE_JS = 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.119.2';
const urlsToCache = [
  './',
  './index.html',
  './manifest.json',
  './icon-192.png',
  './icon-512.png'
];

self.addEventListener('install', event => {
  self.skipWaiting(); // versiunea nouă devine activă imediat
  event.waitUntil(
    caches.open(CACHE_NAME).then(cache => Promise.all([
      cache.addAll(urlsToCache),
      // Biblioteca Supabase rămâne pe telefon, ca aplicația să pornească și cu internet slab
      cache.add(new Request(SUPABASE_JS, { mode: 'cors' })).catch(() => {})
    ]))
  );
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys()
      .then(names => Promise.all(names.filter(n => n !== CACHE_NAME).map(n => caches.delete(n))))
      .then(() => clients.claim())
  );
});

self.addEventListener('fetch', event => {
  const req = event.request;
  if (req.method !== 'GET') return; // salvările merg direct la server
  const url = new URL(req.url);

  // Versiune fixă de bibliotecă: din telefon, instant
  if (req.url === SUPABASE_JS) {
    event.respondWith(caches.match(SUPABASE_JS).then(hit => hit || fetch(req)));
    return;
  }

  // Datele (Supabase), fonturile și restul adreselor externe trec direct
  if (url.origin !== self.location.origin) return;

  event.respondWith(networkFirst(req));
});

// Întâi internetul; dacă întârzie peste 4 secunde sau lipsește, copia de pe telefon
async function networkFirst(req) {
  const cache = await caches.open(CACHE_NAME);
  const fromCache = () => cache.match(req, { ignoreSearch: true });

  const network = fetch(req).then(res => {
    if (res.ok) cache.put(req.mode === 'navigate' ? './index.html' : req, res.clone()).catch(() => {});
    return res;
  });
  network.catch(() => {});

  const cached = req.mode === 'navigate' ? await cache.match('./index.html') : await fromCache();
  if (!cached) return network;
  const timeout = new Promise(resolve => setTimeout(() => resolve(cached), 4000));
  return Promise.race([network.catch(() => cached), timeout]);
}

self.addEventListener('push', event => {
  let data = { title: 'Notificare Rewind', body: 'Ai o notificare nouă.' };
  if (event.data) {
    try {
      data = event.data.json();
    } catch (e) {
      data.body = event.data.text();
    }
  }

  event.waitUntil(
    self.registration.showNotification(data.title, {
      body: data.body,
      icon: './icon-192.png',
      badge: './icon-192.png',
      vibrate: [100, 50, 100],
      data: { url: data.url || './' }
    })
  );
});

// Atingerea notificării deschide aplicația: fereastra deja deschisă sau una nouă
self.addEventListener('notificationclick', event => {
  event.notification.close();
  const target = new URL((event.notification.data && event.notification.data.url) || './', self.registration.scope).href;
  event.waitUntil(
    clients.matchAll({ type: 'window', includeUncontrolled: true }).then(list => {
      const open = list.find(c => c.url.startsWith(self.registration.scope));
      return open ? open.focus() : clients.openWindow(target);
    })
  );
});
