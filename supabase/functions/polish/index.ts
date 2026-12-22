// Supabase Edge Function "polish" (CRM project, used by the estimator).
// Rewrites Inspection & Proposal text so it reads clearly for the homeowner.
// The Anthropic key is the ANTHROPIC_API_KEY secret in Supabase; it never reaches the website.
// Only the owner and employees with estimator access (can_estimate() in estimator-setup.sql) can call it.
import Anthropic from "npm:@anthropic-ai/sdk";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const KINDS: Record<string, { what: string; bullets: boolean }> = {
  findings: { what: "the opening paragraph of the inspection findings (What We Found)", bullets: false },
  summary: { what: "the short summary on the cover page of the inspection report", bullets: false },
  area: { what: "the findings notes for one area of the property", bullets: false },
  included: { what: "the list of work included in every option", bullets: true },
  option: { what: "the bullet list describing one proposal option (Good / Better / Best)", bullets: true },
  resolution: { what: "The Result: what the customer gets when the work is done", bullets: false },
  notes: { what: "notes and scope exclusions (what the job does not include)", bullets: false },
  scope: { what: "a list of trades or scope-of-work items on a signed work order agreement (short line items, not sentences)", bullets: true },
  terms: { what: "additional contract terms on a signed work order agreement, worded as clear contract terms between the customer and Red Hammer Construction Group", bullets: false },
};

const SYSTEM = `You are a senior roofing and general contracting project manager at Red Hammer Construction Group. You turn a field inspector's quick notes into the wording of a professional inspection report and proposal. Homeowners read it, and insurance adjusters often do too.

Voice:
- Write like an experienced contractor documenting a job: precise, factual, calm and confident. Use the language of a well-run roofing and exterior company, not a salesperson.
- Use correct trade terminology. Turn shorthand and slang into the proper term when the meaning is clear: "felt" or "paper" → underlayment, "ice shield" → ice and water shield, "boots" or "pipe jacks" → pipe boots, "drip" → drip edge, "plywood" or "OSB" on a roof → roof decking, "hits" or "dings" from hail → hail impacts, "shingles blew off" → missing shingles, "nail pops" → exposed or raised nails. Also: step flashing, counter flashing, valleys, ridge cap, starter course, ridge vent, soffit, fascia, gutters and downspouts, siding, sheathing, granule loss, creased or lifted shingles, soft or deteriorated decking.
- For findings, describe conditions as observed ("We observed…", "noted on the north slope…"), organized by location or component. Say what was found and where, the way an inspection report or insurance documentation would.
- For proposal bullets, write clean scope-of-work line items that start with an action verb (Remove, Install, Replace, Furnish and install, Haul away, Clean up), the way a contractor's scope reads.
- For contract terms, write plain, enforceable-sounding terms ("Customer agrees to…", "Contractor will…") without legal filler, and never add obligations, fees, deadlines or penalties that are not in the text.
- For exclusions and notes, use clear contract-style wording ("Does not include…", "Any additional decking replacement will be…" only if the text says so).

Rules:
- Keep every fact the contractor wrote. Never add damage, causes (such as wind or hail), measurements, quantities, slopes, prices, brands, materials, warranties, code requirements, timelines or promises that are not in the text. Better terminology is welcome; new facts are not.
- Do not drop anything either; if a note is unclear, keep its meaning as close as you can.
- Fix spelling, grammar and capitalization, put the points in a logical order, and merge repeats.
- No hype, no exclamation marks, no filler such as "we are pleased to" or "rest assured".
- Keep it about as long as the original, or shorter.
- When asked for bullets: one item per line, each line starting with "• ", short and parallel, no closing sentence.
- When asked for paragraphs: one to three short paragraphs, no bullets, no headings.
- Reply with only the rewritten text. No preamble, no quotes, no notes.`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "Use POST." }, 405);

  // Estimator users only: check the login token with Supabase Auth, then ask the database
  // whether this login may use the estimator (partners can't).
  const auth = req.headers.get("Authorization") || "";
  const url = Deno.env.get("SUPABASE_URL"), anon = Deno.env.get("SUPABASE_ANON_KEY");
  if (!url || !anon) return json({ error: "Server is missing its Supabase settings." }, 500);
  const who = await fetch(`${url}/auth/v1/user`, { headers: { Authorization: auth, apikey: anon } });
  if (!who.ok) return json({ error: "Sign in to use Polish." }, 401);
  const may = await fetch(`${url}/rest/v1/rpc/can_estimate`, {
    method: "POST", headers: { Authorization: auth, apikey: anon, "Content-Type": "application/json" }, body: "{}",
  });
  if (!may.ok || (await may.json()) !== true) return json({ error: "Your login doesn't have estimator access." }, 403);

  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) return json({ error: "AI polish isn't set up yet (the API key is missing in Supabase)." }, 500);

  let body: { kind?: string; text?: string; label?: string };
  try { body = await req.json(); } catch { return json({ error: "Bad request." }, 400); }
  const kind = KINDS[String(body.kind || "")] ? String(body.kind) : "findings";
  const text = String(body.text || "").trim().slice(0, 4000);
  const label = String(body.label || "").trim().slice(0, 120);
  if (text.replace(/[•\s-]/g, "").length < 3) return json({ error: "Type a little more first." }, 400);

  const k = KINDS[kind];
  const ask = `Rewrite ${k.what}${label ? ` (${label})` : ""} as ${k.bullets ? "bullets" : "paragraphs"}.\n\n<text>\n${text}\n</text>`;

  const client = new Anthropic({ apiKey: key });
  try {
    const res = await client.beta.messages.create({
      model: "claude-opus-5-5",
      max_tokens: 2000,
      output_config: { effort: "low" },
      betas: ["server-side-fallback-2026-07-01"],
      fallbacks: "default",
      system: SYSTEM,
      messages: [{ role: "user", content: ask }],
    } as any);
    if (res.stop_reason === "refusal") return json({ error: "The AI couldn't rewrite this one. Edit it by hand." }, 422);
    const out = res.content.filter((b: any) => b.type === "text").map((b: any) => b.text).join("").trim();
    if (!out) return json({ error: "The AI sent back nothing. Try again." }, 502);
    return json({ text: out });
  } catch (e) {
    if (e instanceof Anthropic.AuthenticationError) return json({ error: "The Anthropic API key in Supabase isn't valid." }, 500);
    if (e instanceof Anthropic.RateLimitError) return json({ error: "AI is busy. Try again in a minute." }, 503);
    if (e instanceof Anthropic.APIError && (e.status ?? 0) >= 500) return json({ error: "AI is busy. Try again in a minute." }, 503);
    if (e instanceof Anthropic.APIError) return json({ error: `AI error ${e.status}: ${e.message}` }, 502);
    return json({ error: "Could not reach the AI. Try again." }, 502);
  }
});
