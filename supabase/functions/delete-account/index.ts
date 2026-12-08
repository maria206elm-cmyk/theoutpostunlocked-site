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
  const { data } = await admin.storage.from(bucket).list(uid, { limit: 1000 });
  const paths = (data || []).map((f: any) => `${uid}/${f.name}`);
  if (paths.length) await admin.storage.from(bucket).remove(paths);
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
    await wipeFolder(admin, "member-photos", uid);
    await wipeFolder(admin, "application-photos", uid);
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
