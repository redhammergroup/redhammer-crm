// Red Hammer CRM -> phone notifications (web push), sent straight from the CRM app on each phone.
// No extra app: each person taps "Turn on notifications" in the CRM, which saves that phone in push_subs.
//
// The database queues notifications in push_outbox (notifications-setup.sql: appointments, reminders,
// new leads, assigned leads, delete requests) and calls this function, which sends them to every
// phone of that person. Phones that were turned off or uninstalled are forgotten.
// The first call makes the app's own push keys (VAPID) and keeps them in push_config. Nothing to set up.
// SUPABASE_DB_URL is provided by Supabase automatically.

import postgres from "npm:postgres@3.4.5";

const SUBJECT = "mailto:redhammer.exteriors@gmail.com";
const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });

// --- web push (RFC 8291 message encryption, RFC 8292 VAPID), WebCrypto only ---
const enc = new TextEncoder();
const b64u = (b) => { let s = ""; for (const x of new Uint8Array(b)) s += String.fromCharCode(x); return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, ""); };
const unb64u = (s) => { s = String(s).replace(/-/g, "+").replace(/_/g, "/"); while (s.length % 4) s += "="; return Uint8Array.from(atob(s), (c) => c.charCodeAt(0)); };
const cat = (...a) => { const out = new Uint8Array(a.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of a) { out.set(x, i); i += x.length; } return out; };
async function hmac(key, data) {
  const k = await crypto.subtle.importKey("raw", key, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, data));
}
// A P-256 public key (65 bytes) and private value as a JWK
const jwkFor = (pub, d) => ({ kty: "EC", crv: "P-256", x: b64u(pub.slice(1, 33)), y: b64u(pub.slice(33, 65)), ...(d ? { d } : {}), ext: true });

// Encrypts a message for one phone. asKeys/salt are only passed by the test.
async function encryptPayload(text, p256dh, authSecret, asKeys, salt) {
  const ua = unb64u(p256dh), auth = unb64u(authSecret);
  let asPriv, asPub;
  if (asKeys) {
    asPub = unb64u(asKeys.pub);
    asPriv = await crypto.subtle.importKey("jwk", jwkFor(asPub, asKeys.d), { name: "ECDH", namedCurve: "P-256" }, false, ["deriveBits"]);
  } else {
    const kp = await crypto.subtle.generateKey({ name: "ECDH", namedCurve: "P-256" }, true, ["deriveBits"]);
    asPriv = kp.privateKey; asPub = new Uint8Array(await crypto.subtle.exportKey("raw", kp.publicKey));
  }
  salt = salt ? unb64u(salt) : crypto.getRandomValues(new Uint8Array(16));
  const uaKey = await crypto.subtle.importKey("raw", ua, { name: "ECDH", namedCurve: "P-256" }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: uaKey }, asPriv, 256));
  const prkKey = await hmac(auth, shared);
  const ikm = await hmac(prkKey, cat(enc.encode("WebPush: info\0"), ua, asPub, new Uint8Array([1])));
  const prk = await hmac(salt, ikm);
  const cek = (await hmac(prk, enc.encode("Content-Encoding: aes128gcm\0\x01"))).slice(0, 16);
  const nonce = (await hmac(prk, enc.encode("Content-Encoding: nonce\0\x01"))).slice(0, 12);
  const key = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, cat(enc.encode(text), new Uint8Array([2]))));
  const header = cat(salt, new Uint8Array([0, 0, 16, 0]), new Uint8Array([asPub.length]), asPub); // record size 4096
  return cat(header, sealed);
}
// Signs the "this is Red Hammer" token a push service asks for
async function vapidAuth(endpoint, vapid) {
  const now = Math.floor(Date.now() / 1000);
  const unsigned = b64u(enc.encode(JSON.stringify({ typ: "JWT", alg: "ES256" }))) + "." +
    b64u(enc.encode(JSON.stringify({ aud: new URL(endpoint).origin, exp: now + 12 * 3600, sub: SUBJECT })));
  const key = await crypto.subtle.importKey("jwk", jwkFor(unb64u(vapid.pub), vapid.d), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, enc.encode(unsigned));
  return `vapid t=${unsigned}.${b64u(sig)}, k=${vapid.pub}`;
}
async function newVapid() {
  const kp = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign"]);
  const pub = b64u(await crypto.subtle.exportKey("raw", kp.publicKey)), d = (await crypto.subtle.exportKey("jwk", kp.privateKey)).d;
  return { pub, d };
}
async function sendPush(sub, msg, vapid, ttl, urgent) {
  const body = await encryptPayload(JSON.stringify(msg), sub.p256dh, sub.auth);
  return fetch(sub.endpoint, {
    method: "POST",
    headers: { authorization: await vapidAuth(sub.endpoint, vapid), "content-encoding": "aes128gcm", "content-type": "application/octet-stream",
      ttl: String(ttl), urgency: urgent ? "high" : "normal" },
    body,
  });
}
// --- end web push ---

Deno.serve(async (req) => {
  try {
    const [cfg] = await sql`select secret, vapid_public, vapid_private from public.push_config where id = 1`;
    if (!cfg || req.headers.get("x-push-secret") !== cfg.secret) return new Response("no", { status: 401 });
    let vapid = cfg.vapid_public && cfg.vapid_private ? { pub: cfg.vapid_public, d: cfg.vapid_private } : null;
    if (!vapid) {
      vapid = await newVapid();
      await sql`update public.push_config set vapid_public = ${vapid.pub}, vapid_private = ${vapid.d} where id = 1`;
    }

    // claim what's waiting, so two runs never send the same one twice
    const jobs = await sql`
      update public.push_outbox set sent_at = now()
      where id in (select id from public.push_outbox where sent_at is null and created_at > now() - interval '1 day'
                   order by id limit 300 for update skip locked)
      returning id, email, title, body, url, tag, ttl, urgent`;
    let sent = 0, failed = 0, gone = 0;
    const subsFor = new Map();
    for (const m of jobs) {
      const who = String(m.email || "").toLowerCase();
      if (!subsFor.has(who)) subsFor.set(who, await sql`select endpoint, p256dh, auth from public.push_subs where lower(email) = ${who}`);
      const results = [];
      for (const s of subsFor.get(who)) {
        try {
          const r = await sendPush(s, { title: m.title, body: m.body, url: m.url, tag: m.tag }, vapid, m.ttl || 3600, m.urgent);
          if (r.status === 404 || r.status === 410) { await sql`delete from public.push_subs where endpoint = ${s.endpoint}`; gone++; results.push("gone"); }
          else if (!r.ok) { failed++; results.push(`${r.status} ${(await r.text()).slice(0, 120)}`); }
          else { sent++; results.push("ok"); await sql`update public.push_subs set last_ok = now() where endpoint = ${s.endpoint}`; }
        } catch (e) { failed++; results.push(String((e as Error)?.message || e).slice(0, 120)); }
      }
      await sql`update public.push_outbox set result = ${results.length ? results.join("; ") : "no phones"} where id = ${m.id}`;
    }
    await sql`delete from public.push_outbox where created_at < now() - interval '14 days'`;
    await sql`update public.push_config set last_run = now(), last_error = null where id = 1`;
    return Response.json({ messages: jobs.length, sent, failed, gone });
  } catch (e) {
    const msg = String((e as Error)?.message || e);
    console.error(msg);
    await sql`update public.push_config set last_run = now(), last_error = ${msg} where id = 1`.catch(() => {});
    return new Response(msg, { status: 500 });
  }
});
