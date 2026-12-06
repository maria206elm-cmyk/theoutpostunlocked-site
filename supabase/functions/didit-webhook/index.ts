// Receives Didit results and records them on the application.
// Deploy with JWT verification OFF. Secret needed: DIDIT_WEBHOOK_SECRET.
import { createClient } from "jsr:@supabase/supabase-js@2";

const STATUS: Record<string, string> = {
  "Not Started": "not_started", "In Progress": "in_progress", "Approved": "approved",
  "Declined": "declined", "In Review": "in_review", "Abandoned": "abandoned",
  "Expired": "expired", "Kyc Expired": "expired", "Resubmitted": "in_progress",
};

async function hmacHex(secret: string, data: Uint8Array) {
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, data));
  return [...sig].map((b) => b.toString(16).padStart(2, "0")).join("");
}
function same(a: string, b: string) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method", { status: 405 });
  const raw = new Uint8Array(await req.arrayBuffer());

  const ts = Number(req.headers.get("x-timestamp") || 0);
  if (!ts || Math.abs(Date.now() / 1000 - ts) > 300) return new Response("stale", { status: 401 });
  const expected = await hmacHex(Deno.env.get("DIDIT_WEBHOOK_SECRET")!, raw);
  if (!same(expected, (req.headers.get("x-signature") || "").toLowerCase())) return new Response("bad signature", { status: 401 });

  const ev = JSON.parse(new TextDecoder().decode(raw));
  if (ev.webhook_type !== "status.updated") return new Response("ok");
  const idStatus = STATUS[ev.status];
  if (!idStatus) return new Response("ok");

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const filter = ev.vendor_data ? { col: "id", val: ev.vendor_data } : { col: "id_session_id", val: ev.session_id };
  const { data: app } = await admin.from("applications").select("id,flags").eq(filter.col, filter.val).maybeSingle();
  if (!app) return new Response("ok");

  // Keep only the outcome and warnings, never ID images or document numbers.
  const d = ev.decision || {};
  const warnings = [...(d.id_verifications || []), ...(d.liveness_checks || []), ...(d.face_matches || [])]
    .flatMap((x: any) => (x && x.warnings) || [])
    .map((w: any) => w.short_description || w.risk || String(w));
  const flags = new Set<string>(app.flags || []);
  if (idStatus === "declined") flags.add("id_declined");
  if (idStatus === "in_review") flags.add("id_needs_review");
  if (idStatus === "approved") { flags.delete("id_declined"); flags.delete("id_needs_review"); }

  await admin.from("applications").update({
    id_status: idStatus,
    id_session_id: ev.session_id,
    id_checked_at: new Date().toISOString(),
    id_result: { status: ev.status, warnings },
    flags: [...flags],
  }).eq("id", app.id);

  // ID passed: run the automatic photo check in the background.
  if (idStatus === "approved") {
    const run = fetch(Deno.env.get("SUPABASE_URL") + "/functions/v1/check-photos", {
      method: "POST",
      headers: { Authorization: "Bearer " + Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"), "Content-Type": "application/json" },
      body: JSON.stringify({ application_id: app.id }),
    }).catch((e) => console.error(e));
    // @ts-ignore EdgeRuntime is provided by Supabase
    if (typeof EdgeRuntime !== "undefined") EdgeRuntime.waitUntil(run); else await run;
  }

  return new Response("ok");
});
