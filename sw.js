/* Red Hammer CRM offline support: keeps a copy of the app on the device so it opens with no signal.
   Live data (Supabase) and alerts (ntfy) always go to the network and are never cached here.
   Also shows the CRM's own notifications (web push, sent by the push-send function) and opens the lead when one is tapped. */
const CACHE = "rh-app-v4";
const SHELL = ["./", "./index.html", "./manifest.json", "./icon-192.png", "./icon-512.png", "./apple-touch-icon.png"];

self.addEventListener("install", e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener("activate", e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});

self.addEventListener("fetch", e => {
  const r = e.request;
  if (r.method !== "GET") return;
  const u = new URL(r.url);
  if (u.hostname.endsWith("supabase.co") || u.hostname === "ntfy.sh") return;
  if (u.origin === location.origin && u.searchParams.has("check")) return; /* update check must see the real file */

  /* the app page: newest from the network, saved copy if there's no signal (or it takes over 4 seconds) */
  /* other pages on the site (the customer estimate page) go straight to the network */
  if (u.origin === location.origin && r.mode === "navigate" && !/\/(index\.html)?$/.test(u.pathname)) return;
  if (r.mode === "navigate" || (u.origin === location.origin && /\/(index\.html)?$/.test(u.pathname))) {
    /* no-cache: always ask GitHub for the newest page (it otherwise lets browsers reuse a copy for 10 minutes) */
    const net = fetch(r.url, {cache: "no-cache", credentials: "same-origin"}).then(res => { if (res.ok) { const cp = res.clone(); caches.open(CACHE).then(c => c.put("./index.html", cp)); } return res; });
    const slow = new Promise(ok => setTimeout(ok, 4000));
    e.respondWith(
      Promise.race([net, slow])
        .then(res => res || caches.match("./index.html").then(hit => hit || net))
        .catch(() => caches.match("./index.html"))
    );
    return;
  }

  /* icons, fonts and libraries: saved copy first, fetch and keep it if missing */
  e.respondWith(caches.match(r).then(hit => hit || fetch(r).then(res => {
    if (res.ok || res.type === "opaque") { const cp = res.clone(); caches.open(CACHE).then(c => c.put(r, cp)); }
    return res;
  })));
});

/* ---------- notifications ---------- */
self.addEventListener("push", e => {
  let m = {};
  try { m = e.data ? e.data.json() : {}; } catch (err) { m = {title: "Red Hammer", body: e.data ? e.data.text() : ""}; }
  const alarm = /^(alarm|rem)-/.test(m.tag || "");
  e.waitUntil(self.registration.showNotification(m.title || "Red Hammer", {
    body: m.body || "", tag: m.tag || undefined, renotify: !!m.tag, data: {url: m.url || "./"},
    icon: "icon-192.png", badge: "icon-192.png",
    requireInteraction: alarm, vibrate: alarm ? [400, 200, 400, 200, 400] : [200]
  }));
});
/* tapping one opens the lead: in the CRM if it's already open, otherwise in a new window */
self.addEventListener("notificationclick", e => {
  e.notification.close();
  const url = new URL((e.notification.data && e.notification.data.url) || "./", self.location.href).href;
  const job = new URL(url).searchParams.get("job");
  e.waitUntil(self.clients.matchAll({type: "window", includeUncontrolled: true}).then(list => {
    const open = list.find(c => c.url.startsWith(self.registration.scope));
    if (open) { if (job) open.postMessage({openJob: job}); return open.focus(); }
    return self.clients.openWindow(url);
  }));
});
