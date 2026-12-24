// Red Hammer CRM: customer estimate links.
// estimate.html calls this with ?t=<token> from a link the estimator sent. It returns a short-lived
// link to that one PDF and nothing else, counts the view, and alerts your phone the first time a
// customer opens it (then at most once every 12 hours).
//
// Public: deployed with verify_jwt off, since customers aren't signed in. The token is the only key.
// SUPABASE_DB_URL, SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase automatically.

import postgres from "npm:postgres@3.4.5";

const CRM_LINK = "https://redhammergroup.github.io/redhammer-crm/";
const LINK_MIN = 60;            // how long the PDF link handed to the page works
const ALERT_EVERY_H = 12;       // quiet time between "opened" alerts for the same link

const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1 });

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "GET, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json", "Cache-Control": "no-store" } });

async function signedUrl(path: string, download?: string): Promise<string> {
  const base = Deno.env.get("SUPABASE_URL")!, key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const res = await fetch(`${base}/storage/v1/object/sign/files/${path.split("/").map(encodeURIComponent).join("/")}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${key}`, apikey: key, "Content-Type": "application/json" },
    body: JSON.stringify({ expiresIn: LINK_MIN * 60 }),
  });
  if (!res.ok) throw new Error("sign " + res.status);
  const { signedURL } = await res.json();
  return `${base}/storage/v1${signedURL}` + (download ? `&download=${encodeURIComponent(download)}` : "");
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "GET") return json({ error: "Use GET." }, 405);

  const token = new URL(req.url).searchParams.get("t") || "";
  if (!/^[a-f0-9]{32,64}$/.test(token)) return json({ error: "missing" }, 404);

  try {
    const [link] = await sql`
      select l.token, l.title, l.customer_name, l.file_path, l.disabled, l.updated_at, l.last_alert_at,
             j.data->>'name' as job_name, l.job_id, lower(j.data->>'ownerEmail') as rep
      from public.estimate_links l left join public.jobs j on j.id = l.job_id
      where l.token = ${token}`;
    if (!link) return json({ error: "missing" }, 404);
    if (link.disabled) return json({ error: "disabled" }, 410);

    const customer = link.customer_name || link.job_name || "";
    const fileName = `${(link.title || "Estimate").replace(/[^\w\- ]+/g, "")}${customer ? " - " + customer.replace(/[^\w\- ]+/g, "") : ""}.pdf`;
    const [url, download] = await Promise.all([signedUrl(link.file_path), signedUrl(link.file_path, fileName)]);

    const alertDue = !link.last_alert_at || Date.now() - new Date(link.last_alert_at).getTime() > ALERT_EVERY_H * 3600_000;
    await sql`
      update public.estimate_links
      set views = views + 1, last_viewed_at = now(), last_alert_at = case when ${alertDue} then now() else last_alert_at end
      where token = ${token}`;
    if (alertDue) {
      // a CRM notification to the salesman on the lead, or to Gabriel when it's his own lead (notifications-setup.sql: push_to)
      const title = `${customer || "A customer"} opened their ${link.title || "estimate"}`;
      for (const who of [link.rep || "redhammer.exteriors@gmail.com"]) {
        await sql`select public.push_to(${who}, ${title}, ${"They're looking at it now."}, ${link.job_id}, ${"est-" + link.job_id})`
          .catch(() => {}); // an alert problem must never stop the customer seeing their estimate
      }
    }

    return json({
      title: link.title || "Estimate",
      customer,
      updated_at: link.updated_at,
      url, download, file_name: fileName,
    });
  } catch (e) {
    console.error(e);
    return json({ error: "server" }, 500);
  }
});
