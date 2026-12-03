-- Aurora leads: the first-visit form saves here (through worker.js), Slack gets pinged, /admin/ lists them.
-- Secrets live in Supabase Vault, never in this repo:
--   slack_webhook        Slack incoming-webhook URL for the Aurora workspace
--   admin_password_hash  bcrypt hash of the /admin/ password (crypt(pw, gen_salt('bf')))

create extension if not exists pg_net;

create table if not exists public.leads (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  name        text not null,
  phone       text not null,
  email       text,
  visit_date  date,
  visit_time  text,
  plan        text,
  work        text,
  lang        text,
  page        text
);
alter table public.leads enable row level security; -- no policies: only the functions below touch it
revoke all on public.leads from anon, authenticated;

-- Called by the Worker with the publishable key.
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
revoke all on function public.submit_lead(jsonb) from public;
grant execute on function public.submit_lead(jsonb) to anon;

-- Slack ping for every new lead.
create or replace function public.notify_lead_slack()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare
  hook text := (select decrypted_secret from vault.decrypted_secrets where name = 'slack_webhook');
  msg  text;
begin
  if hook is null then return new; end if;
  msg := ':wave: *New lead:* ' || new.name || E'\n:telephone_receiver: ' || new.phone
      || coalesce(E'\n:email: ' || new.email, '')
      || coalesce(E'\n:calendar: ' || to_char(new.visit_date, 'Dy DD.MM.YYYY') || coalesce(', ' || new.visit_time, ''), '')
      || coalesce(E'\n:office: ' || new.plan, '')
      || coalesce(E'\n:hammer_and_wrench: ' || new.work, '')
      || E'\n<https://aurora-lj.josmor.workers.dev/admin/|All leads>';
  perform net.http_post(url := hook, body := jsonb_build_object('text', msg), headers := '{"Content-Type":"application/json"}'::jsonb);
  return new;
end $$;
drop trigger if exists leads_slack on public.leads;
create trigger leads_slack after insert on public.leads for each row execute function public.notify_lead_slack();

-- /admin/ list: returns nothing useful without the right password.
create or replace function public.admin_leads(pw text)
returns setof public.leads language plpgsql security definer set search_path = public, extensions as $$
declare h text := (select decrypted_secret from vault.decrypted_secrets where name = 'admin_password_hash');
begin
  if h is null or pw is null or crypt(pw, h) <> h then
    perform pg_sleep(1); -- slow down guessing
    raise exception 'wrong password' using errcode = '28P01';
  end if;
  return query select * from public.leads order by created_at desc limit 5000;
end $$;
revoke all on function public.admin_leads(text) from public;
grant execute on function public.admin_leads(text) to anon;
