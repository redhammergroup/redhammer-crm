// Red Hammer CRM -> send each lead company lead to the closest person.
// Called by the database (lead-routing.sql): right after such a lead comes in, every 2 minutes as a
// safety net, and when someone's home base changes.
//
// 1. Looks up home bases that changed (Gabriel's in route_config, each salesman's in employees).
// 2. Each lead with routePending: looks up its address, measures the straight-line miles to every
//    base that's turned on, and gives it to the nearest within max_miles. A salesman gets it in his
//    New Leads (push_job_events then tells him); otherwise it stays with Gabriel and he's told.
//    An address that can't be found goes to Gabriel too, and so does anything still waiting after
//    3 minutes (a lookup service being down never loses a lead).
// Address lookups, all free with no account, tried in turn so one being down (or blocking Supabase's
// servers, as OpenStreetMap's Nominatim does) never stops routing: US Census (street addresses),
// Photon and Nominatim (OpenStreetMap data), Open-Meteo (towns and ZIP codes).
// SUPABASE_DB_URL is provided by Supabase automatically.

import postgres from "npm:postgres@3.4.5";

const OWNER = "redhammer.exteriors@gmail.com";
const UA = "RedHammerCRM/1.0 (redhammer.exteriors@gmail.com)";
const GIVE_UP_MIN = 3;
const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });

type Place = { lat: number; lng: number; label: string };

/* Each lookup returns a place, null (it answered: no such place), or throws (it's down or refused us). */
let lastOsm = 0;
async function osm(params: Record<string, string>): Promise<Place | null> {
  const wait = lastOsm + 1100 - Date.now();
  if (wait > 0) await new Promise((r) => setTimeout(r, wait));
  lastOsm = Date.now();
  const q = new URLSearchParams({ ...params, format: "json", limit: "1", countrycodes: "us" });
  const r = await fetch("https://nominatim.openstreetmap.org/search?" + q, { headers: { "user-agent": UA } });
  if (!r.ok) throw new Error("OpenStreetMap " + r.status);
  const m = (await r.json())[0];
  return m ? { lat: Number(m.lat), lng: Number(m.lon), label: String(m.display_name || "") } : null;
}
async function census(address: string): Promise<Place | null> {
  const q = new URLSearchParams({ address, benchmark: "Public_AR_Current", format: "json" });
  const r = await fetch("https://geocoding.geo.census.gov/geocoder/locations/onelineaddress?" + q);
  if (!r.ok) throw new Error("Census " + r.status);
  const m = (await r.json())?.result?.addressMatches?.[0];
  return m ? { lat: Number(m.coordinates.y), lng: Number(m.coordinates.x), label: String(m.matchedAddress || "") } : null;
}
// Photon (komoot): OpenStreetMap data, street addresses and cities
async function photon(text: string): Promise<Place | null> {
  const r = await fetch("https://photon.komoot.io/api/?" + new URLSearchParams({ q: text, limit: "5" }), { headers: { "user-agent": UA } });
  if (!r.ok) throw new Error("Photon " + r.status);
  const f = ((await r.json())?.features || []).find((x: any) => x?.properties?.countrycode === "US");
  if (!f) return null;
  const pr = f.properties, [lng, lat] = f.geometry.coordinates;
  return { lat: Number(lat), lng: Number(lng), label: [pr.housenumber && pr.street ? pr.housenumber + " " + pr.street : pr.name, pr.city, pr.state].filter(Boolean).join(", ") };
}
// Open-Meteo: a town name ("Aubrey" in Texas) or a ZIP code
const STATES: Record<string, string> = { TX: "Texas", OK: "Oklahoma", NM: "New Mexico", LA: "Louisiana", AR: "Arkansas" };
async function openMeteo(name: string, state?: string): Promise<Place | null> {
  const r = await fetch("https://geocoding-api.open-meteo.com/v1/search?" + new URLSearchParams({ name, count: "10", countryCode: "US" }));
  if (!r.ok) throw new Error("Open-Meteo " + r.status);
  const all = (await r.json())?.results || [], want = state ? (STATES[state.toUpperCase()] || state) : "";
  const m = (want ? all.find((x: any) => String(x.admin1).toLowerCase() === want.toLowerCase()) : null) || (want ? null : all[0]);
  return m ? { lat: Number(m.latitude), lng: Number(m.longitude), label: [m.name, m.admin1].filter(Boolean).join(", ") } : null;
}
/* tries each lookup in order; null only if every one that answered found nothing */
async function firstOf(tries: Array<() => Promise<Place | null>>): Promise<Place | null> {
  let answered = false, lastErr = "";
  for (const t of tries) {
    try { const p = await t(); answered = true; if (p) return p; }
    catch (e) { lastErr = String((e as Error)?.message || e); }
  }
  if (!answered) throw new Error("Address lookups are down: " + lastErr);
  return null;
}
// "City, TX 75034" → {city:"City", state:"TX", zip:"75034"} from the end of an address
function townOf(address: string) {
  const parts = address.split(",").map((x) => x.trim()).filter(Boolean);
  const zip = (address.match(/\b(\d{5})(?:-\d{4})?\b/) || [])[1] || "";
  const last = parts[parts.length - 1] || "", st = (last.match(/\b([A-Z]{2})\b/) || [])[1] || "";
  const city = parts.length >= 3 ? parts[parts.length - 2] : parts.length === 2 && !/\d/.test(parts[0]) ? parts[0] : "";
  return { city, state: st, zip };
}
// A lead's address: exact street first, then looser (ZIP, then town). null = nobody could find it.
async function locateAddress(address: string): Promise<Place | null> {
  const a = address.trim(); if (!a) return null;
  const t = townOf(a);
  return firstOf([
    () => census(a), () => photon(a), () => osm({ q: a }),
    ...(t.zip ? [() => openMeteo(t.zip)] : []),
    ...(t.city ? [() => openMeteo(t.city, t.state || "TX"), () => photon([t.city, t.state || "TX"].join(", "))] : []),
  ]);
}
// A dispatch address: a street address is looked up like a lead's; a town ("Aubrey, TX") by name
async function locateBase(text: string): Promise<Place | null> {
  if (/^\s*\d/.test(text)) return locateAddress(text);
  const [name, st] = text.split(",").map((x) => x.trim());
  return firstOf([() => photon(text), () => openMeteo(name, st || "TX"), () => osm({ q: text }), () => census(text)]);
}
const miles = (a: { lat: number; lng: number }, b: { lat: number; lng: number }) => {
  const R = 3958.8, rad = (d: number) => d * Math.PI / 180;
  const dLat = rad(b.lat - a.lat), dLng = rad(b.lng - a.lng);
  const h = Math.sin(dLat / 2) ** 2 + Math.cos(rad(a.lat)) * Math.cos(rad(b.lat)) * Math.sin(dLng / 2) ** 2;
  return 2 * R * Math.asin(Math.sqrt(h));
};
const shortPlace = (label: string) => label.split(",").slice(0, 3).map((x) => x.trim()).join(", ");

async function lookUpBases() {
  const [cfg] = await sql`select owner_base from public.route_config where id = 1 and owner_base is not null and owner_lat is null`;
  if (cfg) {
    let p: Place | null = null; try { p = await locateBase(cfg.owner_base); } catch (_) { return; } // all down: try next run
    await sql`update public.route_config set owner_lat = ${p?.lat ?? null}, owner_lng = ${p?.lng ?? null},
      owner_status = ${p ? "📍 " + shortPlace(p.label) : "Couldn't find that address. Check the spelling or add the ZIP."} where id = 1`;
  }
  const emps = await sql`select email, home_base from public.employees where nullif(trim(coalesce(home_base, '')), '') is not null and home_lat is null`;
  for (const e of emps) {
    let p: Place | null = null; try { p = await locateBase(e.home_base); } catch (_) { return; }
    await sql`update public.employees set home_lat = ${p?.lat ?? null}, home_lng = ${p?.lng ?? null},
      home_status = ${p ? "📍 " + shortPlace(p.label) : "Couldn't find that address. Check the spelling or add the ZIP."}
      where email = ${e.email} and home_base = ${e.home_base}`;
  }
}

type Base = { email: string; name: string; place: string; lat: number; lng: number };
async function bases(): Promise<{ list: Base[]; max: number }> {
  const [c] = await sql`select owner_on, owner_base, owner_lat, owner_lng, max_miles from public.route_config where id = 1`;
  const list: Base[] = [];
  if (c?.owner_on && c.owner_lat != null) list.push({ email: "", name: "Gabriel", place: c.owner_base, lat: c.owner_lat, lng: c.owner_lng });
  for (const e of await sql`select lower(email) as email, coalesce(nullif(name, ''), email) as name, home_base, home_lat, home_lng
      from public.employees where auto_leads and active and home_lat is not null`) {
    list.push({ email: e.email, name: e.name, place: e.home_base, lat: e.home_lat, lng: e.home_lng });
  }
  return { list, max: Number(c?.max_miles ?? 150) };
}

// Hands one lead over. Only if it's still waiting (two runs never both act on it).
async function settle(id: string, toEmail: string, note: string, mi: number | null) {
  const now = Date.now();
  const noteJson = { id: "rt" + crypto.randomUUID().replace(/-/g, ""), t: now, kind: "system", text: note };
  const done = await sql`
    update public.jobs set
      data = (data - 'routePending') || ${sql.json({ ownerEmail: toEmail, routedMiles: mi, updatedAt: now })}::jsonb
             || jsonb_build_object('notes', coalesce(data->'notes', '[]'::jsonb) || ${sql.json([noteJson])}::jsonb),
      updated_at = now()
    where id = ${id} and data->>'routePending' = 'true'
    returning id, trade, stage, data`;
  if (!done.length) return false;
  // Gabriel's: tell him (a salesman's is told by push_job_events when ownerEmail changes)
  if (!toEmail) {
    const j = done[0], d = j.data;
    await sql`select public.push_to(${OWNER}, ${"New lead from " + (d.submittedBy || "a lead company") + ": " + (d.name || "customer")},
      public.push_job_line(${sql.json(d)}::jsonb, ${j.trade}, ${j.stage}), ${j.id}, ${"lead-" + j.id})`;
  }
  return true;
}

async function routeLeads() {
  const pending = await sql`select id, data, created_at from public.jobs where data->>'routePending' = 'true' order by created_at limit 25`;
  if (!pending.length) return { routed: 0 };
  const { list, max } = await bases();
  let routed = 0;
  for (const j of pending) {
    const old = Date.now() - new Date(j.created_at).getTime() > GIVE_UP_MIN * 60_000;
    let place: Place | null = null, failed = false;
    try { place = await locateAddress(String(j.data.address || "")); } catch (_) { failed = true; }
    if (failed && !old) continue; // a lookup service hiccup: try again next run
    if (!place) { if (await settle(j.id, "", "Couldn't place this address automatically, so it's waiting for Gabriel.", null)) routed++; continue; }
    const near = list.map((b) => ({ b, mi: miles(place!, b) })).sort((x, y) => x.mi - y.mi)[0];
    if (!near || near.mi > max) {
      if (await settle(j.id, "", `Farther than ${max} miles from everyone${near ? ` (closest: ${near.b.name}, ${Math.round(near.mi)} mi)` : ""}, so it's waiting for Gabriel.`, near ? Math.round(near.mi) : null)) routed++;
      continue;
    }
    const mi = Math.round(near.mi);
    if (await settle(j.id, near.b.email, `Auto-assigned to ${near.b.name} (${near.b.place}, ${mi} mi)`, mi)) routed++;
  }
  return { routed, waiting: pending.length - routed };
}

Deno.serve(async (req) => {
  try {
    const [cfg] = await sql`select secret from public.route_config where id = 1`;
    if (!cfg || req.headers.get("x-route-secret") !== cfg.secret) return new Response("no", { status: 401 });
    await lookUpBases();
    const result = await routeLeads();
    await sql`update public.route_config set last_run = now(), last_error = null where id = 1`;
    return Response.json(result);
  } catch (e) {
    const msg = String((e as Error)?.message || e);
    console.error(msg);
    await sql`update public.route_config set last_run = now(), last_error = ${msg} where id = 1`.catch(() => {});
    return new Response(msg, { status: 500 });
  }
});
