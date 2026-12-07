// Gibt eine signierte Upload-Adresse für Fotos/Videos zurück:
// a) Admin (Mesut): Admin-Schlüssel + wedding-ID; b) angemeldete Nutzer: Bearer-Token, Ablage unter u/<user-id>/.
// Projekt A: App-Schema "hochzeit", Bucket "hochzeit-media".
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const BUCKET = "hochzeit-media";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, "Content-Type": "application/json" } });
const TYPES: Record<string, string> = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "video/mp4": "mp4", "video/quicktime": "mov", "video/webm": "webm" };

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  let body: { key?: string; wedding?: string; type?: string };
  try { body = await req.json(); } catch { return json({ error: "bad json" }, 400); }
  const { key, wedding, type } = body;
  const ext = TYPES[type ?? ""];
  if (!ext) return json({ error: "Dateityp nicht erlaubt" }, 400);
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "hochzeit" } });
  let path: string;
  if (key) {
    if (!wedding || !/^[a-z0-9-]{3,80}$/.test(wedding)) return json({ error: "bad request" }, 400);
    const { data: ok, error: e1 } = await sb.rpc("_is_admin", { p_key: key });
    if (e1) return json({ error: e1.message }, 500);
    if (!ok) return json({ error: "not allowed" }, 401);
    path = `${wedding}/${crypto.randomUUID()}.${ext}`;
  } else {
    const jwt = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data: u, error: e2 } = await sb.auth.getUser(jwt);
    if (e2 || !u?.user) return json({ error: "Bitte anmelden" }, 401);
    path = `u/${u.user.id}/${crypto.randomUUID()}.${ext}`;
  }
  const { data, error } = await sb.storage.from(BUCKET).createSignedUploadUrl(path);
  if (error) return json({ error: error.message }, 500);
  const publicUrl = sb.storage.from(BUCKET).getPublicUrl(path).data.publicUrl;
  return json({ path, signedUrl: data.signedUrl, token: data.token, publicUrl });
});
