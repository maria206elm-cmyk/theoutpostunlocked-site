// Sends the welcome email once an application is approved (only once per member).
// Called by check-photos after auto-approval, or by the admin page after a manual Approve.
// Deploy with JWT verification OFF (auth is checked below). Secret: RESEND_API_KEY.
import { createClient } from "jsr:@supabase/supabase-js@2";

const SITE = "https://theoutpostunlocked.com";
const LOGIN = SITE + "/members-preview/#login";
const cors = {
  "Access-Control-Allow-Origin": SITE,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

function email(username: string) {
  const text = `Hello ${username}

Your account is ready. Log in any time:
Member Log In: ${LOGIN}

Discretion comes first here. Your real name and ID are never shown to other members.

Now go be a little bad. Your secret is safe with us.

XOXO,
Mia`;
  const u = esc(username);
  const html = `<!doctype html><html><body style="margin:0;background:#f6f1ea;font-family:Georgia,'Times New Roman',serif;color:#2a1424">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:40px 16px">
<table role="presentation" width="520" cellpadding="0" cellspacing="0" style="max-width:520px;background:#ffffff;border:1px solid #d8c08a">
<tr><td style="padding:36px 40px 8px;text-align:center;letter-spacing:6px;font-size:13px;color:#a8873f">THE OUTPOST</td></tr>
<tr><td style="padding:16px 40px 0;font-size:18px">Hello ${u}</td></tr>
<tr><td style="padding:16px 40px 0;font-size:16px;line-height:1.6">Your account is ready. Log in any time:</td></tr>
<tr><td style="padding:22px 40px;text-align:center">
<a href="${LOGIN}" style="display:inline-block;background:#d8b878;color:#1c0918;text-decoration:none;padding:14px 34px;font-family:Arial,Helvetica,sans-serif;font-size:14px;letter-spacing:2px">Member Log In</a></td></tr>
<tr><td style="padding:0 40px;font-size:16px;line-height:1.6">Discretion comes first here. Your real name and ID are never shown to other members.</td></tr>
<tr><td style="padding:16px 40px 0;font-size:16px;line-height:1.6">Now go be a little bad. Your secret is safe with us.</td></tr>
<tr><td style="padding:24px 40px 40px;font-size:16px;line-height:1.6">XOXO,<br>Mia</td></tr>
</table></td></tr></table></body></html>`;
  return { text, html };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);

  const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const token = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  const apikey = req.headers.get("apikey") || "";
  let secretKeys: string[] = [];
  try { secretKeys = Object.values(JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}")) as string[]; } catch { /* none */ }
  const trusted = [token, apikey].some((k) => k && (k === service || secretKeys.includes(k)));
  if (!trusted) {
    if (!token) return json({ error: "auth" }, 401);
    const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: "Bearer " + token } } });
    const { data: ok } = await asUser.rpc("is_admin");
    if (ok !== true) return json({ error: "auth" }, 401);
  }

  const { application_id } = await req.json().catch(() => ({}));
  if (!application_id) return json({ error: "application_id" }, 400);

  const admin = createClient(url, service);
  const { data: app } = await admin.from("applications")
    .select("id,username,status,welcome_sent_at").eq("id", application_id).maybeSingle();
  if (!app) return json({ error: "not found" }, 404);
  if (app.status !== "approved") return json({ sent: false, reason: "not approved" });
  if (app.welcome_sent_at) return json({ sent: false, reason: "already sent" });

  const { data: u } = await admin.auth.admin.getUserById(app.id);
  const to = u?.user?.email;
  if (!to) return json({ error: "no email" }, 400);

  // Claim first so two calls can't send twice.
  const now = new Date().toISOString();
  const { data: claimed } = await admin.from("applications").update({ welcome_sent_at: now })
    .eq("id", app.id).is("welcome_sent_at", null).select("id");
  if (!claimed || !claimed.length) return json({ sent: false, reason: "already sent" });

  const { text, html } = email(app.username || "there");
  const r = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { Authorization: "Bearer " + Deno.env.get("RESEND_API_KEY"), "Content-Type": "application/json" },
    body: JSON.stringify({
      from: "The Outpost Unlocked <noreply@theoutpostunlocked.com>",
      to: [to], subject: "The Outpost", text, html,
    }),
  });
  if (!r.ok) {
    console.error("resend", r.status, await r.text());
    await admin.from("applications").update({ welcome_sent_at: null }).eq("id", app.id);
    return json({ sent: false, reason: "send failed" }, 502);
  }
  return json({ sent: true });
});
