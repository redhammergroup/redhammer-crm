// Red Hammer CRM -> Google Calendar (one-way).
// Appointments on leads with no salesman go on your Google Calendar. Appointments on a salesman's lead go
// only on his Google Calendar (when it's turned on in CRM > Settings > Employees and shared with the
// service account), never on yours. Moving, renaming or clearing the appointment, marking the job dead, or handing the
// lead to someone else updates or removes the events.
//
// Runs when the database calls it (gcal-sync.sql: right after an appointment changes, plus every 10 minutes).
// Secrets (Supabase > Edge Functions > Secrets):
//   GOOGLE_SERVICE_ACCOUNT  the whole JSON key file of the Google service account
//   GOOGLE_CALENDAR_ID      the calendar to write to (your Gmail address for your main calendar)
// SUPABASE_DB_URL is provided by Supabase automatically.

import postgres from "npm:postgres@3.4.5";

const TZ = "America/Chicago";
const LENGTH_MIN = 60;                    // how long each appointment blocks on the calendar
const REMIND_MIN = 60;                    // Google Calendar pop-up reminder before each appointment
const BACKFILL_DAYS = 30;                 // first run: copy appointments from the last 30 days onward
const MAX_CALLS = 150;                    // Google calls per run; anything left over goes next run
const CRM_LINK = "https://redhammergroup.github.io/redhammer-crm/";
const BOARDS: Record<string, string> = { roofing: "Roofing", other: "Retail", granite: "Retail" };

const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });

/* ---------- Google sign-in with the service account ---------- */
let token: { value: string; exp: number } | null = null;

const b64url = (b: ArrayBuffer | Uint8Array | string) => {
  const bytes = typeof b === "string" ? new TextEncoder().encode(b) : new Uint8Array(b);
  let s = ""; for (const x of bytes) s += String.fromCharCode(x);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};

async function googleToken(): Promise<string> {
  if (token && token.exp > Date.now() + 60_000) return token.value;
  const sa = JSON.parse(Deno.env.get("GOOGLE_SERVICE_ACCOUNT") || "{}");
  if (!sa.client_email || !sa.private_key) throw new Error("GOOGLE_SERVICE_ACCOUNT secret is missing or not the JSON key file");
  const now = Math.floor(Date.now() / 1000);
  const unsigned = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" })) + "." + b64url(JSON.stringify({
    iss: sa.client_email, scope: "https://www.googleapis.com/auth/calendar.events",
    aud: "https://oauth2.googleapis.com/token", iat: now, exp: now + 3600,
  }));
  const pem = sa.private_key.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]);
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(unsigned));
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion: unsigned + "." + b64url(sig) }),
  });
  const j = await res.json();
  if (!res.ok) throw new Error("Google sign-in failed: " + (j.error_description || j.error || res.status));
  token = { value: j.access_token, exp: Date.now() + j.expires_in * 1000 };
  return token.value;
}

// calId: a salesman's calendar (his Gmail address); none = your calendar (GOOGLE_CALENDAR_ID)
async function gcal(method: string, path: string, body?: unknown, calId?: string): Promise<Response> {
  const cal = encodeURIComponent(calId || Deno.env.get("GOOGLE_CALENDAR_ID") || "");
  if (!cal) throw new Error("GOOGLE_CALENDAR_ID secret is missing");
  return fetch(`https://www.googleapis.com/calendar/v3/calendars/${cal}/events${path}`, {
    method,
    headers: { authorization: "Bearer " + await googleToken(), "content-type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
}

/* ---------- events ---------- */
// Same job always maps to the same event id (hex of the job id), so a repeat run can never make a duplicate.
const eventId = (jobId: string) => "rhcrm" + Array.from(new TextEncoder().encode(jobId), (b) => b.toString(16).padStart(2, "0")).join("");

type Job = { id: string; trade: string; stage: string; lost: boolean; appt: string; name: string | null; address: string | null;
  phone: string | null; email: string | null; source: string | null; source_other: string | null; submitted_by: string | null;
  owner_email: string | null };

function eventFor(j: Job) {
  const start = Number(j.appt);
  const src = j.source === "Other" ? (j.source_other || "").trim() || "Other" : j.source;
  return {
    summary: `${j.name?.trim() || "Customer"} – ${BOARDS[j.trade] || "Red Hammer"} appointment`,
    location: j.address || undefined,
    description: [
      j.phone && `Phone: ${j.phone}`,
      j.email && `Email: ${j.email}`,
      `Board: ${BOARDS[j.trade] || j.trade} · ${j.stage}`,
      src && `Lead source: ${src}`,
      j.submitted_by && `Booked by: ${j.submitted_by}`,
      "",
      `Open the CRM: ${CRM_LINK}`,
    ].filter((x) => x !== null && x !== undefined && x !== false).join("\n"),
    start: { dateTime: new Date(start).toISOString(), timeZone: TZ },
    end: { dateTime: new Date(start + LENGTH_MIN * 60_000).toISOString(), timeZone: TZ },
    status: "confirmed",
    reminders: { useDefault: false, overrides: [{ method: "popup", minutes: REMIND_MIN }] },
    extendedProperties: { private: { rhJob: j.id } },
  };
}

async function putEvent(j: Job, calId?: string) {
  const id = eventId(j.id), ev = eventFor(j);
  let r = await gcal("PUT", "/" + id, ev, calId);                       // update (also brings back a deleted one)
  if (r.status === 404) r = await gcal("POST", "", { id, ...ev }, calId); // first time: create it
  if (!r.ok) throw new Error(`Google refused event for ${j.name || j.id}: ${r.status} ${(await r.text()).slice(0, 300)}`);
}

async function removeEvent(jobId: string, calId?: string) {
  const r = await gcal("DELETE", "/" + eventId(jobId), undefined, calId);
  if (!r.ok && r.status !== 404 && r.status !== 410) throw new Error(`Google refused delete: ${r.status} ${(await r.text()).slice(0, 300)}`);
}

// What to tell a salesman when Google won't let us write to his calendar
function calProblem(err: string): string {
  if (/\b404\b/.test(err)) return "Not shared with the CRM yet. Share it with the address below (not with Gabriel's email), with Make changes to events.";
  if (/\b403\b/.test(err) && /writer|requiredAccessLevel/i.test(err)) return "Shared, but only to view. Change the CRM address to Make changes to events.";
  if (/\b403\b/.test(err)) return "Google won't let the CRM into this calendar. Share it with the address below, with Make changes to events.";
  return err.slice(0, 200);
}

/* ---------- the sync ---------- */
// Runs inside one transaction holding a lock, so two runs never overlap and an older run can never
// finish last and put back an appointment time that was just changed.
// deno-lint-ignore no-explicit-any
async function sync(tx: any) {
  await tx`select pg_advisory_xact_lock(7274201)`;
  const now = Date.now();
  const jobs: Job[] = await tx`
    select id, trade, stage, lost, data->>'appointmentAt' as appt, data->>'name' as name, data->>'address' as address,
           data->>'phone' as phone, data->>'email' as email, data->>'source' as source, data->>'sourceOther' as source_other,
           data->>'submittedBy' as submitted_by, lower(data->>'ownerEmail') as owner_email
    from public.jobs where data->>'appointmentAt' ~ '^[0-9]+$'`;
  // salesmen whose calendar is on: login email -> calendar (cal "" is yours)
  const reps = new Map((await tx`select lower(email) as email, coalesce(nullif(trim(cal_id), ''), email) as cal
    from public.employees where cal_on and active`).map((r: any) => [r.email, String(r.cal).toLowerCase()]));
  const synced = new Map((await tx`select job_id, cal, synced_key, starts_at from public.gcal_events`).map((r: any) => [r.job_id + "|" + r.cal, r]));
  const bad = new Map<string, string>(); // a salesman calendar Google refused this run: skip it, tell the CRM why
  const ok = new Set<string>();

  let calls = 0, put = 0, removed = 0;
  const wanted = new Set<string>();
  outer: for (const j of jobs) {
    if (j.lost) continue;
    const repCal = j.owner_email ? reps.get(j.owner_email) : undefined;
    // a salesman's lead: only his calendar (none if his isn't turned on); no salesman: yours
    for (const cal of j.owner_email ? (repCal ? [repCal] : []) : [""]) {
      const k = j.id + "|" + cal, row = synced.get(k);
      if (!row && Number(j.appt) < now - BACKFILL_DAYS * 864e5) continue; // old appointment never synced: leave it out
      wanted.add(k);
      if (bad.has(cal)) continue;
      const key = JSON.stringify(eventFor(j));
      if (row?.synced_key === key) continue;
      if (calls++ >= MAX_CALLS) break outer;
      try { await putEvent(j, cal || undefined); }
      catch (e) { if (!cal) throw e; bad.set(cal, calProblem(String((e as Error)?.message || e))); continue; }
      if (cal) ok.add(cal);
      await tx`insert into public.gcal_events (job_id, cal, synced_key, starts_at, updated_at) values (${j.id}, ${cal}, ${key}, ${Number(j.appt)}, now())
                on conflict (job_id, cal) do update set synced_key = excluded.synced_key, starts_at = excluded.starts_at, updated_at = now()`;
      put++;
    }
  }
  // appointment cleared, job dead or deleted, lead moved to someone else, or his calendar turned off:
  // take upcoming events off that calendar (past ones stay as history)
  for (const [k, row] of synced) {
    if (wanted.has(k)) continue;
    const cal = row.cal || "";
    if (Number(row.starts_at) > now) {
      if (calls++ >= MAX_CALLS) break;
      try { await removeEvent(row.job_id, cal || undefined); removed++; }
      catch (e) { if (!cal) throw e; } // a calendar no longer shared: nothing more to do there
    }
    await tx`delete from public.gcal_events where job_id = ${row.job_id} and cal = ${cal}`;
  }
  // each salesman sees in the CRM whether his calendar is working (a quick look if nothing was written to it)
  for (const cal of new Set(reps.values())) {
    if (ok.has(cal) || bad.has(cal)) continue;
    const r = await gcal("GET", "?maxResults=1", undefined, cal);
    if (r.ok) ok.add(cal); else bad.set(cal, calProblem(`${r.status} ${await r.text()}`));
  }
  for (const [email, cal] of reps) {
    if (bad.has(cal)) await tx`update public.employees set cal_error = ${bad.get(cal)!} where lower(email) = ${email}`;
    else if (ok.has(cal)) await tx`update public.employees set cal_error = null, cal_ok_at = now() where lower(email) = ${email}`;
  }
  return { put, removed, calendarsFailing: bad.size };
}

// Test (?test=1): one reusable event 10 minutes out whose pop-up reminder fires in about 5 minutes.
// Remove it with ?test=delete.
const TEST_ID = "rhcrmtest0"; // real job events are "rhcrm" + hex, which never contains "t"
async function removeTest() {
  const r = await gcal("DELETE", "/" + TEST_ID);
  if (!r.ok && r.status !== 404 && r.status !== 410) throw new Error(`Google refused delete: ${r.status} ${(await r.text()).slice(0, 300)}`);
  return { test: "deleted" };
}
async function testReminder() {
  const id = TEST_ID, start = Date.now() + 10 * 60_000;
  const ev = {
    summary: "Red Hammer CRM test reminder", description: "Test from the CRM calendar sync. Safe to delete.",
    start: { dateTime: new Date(start).toISOString(), timeZone: TZ },
    end: { dateTime: new Date(start + 15 * 60_000).toISOString(), timeZone: TZ },
    status: "confirmed", reminders: { useDefault: false, overrides: [{ method: "popup", minutes: 5 }] },
  };
  let r = await gcal("PUT", "/" + id, ev);
  if (r.status === 404) r = await gcal("POST", "", { id, ...ev });
  if (!r.ok) throw new Error(`Google refused test event: ${r.status} ${(await r.text()).slice(0, 300)}`);
  return { test: "created", starts: new Date(start).toISOString() };
}

Deno.serve(async (req) => {
  try {
    const [cfg] = await sql`select secret from public.gcal_config where id = 1`;
    if (!cfg || req.headers.get("x-sync-secret") !== cfg.secret) return new Response("no", { status: 401 });
    const test = new URL(req.url).searchParams.get("test");
    if (test === "delete") return Response.json(await removeTest());
    const check = new URL(req.url).searchParams.get("check"); // read-only: what Google has for one job
    if (check) { const r = await gcal("GET", "/" + eventId(check)); const e = await r.json();
      return Response.json(r.ok ? { status: e.status, summary: e.summary, start: e.start, updated: e.updated, reminders: e.reminders } : { error: r.status }); }
    if (test !== null) return Response.json(await testReminder());
    const sa = JSON.parse(Deno.env.get("GOOGLE_SERVICE_ACCOUNT") || "{}");
    if (sa.client_email) await sql`update public.gcal_config set sa_email = ${sa.client_email} where id = 1 and sa_email is distinct from ${sa.client_email}`;
    const result = await sql.begin((tx) => sync(tx));
    await sql`update public.gcal_config set last_run = now(), last_error = null where id = 1`;
    return Response.json(result);
  } catch (e) {
    const msg = String((e as Error)?.message || e);
    console.error(msg);
    await sql`update public.gcal_config set last_run = now(), last_error = ${msg} where id = 1`.catch(() => {});
    return new Response(msg, { status: 500 });
  }
});
