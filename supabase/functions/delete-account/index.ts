// Deletes the signed-in member's account and everything tied to it (Apple requires in-app deletion).
// Called by the member area (Settings > Account). Deploy with JWT verification OFF (the member's token is checked below).
import { createClient } from "jsr:@supabase/supabase-js@2";

const SITE = "https://theoutpostunlocked.com";
const cors = {
  "Access-Control-Allow-Origin": SITE,
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

async function wipeFolder(admin: any, bucket: string, uid: string) {
  // Files go in batches until the folder is empty. Any failure stops the deletion, so nothing is silently left behind.
  for (let i = 0; i < 50; i++) {
    const { data, error } = await admin.storage.from(bucket).list(uid, { limit: 1000 });
    if (error) throw error;
    const paths = (data || []).map((f: any) => `${uid}/${f.name}`);
    if (!paths.length) return;
    const { error: re } = await admin.storage.from(bucket).remove(paths);
    if (re) throw re;
  }
  throw new Error("could not empty " + bucket);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "sign in" }, 401);

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });
  const { data: u, error: ue } = await admin.auth.getUser(token);
  if (ue || !u?.user) return json({ error: "sign in" }, 401);
  const uid = u.user.id;

  try {
    for (const b of ["member-photos", "application-photos", "member-videos", "event-flyers", "message-photos"]) await wipeFolder(admin, b, uid);
    // Private photos other members sent to this member
    const { data: got, error: ge } = await admin.from("messages").select("photo_path").eq("recipient_id", uid).not("photo_path", "is", null);
    if (ge) throw ge;
    const recv = (got || []).map((m: any) => m.photo_path);
    for (let i = 0; i < recv.length; i += 500) {
      const { error: re } = await admin.storage.from("message-photos").remove(recv.slice(i, i + 500));
      if (re) throw re;
    }
    if (u.user.email) await admin.from("waitlist").delete().eq("email", u.user.email);
    await admin.from("profile_photos").delete().eq("user_id", uid);
    await admin.from("profiles").delete().eq("id", uid);
    await admin.from("applications").delete().eq("id", uid);
    const { error } = await admin.auth.admin.deleteUser(uid);
    if (error) throw error;
    return json({ deleted: true });
  } catch (e) {
    console.error(e);
    return json({ error: "Could not delete the account" }, 500);
  }
});
