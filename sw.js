// Format: plex-jqh-omv-v<generation>-<YYYY-MM-DD><letter si 2e deploiement du
// jour>. La generation ne bouge que sur une refonte de fond adossee a un ADR ;
// la date bouge a chaque deploiement. Parse par version.js, affiche en pied de
// page. Convention detaillee : CLAUDE.md § Versioning and propagation.
var CACHE = 'plex-jqh-omv-v8-2026-12-30e';
var FILES = ['./', './app.js', './version.js', './preconnect.js', './install-hint.js', './fallback.html', './fallback.js', './debug.html', './debug.js', './manifest.json', './dm-sans-latin-v17.woff2', './jetbrains-mono-latin-v24.woff2', './icon-192-v4.png', './icon-512-v4.png', './icon-maskable-v3.png', './icon-monochrome-v3.png'];

// What index.html needs to start: the page and the scripts it loads. The rest
// (icons, fonts, side pages) is fetched on demand when missing.
var ESSENTIAL = ['./', './app.js', './version.js', './preconnect.js', './install-hint.js'];
// Per file, body included: a request that hangs must not hold the update.
var PRECACHE_TIMEOUT_MS = 30000;

// Three non-obvious requirements stacked here:
// 1. An ESSENTIAL file that is missing fails the install, so the previous
//    complete version stays in place; the browser retries at the next update
//    check. Until 2026-12-30 every file was optional: a partial cache replaced
//    a complete one, and the next opening on a silent network stayed on the
//    splash logo. The other files stay tolerant: addAll would let a missing
//    icon lock the user out of the new version.
// 2. By default a plain fetch goes through the browser HTTP cache, which
//    can serve a stale older copy of the asset and silently precache it
//    into our brand-new CACHE — defeating the whole point of the bump.
//    Wrap each URL in Request(..., { cache: 'reload' }) to force a fresh
//    network read for every precached asset.
// 3. 2026-12-24 — the cache is created only once every fetch has settled. Its
//    name is what version.js shows: created first, it announced the next
//    version (with a ✓) while the old one was still running.
function isEssential(f) { return ESSENTIAL.indexOf(f) >= 0; }

function fetchFile(f) {
  var ctrl = new AbortController();
  var timer = setTimeout(function(){ ctrl.abort(); }, PRECACHE_TIMEOUT_MS);
  return fetch(new Request(f, { cache: 'reload', signal: ctrl.signal })).then(function(r){
    if (!r.ok) throw new Error(f + ' HTTP ' + r.status);
    // Read a copy to the end: headers alone do not prove the file arrived.
    return r.clone().arrayBuffer().then(function(){ return r; });
  }).then(function(r){ clearTimeout(timer); return r; }, function(err){
    clearTimeout(timer);
    if (isEssential(f)) throw err;
    return null;
  });
}

function precache() {
  return Promise.all(FILES.map(fetchFile)).then(function(resps){
    return caches.has(CACHE).then(function(existed){
      return caches.open(CACHE).then(function(c){
        return Promise.all(resps.map(function(r, i){
          return r && c.put(FILES[i], r).catch(function(err){
            if (isEssential(FILES[i])) throw err;
          });
        }));
      }).catch(function(err){
        // Storage refused an essential file: leave no partial cache behind,
        // version.js would announce it.
        return (existed ? Promise.resolve() : caches.delete(CACHE)).then(function(){ throw err; });
      });
    });
  });
}

self.addEventListener('install', function(e) {
  e.waitUntil(precache());
  self.skipWaiting();
});

self.addEventListener('activate', function(e) {
  e.waitUntil(
    caches.keys().then(function(names) {
      return Promise.all(names.filter(function(n) { return n !== CACHE; }).map(function(n) { return caches.delete(n); }));
    }).then(function() {
      // Self-heal: the browser can evict CacheStorage (storage pressure,
      // partial browsing-data cleanup) while the SW registration survives —
      // observed 2026-06-12 on desktop: SW active but cache gone, so offline
      // mode was dead and debug/footer showed no version (both derive it
      // from the cache name). Rebuild the precache when it's empty. Only
      // covers evictions that happened before this SW version activates;
      // an eviction during the SW's lifetime still waits for the next bump.
      return caches.open(CACHE).then(function(c) {
        return c.keys().then(function(keys) {
          return keys.length ? null : precache().catch(function(){});
        });
      });
    }).then(function() {
      return self.clients.claim();
    })
  );
});

self.addEventListener('fetch', function(e) {
  // Only cache our own files on same origin, let everything else pass through
  var url = new URL(e.request.url);
  if (url.origin !== self.location.origin) return;
  // 2026-11-07 — sw.js is never served from nor written to the cache: the ✓
  // mark (version.js) re-reads it from the network to tell "latest published".
  // Without this the miss-refill below cached it on the first check and every
  // later check read the RUNNING name back — ✓ after a deploy (pock#68).
  if (url.pathname.endsWith('/sw.js')) return;
  e.respondWith(
    caches.match(e.request, {ignoreSearch: true}).then(function(r) {
      // On cache miss (e.g. a file that failed to precache during install),
      // bypass the browser's HTTP cache and force a network fetch — otherwise
      // a stale older version may be served from the browser HTTP cache.
      if (r) return r;
      return fetch(e.request, { cache: 'reload' }).then(function(resp) {
        // Refill the cache on miss: this is the continuous half of the
        // self-heal (the activate-time rebuild only runs once per SW
        // version). After a CacheStorage eviction, normal browsing
        // restores offline support file by file. Same-origin GETs only
        // (already filtered above), successful responses only.
        if (e.request.method === 'GET' && resp.ok) {
          var copy = resp.clone();
          caches.open(CACHE).then(function(c) { c.put(e.request, copy); }).catch(function(){});
        }
        return resp;
      });
    })
  );
});
