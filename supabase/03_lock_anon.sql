-- Run once the Worker has SUPABASE_SECRET_KEY in Cloudflare: the public key then can't call anything.
revoke execute on function public.submit_lead(jsonb), public.admin_leads(text), public.ping(), public.slack_safe(text) from anon, authenticated, public;
