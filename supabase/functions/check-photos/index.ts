// Automatic photo check for one application.
// Called by didit-webhook after an ID is approved, or by an admin ("Re-check photos").
// Deploy with JWT verification OFF (auth is checked below).
// Secrets: ANTHROPIC_API_KEY, DIDIT_API_KEY.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { encodeBase64 } from "jsr:@std/encoding@1/base64";

const SITE = "https://theoutpostunlocked.com";
// OFF until card payments (CCBill) are live: people can apply, but only the admin can let anyone in.
const AUTO_APPROVE = false;

const cors = {
  "Access-Control-Allow-Origin": SITE,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

const MODEL = "claude-sonnet-5-5";
const TYPES = ["image/jpeg", "image/png", "image/webp", "image/gif"];

const TOOL = {
  name: "report",
  description: "Report the review of each photo.",
  input_schema: {
    type: "object",
    properties: {
      photos: {
        type: "array",
        items: {
          type: "object",
          properties: {
            index: { type: "integer", description: "Photo number, starting at 1" },
            adult_faces_visible: { type: "integer", description: "How many adult faces are clearly visible and recognizable" },
            face_covered: { type: "boolean", description: "A face is blurred, masked, cropped off, emoji-covered or hidden" },
            nudity: { type: "boolean", description: "Exposed genitals, exposed female nipples, fully exposed buttocks, or a sexual act" },
            minor_present: { type: "boolean", description: "Anyone who looks under 18 appears in the photo" },
            contact_info: { type: "boolean", description: "Phone number, email, social media handle, website, QR code or payment handle is visible" },
            watermark: { type: "boolean", description: "A watermark, logo overlay or stock-photo mark is visible" },
            notes: { type: "string", description: "One short sentence about any problem, or empty" },
          },
          required: ["index", "adult_faces_visible", "face_covered", "nudity", "minor_present", "contact_info", "watermark", "notes"],
          additionalProperties: false,
        },
      },
      best_face_photo: { type: "integer", description: "Photo number with the clearest single face of the applicant, or 0 if none" },
    },
    required: ["photos", "best_face_photo"],
    additionalProperties: false,
  },
};

async function reviewPhotos(imgs: { type: string; b64: string }[], couple: boolean) {
  const content: any[] = [{
    type: "text",
    text: `You review profile photos for an adults-only (21+) dating site. The applicant is ${couple ? "a couple (two people)" : "one person"}.
Check each photo carefully and answer in the required JSON format. Lingerie and swimwear are allowed; only report nudity as defined.
Be strict about anyone who may be under 18. Photos are numbered in order.`,
  }];
  imgs.forEach((im, i) => {
    content.push({ type: "text", text: `Photo ${i + 1}:` });
    content.push({ type: "image", source: { type: "base64", media_type: im.type, data: im.b64 } });
  });
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: {
      "x-api-key": Deno.env.get("ANTHROPIC_API_KEY")!,
      "anthropic-version": "2023-06-01",
      "content-type": "application/json",
    },
    body: JSON.stringify({
      model: MODEL, max_tokens: 4000,
      output_config: { format: { type: "json_schema", schema: TOOL.input_schema } },
      messages: [{ role: "user", content }],
    }),
  });
  if (!r.ok) throw new Error("ai " + r.status + " " + (await r.text()).slice(0, 300));
  const out = await r.json();
  const text = (out.content || []).find((c: any) => c.type === "text");
  if (!text) throw new Error("ai no result");
  return JSON.parse(text.text) as { photos: any[]; best_face_photo: number };
}

async function idDecision(sessionId: string) {
  const r = await fetch(`https://verification.didit.me/v3/session/${sessionId}/decision/`, {
    headers: { "x-api-key": Deno.env.get("DIDIT_API_KEY")! },
  });
  if (!r.ok) return { selfie: null, gender: null, over21: null as boolean | null };
  const d = await r.json();
  const l = (d.liveness_checks || [])[0];
  const v = (d.id_verifications || [])[0];
  // 21+ is decided by the birth date on the ID (or the age Didit read), never by what the applicant typed.
  let over21: boolean | null = null;
  const dob = v && v.date_of_birth ? new Date(String(v.date_of_birth).slice(0, 10) + "T00:00:00Z") : null;
  if (dob && !isNaN(dob.getTime())) {
    const cutoff = new Date(); cutoff.setUTCFullYear(cutoff.getUTCFullYear() - 21);
    over21 = dob.getTime() <= cutoff.getTime();
  } else if (v && typeof v.age === "number") over21 = v.age >= 21;
  return { over21, selfie: (l && l.reference_image) || null, gender: (v && v.gender) ? String(v.gender).toUpperCase() : null };
}

async function faceMatch(photo: { type: string; bytes: Uint8Array }, selfie: Blob) {
  const fd = new FormData();
  fd.append("user_image", new Blob([photo.bytes], { type: photo.type }), "photo." + photo.type.split("/")[1]);
  fd.append("ref_image", selfie, "selfie.jpg");
  fd.append("save_api_request", "false");
  const r = await fetch("https://verification.didit.me/v3/face-match/", {
    method: "POST", headers: { "x-api-key": Deno.env.get("DIDIT_API_KEY")! }, body: fd,
  });
  if (!r.ok) throw new Error("match " + r.status);
  const fm = (await r.json()).face_match || {};
  return { status: fm.status as string, score: fm.score as number | null };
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
    .select("id,status,photo_paths,partner_involvement,id_session_id,id_status,flags").eq("id", application_id).maybeSingle();
  if (!app) return json({ error: "not found" }, 404);

  const couple = app.partner_involvement === "both";
  const flags = new Set<string>((app.flags || []).filter((f: string) => !f.startsWith("photo_")));
  const result: any = { checked: [], match: null, errors: [] };
  let ageOk: boolean | null = null;

  try {
    let dec: Awaited<ReturnType<typeof idDecision>> | null = null;
    if (app.id_status === "approved" && app.id_session_id) {
      dec = await idDecision(app.id_session_id);
      ageOk = dec.over21;
      if (ageOk === null) flags.add("photo_id_age_unknown");
      else if (!ageOk) flags.add("photo_under_21");
    }
    const photos: { type: string; bytes: Uint8Array }[] = [];
    for (const p of app.photo_paths || []) {
      const { data: blob, error } = await admin.storage.from("application-photos").download(p);
      if (error || !blob) { result.errors.push("Could not open a photo"); continue; }
      const type = blob.type && TYPES.includes(blob.type) ? blob.type
        : p.endsWith(".png") ? "image/png" : p.endsWith(".webp") ? "image/webp" : "image/jpeg";
      const bytes = new Uint8Array(await blob.arrayBuffer());
      if (bytes.length > 5 * 1024 * 1024) { result.errors.push("A photo is too large to check"); continue; }
      photos.push({ type, bytes });
    }
    if (!photos.length) flags.add("photo_none");
    else {
      const rv = await reviewPhotos(photos.map((x) => ({ type: x.type, b64: encodeBase64(x.bytes) })), couple);
      result.checked = rv.photos;
      const ps = rv.photos || [];
      if (ps.some((x) => x.nudity)) flags.add("photo_nudity");
      if (ps.some((x) => x.minor_present)) flags.add("photo_minor");
      if (ps.some((x) => x.contact_info || x.watermark)) flags.add("photo_contact_info");
      if (ps.some((x) => x.face_covered)) flags.add("photo_face_covered");
      if (!ps.some((x) => x.adult_faces_visible >= 1)) flags.add("photo_no_face");
      if (couple && !ps.some((x) => x.adult_faces_visible >= 2)) flags.add("photo_partner_missing");
      if (ps.some((x) => x.adult_faces_visible > (couple ? 2 : 1))) flags.add("photo_other_people");

      // Does the applicant's photo match their ID selfie?
      const best = photos[(rv.best_face_photo || 0) - 1];
      if (best && dec) {
        // Women hold the keys: the verified ID must be a woman's (solo or couple).
        result.id_gender = dec.gender;
        if (!dec.gender) flags.add("photo_id_gender_unknown");
        else if (!dec.gender.startsWith("F")) flags.add("photo_id_not_woman");
        const sUrl = dec.selfie;
        const sRes = sUrl ? await fetch(sUrl) : null;
        if (sRes && sRes.ok) {
          const m = await faceMatch(best, await sRes.blob());
          result.match = m;
          if (m.status !== "Approved") flags.add("photo_face_mismatch");
        } else { result.errors.push("ID selfie not available for face match"); flags.add("photo_check_error"); }
      }
    }
  } catch (e) {
    console.error(e);
    result.errors.push("Photo check failed");
    flags.add("photo_check_error");
  }

  const photoFlags = [...flags].filter((f) => f.startsWith("photo_"));
  const photo_status = photoFlags.length ? "flagged" : "passed";
  // Auto-approve: ID verified, photos passed, nothing flagged, still waiting.
  const auto = AUTO_APPROVE && photo_status === "passed" && app.id_status === "approved" && app.status === "pending" && flags.size === 0
    && !!app.id_session_id && result.match?.status === "Approved" && ageOk === true;
  const now = new Date().toISOString();
  await admin.from("applications").update({
    photo_status, photo_result: result, photo_checked_at: now, flags: [...flags], ...(ageOk === null ? {} : { id_age_ok: ageOk }),
    ...(auto ? { status: "approved", auto_approved: true, reviewed_at: now } : {}),
  }).eq("id", app.id);

  if (auto) {
    await fetch(url + "/functions/v1/send-welcome", {
      method: "POST",
      headers: { Authorization: "Bearer " + service, "Content-Type": "application/json" },
      body: JSON.stringify({ application_id: app.id }),
    }).catch((e) => console.error("welcome", e));
  }

  return json({ photo_status, flags: photoFlags, auto_approved: auto });
});
