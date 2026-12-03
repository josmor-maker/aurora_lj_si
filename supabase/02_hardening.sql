-- Hardening after review (2026-12-03):
--  * pg_net moved out of the public schema
--  * submit_lead: caps on how many leads can arrive (stops Slack floods), same phone within 10 min is not saved twice
--  * admin_leads: after 10 wrong passwords in 15 minutes every attempt is refused for the rest of that window
--  * Slack text: visitor input is escaped and shown as code, so it can't become a disguised link
--  * ping(): the Worker's daily cron calls it so the free project is never paused for inactivity
--  * service_role (the Worker's secret key) can call everything; anon access is removed in 03_lock_anon.sql
--    once the secret key is set in Cloudflare

drop extension if exists pg_net cascade;
create extension pg_net schema extensions;

create table if not exists public.admin_failures (at timestamptz not null default now());
alter table public.admin_failures enable row level security;
revoke all on public.admin_failures from anon, authenticated;

create or replace function public.submit_lead(p jsonb)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare
  v_name  text := left(btrim(regexp_replace(coalesce(p->>'name',  ''), '[\r\n]+', ' ', 'g')), 120);
  v_phone text := left(btrim(regexp_replace(coalesce(p->>'phone', ''), '[\r\n]+', ' ', 'g')), 40);
  v_id bigint;
begin
  if v_name = '' or length(regexp_replace(v_phone, '\D', '', 'g')) < 6 then
    raise exception 'name and phone are required' using errcode = '22023';
  end if;
  -- same phone again within 10 minutes: keep the first one, no second Slack ping
  select id into v_id from public.leads
   where right(regexp_replace(phone, '\D', '', 'g'), 8) = right(regexp_replace(v_phone, '\D', '', 'g'), 8) and created_at > now() - interval '10 minutes'
   order by id desc limit 1;
  if v_id is not null then return v_id; end if;
  -- flood guard: real traffic is a few leads a week
  if (select count(*) from public.leads where created_at > now() - interval '10 minutes') >= 10
  or (select count(*) from public.leads where created_at > now() - interval '1 day') >= 60 then
    raise exception 'too many leads right now' using errcode = '53400';
  end if;
  insert into public.leads (name, phone, email, visit_date, visit_time, plan, work, lang, page)
  values (
    v_name, v_phone,
    nullif(left(btrim(coalesce(p->>'email', '')), 200), ''),
    case when p->>'date' ~ '^\d{4}-\d{2}-\d{2}$' then (p->>'date')::date end,
    nullif(left(p->>'time', 40), ''), nullif(left(p->>'plan', 40), ''),
    nullif(left(btrim(coalesce(p->>'work', '')), 300), ''), nullif(left(p->>'lang', 2), ''),
    nullif(left(p->>'page', 200), '')
  ) returning id into v_id;
  return v_id;
end $$;

-- Visitor text for Slack: no markup, no links. Escapes & < > (Slack's link syntax) and shows it as inline code.
create or replace function public.slack_safe(t text)
returns text language sql immutable as $$
  select case when t is null or btrim(t) = '' then null else
    '`' || replace(replace(replace(replace(t, '`', ''''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;') || '`' end
$$;

create or replace function public.notify_lead_slack()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare
  hook text := (select decrypted_secret from vault.decrypted_secrets where name = 'slack_webhook');
  msg  text;
begin
  if hook is null then return new; end if;
  msg := ':wave: *New lead:* ' || slack_safe(new.name)
      || E'\n:telephone_receiver: ' || slack_safe(new.phone)
      || coalesce(E'\n:email: ' || slack_safe(new.email), '')
      || coalesce(E'\n:calendar: ' || to_char(new.visit_date, 'Dy DD.MM.YYYY') || coalesce(', ' || slack_safe(new.visit_time), ''), '')
      || coalesce(E'\n:office: ' || slack_safe(new.plan), '')
      || coalesce(E'\n:hammer_and_wrench: ' || slack_safe(new.work), '')
      || E'\n<https://aurora-lj.josmor.workers.dev/admin/|All leads>';
  perform net.http_post(url := hook, body := jsonb_build_object('text', msg, 'unfurl_links', false, 'unfurl_media', false), headers := '{"Content-Type":"application/json"}'::jsonb);
  return new;
end $$;

drop function if exists public.admin_leads(text);
-- Returns {"error": ...} instead of raising, so the failed attempt is actually recorded (an error would roll it back).
create or replace function public.admin_leads(pw text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare h text := (select decrypted_secret from vault.decrypted_secrets where name = 'admin_password_hash');
begin
  delete from public.admin_failures where at < now() - interval '1 day';
  if (select count(*) from public.admin_failures where at > now() - interval '15 minutes') >= 10 then
    return jsonb_build_object('error', 'locked');
  end if;
  if h is null or pw is null or crypt(pw, h) <> h then
    insert into public.admin_failures default values;
    perform pg_sleep(1);
    return jsonb_build_object('error', 'wrong password');
  end if;
  return jsonb_build_object('leads', coalesce((select jsonb_agg(l order by l.created_at desc) from (select * from public.leads order by created_at desc limit 5000) l), '[]'::jsonb));
end $$;

create or replace function public.ping() returns int language sql stable as $$ select 1 $$;

revoke all on function public.submit_lead(jsonb), public.admin_leads(text), public.ping(), public.slack_safe(text) from public, authenticated;
grant execute on function public.submit_lead(jsonb), public.admin_leads(text), public.ping() to service_role;
-- still open to anon until the Worker uses the secret key (then run 03_lock_anon.sql)
grant execute on function public.submit_lead(jsonb), public.admin_leads(text), public.ping() to anon;
