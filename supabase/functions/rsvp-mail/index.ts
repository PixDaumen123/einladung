// Schickt dem Kontoinhaber eine E-Mail, wenn ein Gast zu- oder absagt.
// Aufruf nur durch den Datenbank-Trigger hochzeit._notify_rsvp (Header x-hook-secret).
// Versand über Brevo (BREVO_API_KEY) oder Resend (RESEND_API_KEY); Absender: MAIL_FROM, optional MAIL_FROM_NAME.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const SITE = "https://pixdaumen123.github.io/einladung/";
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { db: { schema: "hochzeit" } });
  const { data: sec } = await sb.from("app_secrets").select("value").eq("name", "hook").single();
  if (!sec || req.headers.get("x-hook-secret") !== sec.value) return json({ error: "not allowed" }, 401);

  const { kind, ref, op } = await req.json();
  const log = (wedding_id: string | null, status: string, detail = "") =>
    sb.from("mail_log").insert({ wedding_id, kind, ref, status, detail: detail.slice(0, 500) });

  // Antwort + Karte laden
  let r: any, token: string;
  if (kind === "open") {
    ({ data: r } = await sb.from("open_rsvps").select("*").eq("id", ref).single());
    token = r?.token;
  } else {
    ({ data: r } = await sb.from("rsvps").select("*").eq("token", ref).single());
    token = ref;
  }
  if (!r) return json({ error: "not found" }, 404);
  const { data: g } = await sb.from("guests").select("wedding_id,name").eq("token", token).single();
  const { data: w } = await sb.from("weddings").select("id,config,owner,notify_email").eq("id", g?.wedding_id).single();
  if (!w) return json({ error: "no wedding" }, 404);

  let to = w.notify_email as string | null;
  if (!to && w.owner) {
    const { data: u } = await sb.auth.admin.getUserById(w.owner);
    to = u?.user?.email ?? null;
  }
  if (!to) { await log(w.id, "skipped", "keine Empfänger-Adresse"); return json({ skipped: true }); }

  const couple = `${w.config?.couple?.a ?? ""} & ${w.config?.couple?.b ?? ""}`;
  const names = (r.persons ?? []).map((p: any) => p?.name).filter(Boolean);
  const who = names.length ? names.join(", ") : (g?.name || "Ein Gast");
  const yes = !!r.attending;
  const changed = op === "UPDATE" ? " (geändert)" : "";
  const subject = `${yes ? "Zusage" : "Absage"}${changed}: ${who}`;

  // Stand der Antworten
  let summary = "";
  if (kind === "open") {
    const { data: all } = await sb.from("open_rsvps").select("attending,persons").eq("token", token);
    const y = (all ?? []).filter((x: any) => x.attending);
    const p = y.reduce((n: number, x: any) => n + (x.persons?.length ?? 0), 0);
    summary = `Bisher: ${y.length} Zusagen (${p} Personen), ${(all ?? []).length - y.length} Absagen.`;
  }

  const html = `<div style="font-family:Arial,Helvetica,sans-serif;max-width:520px;margin:auto;color:#2b3a31">
  <p style="font-size:13px;letter-spacing:.1em;text-transform:uppercase;color:#8a7a5a">${esc(couple)}</p>
  <h2 style="margin:0 0 12px;font-weight:normal;font-size:24px">${yes ? "🎉 Neue Zusage" : "Neue Absage"}${esc(changed)}</h2>
  <p style="font-size:16px"><b>${esc(who)}</b> ${yes ? `kommt${names.length > 1 ? ` (${names.length} Personen)` : ""}.` : "kann leider nicht kommen."}</p>
  ${r.message ? `<p style="background:#f4f1ea;padding:14px 16px;border-radius:10px;font-style:italic">„${esc(r.message)}“</p>` : ""}
  ${summary ? `<p style="color:#66736a">${esc(summary)}</p>` : ""}
  <p><a href="${SITE}app.html" style="display:inline-block;background:#3f4c41;color:#fff;padding:12px 20px;border-radius:999px;text-decoration:none">Alle Antworten ansehen</a></p>
  <p style="font-size:12px;color:#999">Du bekommst diese E-Mail, weil du die Einladung erstellt hast.</p></div>`;
  const text = `${subject}\n${r.message ? `Nachricht: ${r.message}\n` : ""}${summary}\nAlle Antworten: ${SITE}app.html`;

  const from = Deno.env.get("MAIL_FROM");
  const fromName = Deno.env.get("MAIL_FROM_NAME") || "Digitale Einladung";
  const brevo = Deno.env.get("BREVO_API_KEY");
  const resend = Deno.env.get("RESEND_API_KEY");
  if (!from || (!brevo && !resend)) { await log(w.id, "not_configured", "MAIL_FROM / API-Key fehlt"); return json({ skipped: "not configured" }); }

  let res: Response;
  if (brevo) {
    res = await fetch("https://api.brevo.com/v3/smtp/email", {
      method: "POST",
      headers: { "api-key": brevo, "Content-Type": "application/json", accept: "application/json" },
      body: JSON.stringify({ sender: { name: fromName, email: from }, to: [{ email: to }], subject, htmlContent: html, textContent: text }),
    });
  } else {
    res = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${resend}`, "Content-Type": "application/json" },
      body: JSON.stringify({ from: `${fromName} <${from}>`, to: [to], subject, html, text }),
    });
  }
  const detail = await res.text();
  await log(w.id, res.ok ? "sent" : "error", res.ok ? "" : `${res.status} ${detail}`);
  return json({ ok: res.ok });
});
