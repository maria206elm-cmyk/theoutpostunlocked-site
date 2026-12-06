// Starts a Didit ID check for the signed-in applicant and returns the hosted verification link.
// Secrets needed: DIDIT_API_KEY, DIDIT_WORKFLOW_ID. SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
import { createClient } from "jsr:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "https://theoutpostunlocked.com",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const token = (req.headers.get("Authorization") || "").replace("Bearer ", "");
  const { data: { user } } = await admin.auth.getUser(token);
  if (!user) return json({ error: "not signed in" }, 401);

  const { data: app } = await admin.from("applications").select("id,id_status").eq("id", user.id).maybeSingle();
  if (!app) return json({ error: "no application" }, 404);
  if (app.id_status === "approved") return json({ done: true });

  const res = await fetch("https://verification.didit.me/v3/session/", {
    method: "POST",
    headers: { "x-api-key": Deno.env.get("DIDIT_API_KEY")!, "Content-Type": "application/json" },
    body: JSON.stringify({
      workflow_id: Deno.env.get("DIDIT_WORKFLOW_ID"),
      vendor_data: user.id,
      callback: "https://theoutpostunlocked.com/members-preview/#account",
    }),
  });
  if (!res.ok) return json({ error: "verification service", detail: await res.text() }, 502);
  const s = await res.json();

  await admin.from("applications").update({ id_session_id: s.session_id, id_status: "in_progress" }).eq("id", user.id);
  return json({ url: s.url });
});
