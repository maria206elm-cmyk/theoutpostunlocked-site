// AI check for an event flyer (Parties & Events). Events go live right away; the flyer
// shows to members only after this check passes. Flagged flyers wait for the admin.
// Flags contact details / QR codes, nudity or sexual content, and anyone who may be under 18.
// Logos and venue branding are fine on a flyer.
// Deploy with JWT verification OFF (auth is checked below). Secret: ANTHROPIC_API_KEY.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { encodeBase64 } from "jsr:@std/encoding@1/base64";

const SITE = "https://theoutpostunlocked.com";
const cors = {
  "Access-Control-Allow-Origin": SITE,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

const MODEL = "claude-sonnet-5-5";
const SCHEMA = {
  type: "object",
  properties: {
    contact_info: { type: "boolean", description: "A phone number, email, social media handle or username, website or web address, QR code, messaging-app logo with a name, or payment handle is visible" },
    minor_present: { type: "boolean", description: "Anyone who looks under 18 appears in the image" },
    adult: { type: "boolean", description: "Nudity (exposed genitals, female nipples, fully exposed buttocks), a sexual act, or a clearly sexually explicit pose" },
    notes: { type: "string", description: "One short sentence about any problem, or empty" },
  },
  required: ["contact_info", "minor_present", "adult", "notes"],
  additionalProperties: false,
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const admin = createClient(url, service, { auth: { persistSession: false } });
  const token = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "auth" }, 401);
  const { event_id } = await req.json().catch(() => ({}));
  if (!event_id) return json({ error: "event_id" }, 400);

  const { data: ev } = await admin.from("events").select("*").eq("id", event_id).maybeSingle();
  if (!ev || !ev.flyer_path) return json({ error: "not found" }, 404);

  // The event's host, or the admin, may ask for a check
  if (token !== service) {
    const { data: u } = await admin.auth.getUser(token);
    let ok = !!u?.user && u.user.id === ev.host_id;
    if (!ok && u?.user) {
      const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: "Bearer " + token } } });
      const { data: isAdmin } = await asUser.rpc("is_admin");
      ok = isAdmin === true;
    }
    if (!ok) return json({ error: "auth" }, 401);
  }

  try {
    const { data: file, error: fe } = await admin.storage.from("event-flyers").download(ev.flyer_path);
    if (fe || !file) throw new Error("download");
    const b64 = encodeBase64(new Uint8Array(await file.arrayBuffer()));
    const type = file.type && file.type.startsWith("image/") ? file.type : "image/jpeg";
    const r = await fetch("https://api.anthropic.com/v1/messages", {
      method: "POST",
      headers: { "x-api-key": Deno.env.get("ANTHROPIC_API_KEY")!, "anthropic-version": "2023-06-01", "content-type": "application/json" },
      body: JSON.stringify({
        model: MODEL, max_tokens: 800,
        output_config: { format: { type: "json_schema", schema: SCHEMA } },
        messages: [{ role: "user", content: [
          { type: "text", text: "You review a party or event flyer posted by a member of an adults-only (21+) dating site. Flyers are shown to every member, so they must not contain nudity or sexual content. Members may not share contact details or move conversations to other apps, so look closely for QR codes, phone numbers, emails, usernames, handles, links and web addresses, including small print. Venue names, logos and branding are fine. Be strict about anyone who may be under 18. Answer in the required JSON format." },
          { type: "image", source: { type: "base64", media_type: type, data: b64 } },
        ] }],
      }),
    });
    if (!r.ok) throw new Error("ai " + r.status + " " + (await r.text()).slice(0, 200));
    const out = await r.json();
    const text = (out.content || []).find((c: any) => c.type === "text");
    const res = JSON.parse(text.text);
    const problems: string[] = [];
    // A partner business may show its website or phone on its own flyer; members may not
    const { data: partner } = await admin.from("partners").select("id").eq("id", ev.host_id).eq("status", "approved").maybeSingle();
    if (res.contact_info && !partner) problems.push("Contact details, a link or a QR code");
    if (res.adult) problems.push("Nudity or sexual content");
    if (res.minor_present) problems.push("Someone who may be under 18");
    const upd = {
      flyer_review: problems.length ? "flagged" : "ok",
      flyer_notes: problems.length ? problems.join(", ") + (res.notes ? ". " + res.notes : "") : null,
    };
    await admin.from("events").update(upd).eq("id", event_id);
    return json({ review: upd.flyer_review, notes: upd.flyer_notes });
  } catch (e) {
    console.error(e);
    return json({ error: "Could not check the flyer" }, 500);
  }
});
