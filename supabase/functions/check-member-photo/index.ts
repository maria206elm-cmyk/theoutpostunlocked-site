// AI check for one member photo uploaded in the member area.
// Called by the member's browser right after upload (or by the admin to re-check).
// Flags QR codes, phone numbers, social handles, links, watermarks and anyone who may be under 18.
// Nude or suggestive photos are allowed but are marked Adult (website only, never in the app).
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
    contact_info: { type: "boolean", description: "A phone number, email, social media handle or username, website, QR code, messaging-app logo with a name, or payment handle is visible" },
    watermark: { type: "boolean", description: "A watermark, logo overlay or stock-photo mark is visible" },
    minor_present: { type: "boolean", description: "Anyone who looks under 18 appears in the photo" },
    face_hidden: { type: "boolean", description: "The main person's face is blurred, pixelated, covered by an emoji or sticker, cropped off, masked or turned fully away" },
    adult: { type: "boolean", description: "Nudity (exposed genitals, female nipples, fully exposed buttocks), a sexual act, or a clearly sexually suggestive pose" },
    notes: { type: "string", description: "One short sentence about any problem, or empty" },
  },
  required: ["contact_info", "watermark", "minor_present", "face_hidden", "adult", "notes"],
  additionalProperties: false,
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
  const admin = createClient(url, service, { auth: { persistSession: false } });
  const token = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "auth" }, 401);
  const { photo_id } = await req.json().catch(() => ({}));
  if (!photo_id) return json({ error: "photo_id" }, 400);

  const { data: photo } = await admin.from("profile_photos").select("*").eq("id", photo_id).maybeSingle();
  if (!photo) return json({ error: "not found" }, 404);

  // The photo's owner, or the admin, may ask for a check
  if (token !== service) {
    const { data: u } = await admin.auth.getUser(token);
    let ok = !!u?.user && u.user.id === photo.user_id;
    if (!ok && u?.user) {
      const asUser = createClient(url, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: "Bearer " + token } } });
      const { data: isAdmin } = await asUser.rpc("is_admin");
      ok = isAdmin === true;
    }
    if (!ok) return json({ error: "auth" }, 401);
  }

  try {
    const { data: file, error: fe } = await admin.storage.from("member-photos").download(photo.path);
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
          { type: "text", text: "You review a member photo for an adults-only (21+) dating site. Members may not share contact details or move conversations to other apps, so look closely for QR codes, phone numbers, usernames, handles, links and app logos, including small text on signs, screens, shirts or stickers. Be strict about anyone who may be under 18. Answer in the required JSON format." },
          { type: "image", source: { type: "base64", media_type: type, data: b64 } },
        ] }],
      }),
    });
    if (!r.ok) throw new Error("ai " + r.status + " " + (await r.text()).slice(0, 200));
    const out = await r.json();
    const text = (out.content || []).find((c: any) => c.type === "text");
    const res = JSON.parse(text.text);
    const problems: string[] = [];
    if (res.contact_info) problems.push("Contact details or a QR code");
    if (res.watermark) problems.push("Watermark or logo");
    if (res.minor_present) problems.push("Someone who may be under 18");
    // Faces, not filters: public photos must show a face unless the member has the Discreet add-on
    if (res.face_hidden && !photo.is_private) {
      const { data: prof } = await admin.from("profiles").select("discreet").eq("id", photo.user_id).maybeSingle();
      if (!prof || !prof.discreet) problems.push("Blurred or hidden face");
    }
    const upd: Record<string, unknown> = {
      review: problems.length ? "flagged" : "ok",
      review_notes: problems.length ? problems.join(", ") + (res.notes ? ". " + res.notes : "") : null,
    };
    if (res.adult && !photo.is_adult) upd.is_adult = true;
    await admin.from("profile_photos").update(upd).eq("id", photo_id);
    return json({ review: upd.review, adult: !!(res.adult || photo.is_adult), notes: upd.review_notes });
  } catch (e) {
    console.error(e);
    return json({ error: "Could not check the photo" }, 500);
  }
});
