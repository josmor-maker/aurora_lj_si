// Cloudflare Worker: serves the static site, saves first-visit leads and serves the leads list for /admin/.
// Cloudflare serves matching files first; this code only runs for URLs that match no file.
//
// Leads are saved in Supabase (project "AuroraCoworking", see supabase/leads.sql). Saving a lead also pings
// Aurora's Slack from inside Supabase. The Slack webhook and the /admin/ password hash live in Supabase Vault,
// not here. The key below is Supabase's publishable key: it is safe in public code and can only call
// submit_lead (save one lead) and admin_leads (list leads, needs the admin password).
//
// Optional email copy through Resend (https://resend.com). Set these in Cloudflare (Workers > aurora-lj > Settings > Variables):
//   RESEND_API_KEY  secret, from Resend
//   VISIT_FROM      e.g. "Aurora Ljubljana <visits@auroracoworking.com>" (the domain must be verified in Resend)
//   VISIT_TO        where requests go, default info@auroracoworking.com

const SUPABASE_URL = "https://zdobusptveanvadfrcdu.supabase.co";
const SUPABASE_KEY = "sb_publishable_W4jGxUOLbXw2GIgHAKfJhw_BfxDjQtD";

const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json", "cache-control": "no-store" } });
const clean = (v, max = 300) => String(v ?? "").replace(/[\r\n]+/g, " ").trim().slice(0, max);
const esc = (s) => s.replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

const rpc = (fn, args) => fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
  method: "POST",
  headers: { apikey: SUPABASE_KEY, authorization: `Bearer ${SUPABASE_KEY}`, "content-type": "application/json" },
  body: JSON.stringify(args),
});

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/api/first-visit") return firstVisit(request, env);
    if (url.pathname === "/api/leads") return leads(request);

    const res = await env.ASSETS.fetch(request);
    if (res.status !== 404) return res;
    const page = await env.ASSETS.fetch(new Request(new URL("/404", url)));
    return new Response(page.body, { status: 404, headers: { "content-type": "text/html; charset=utf-8" } });
  },
};

async function firstVisit(request, env) {
  if (request.method !== "POST") return json({ error: "method" }, 405);
  let d;
  try { d = await request.json(); } catch { return json({ error: "bad json" }, 400); }
  if (d.company_website) return json({ ok: true }); // honeypot: pretend it worked

  const v = {
    name: clean(d.name, 120), phone: clean(d.phone, 40), email: clean(d.email, 200),
    date: clean(d.date, 10), time: clean(d.time, 40), plan: clean(d.plan, 40), work: clean(d.work, 300), lang: clean(d.lang, 2), page: clean(d.page, 200),
  };
  if (!v.name || v.phone.replace(/\D/g, "").length < 6) return json({ error: "name and phone required" }, 422);
  if (v.email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v.email)) v.email = "";
  if (!/^\d{4}-\d{2}-\d{2}$/.test(v.date)) v.date = "";

  // 1. Save the lead (this also pings Slack).
  let saved = false;
  try { saved = (await rpc("submit_lead", { p: v })).ok; } catch {}

  // 2. Email copy, only when Resend is set up.
  let mailed = false;
  if (env.RESEND_API_KEY && env.VISIT_FROM) {
    const rows = [["Name", v.name], ["Phone", v.phone], ["Email", v.email], ["Day", v.date], ["Time", v.time], ["Interested in", v.plan], ["Works on", v.work], ["Language", v.lang]]
      .filter(([, x]) => x);
    const text = rows.map(([k, x]) => `${k}: ${x}`).join("\n");
    const html = `<h2>New first visit ☕</h2><table cellpadding="6">${rows.map(([k, x]) => `<tr><td><b>${k}</b></td><td>${esc(x)}</td></tr>`).join("")}</table><p>All leads: https://aurora-lj.josmor.workers.dev/admin/</p>`;
    try {
      const res = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: { authorization: `Bearer ${env.RESEND_API_KEY}`, "content-type": "application/json" },
        body: JSON.stringify({
          from: env.VISIT_FROM,
          to: [env.VISIT_TO || "info@auroracoworking.com"],
          ...(v.email ? { reply_to: v.email } : {}),
          subject: `First visit: ${v.name}${v.date ? `, ${v.date}` : ""}${v.time ? ` (${v.time})` : ""}`,
          text, html,
        }),
      });
      mailed = res.ok;
    } catch {}
  }

  if (!saved && !mailed) return json({ error: "not saved" }, 502); // the page then falls back to the visitor's email app
  return json({ ok: true });
}

// /admin/ asks here with the password; Supabase checks it.
async function leads(request) {
  if (request.method !== "POST") return json({ error: "method" }, 405);
  let d;
  try { d = await request.json(); } catch { return json({ error: "bad json" }, 400); }
  const res = await rpc("admin_leads", { pw: String(d.password ?? "").slice(0, 200) });
  if (!res.ok) return json({ error: "wrong password" }, 401);
  return json({ leads: await res.json() });
}
