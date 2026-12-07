-- Self-Service: Konten (Supabase Auth), eigene Karten, offener Link, Antworten, E-Mail-Trigger.
-- Nur additive Änderungen.
alter table hochzeit.weddings add column if not exists owner uuid;
alter table hochzeit.weddings add column if not exists notify_email text;
alter table hochzeit.weddings add column if not exists archived boolean not null default false;
create index if not exists weddings_owner_idx on hochzeit.weddings(owner);
alter table hochzeit.guests add column if not exists open boolean not null default false;

create table if not exists hochzeit.open_rsvps(
  id uuid primary key default gen_random_uuid(),
  token text not null references hochzeit.guests(token),
  attending boolean not null,
  persons jsonb not null default '[]'::jsonb,
  message text,
  lang text,
  hidden boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now());
create index if not exists open_rsvps_token_idx on hochzeit.open_rsvps(token);
alter table hochzeit.open_rsvps enable row level security;

create table if not exists hochzeit.app_secrets(name text primary key, value text not null);
alter table hochzeit.app_secrets enable row level security;
insert into hochzeit.app_secrets(name, value) values ('hook', encode(extensions.gen_random_bytes(24), 'hex')) on conflict do nothing;

create table if not exists hochzeit.mail_log(
  id bigserial primary key, wedding_id text, kind text, ref text, status text, detail text,
  created_at timestamptz not null default now());
alter table hochzeit.mail_log enable row level security;

create or replace function hochzeit.get_invitation(p_token text) returns jsonb
language plpgsql security definer set search_path to 'hochzeit', 'extensions' as $$
declare g guests; w weddings; r rsvps;
begin
  select * into g from guests where token = p_token and active;
  if not found then return null; end if;
  select * into w from weddings where id = g.wedding_id;
  if w.archived then return null; end if;
  update guests set opened_at = coalesce(opened_at, now()), open_count = open_count + 1 where token = p_token;
  if not g.open then select * into r from rsvps where token = p_token; end if;
  return jsonb_build_object(
    'config', w.config,
    'free', w.owner is not null,
    'guest', jsonb_build_object('name', g.name, 'max', g.max, 'lang', g.lang, 'open', g.open),
    'rsvp', case when r.token is null then null else jsonb_build_object('attending', r.attending, 'persons', r.persons, 'message', r.message) end);
end $$;

create or replace function hochzeit.submit_open_rsvp(p_token text, p_data jsonb) returns uuid
language plpgsql security definer set search_path to 'hochzeit', 'extensions' as $$
declare g guests; v_persons jsonb; v_att boolean; v_id uuid; v_rid uuid;
begin
  select * into g from guests where token = p_token and active and open;
  if not found then raise exception 'invalid token'; end if;
  v_att := coalesce((p_data->>'attending')::boolean, false);
  v_persons := coalesce(p_data->'persons', '[]'::jsonb);
  if jsonb_typeof(v_persons) <> 'array' or jsonb_array_length(v_persons) > g.max then raise exception 'too many persons'; end if;
  if jsonb_array_length(v_persons) = 0 then raise exception 'name required'; end if;
  if length(v_persons::text) > 5000 or length(coalesce(p_data->>'message','')) > 2000 then raise exception 'too long'; end if;
  begin v_rid := nullif(p_data->>'rid','')::uuid; exception when others then v_rid := null; end;
  if v_rid is not null then
    update open_rsvps set attending = v_att, persons = v_persons, message = nullif(p_data->>'message',''), lang = p_data->>'lang', updated_at = now()
    where id = v_rid and token = p_token and not hidden returning id into v_id;
  end if;
  if v_id is null then
    if (select count(*) from open_rsvps where token = p_token) >= 600 then raise exception 'limit'; end if;
    insert into open_rsvps(token, attending, persons, message, lang)
    values (p_token, v_att, v_persons, nullif(p_data->>'message',''), p_data->>'lang') returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function hochzeit._uid() returns uuid language plpgsql stable as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  return auth.uid();
end $$;

create or replace function hochzeit.my_cards() returns jsonb
language plpgsql stable security definer set search_path to 'hochzeit', 'extensions' as $$
declare u uuid := _uid();
begin
  return coalesce((select jsonb_agg(x order by x->>'updated_at' desc) from (
    select jsonb_build_object('id', w.id, 'couple', w.config->'couple', 'date', w.config->>'date', 'style', w.config->'style',
      'cover', w.config->'photos'->>'cover', 'updated_at', w.updated_at,
      'token', (select g.token from guests g where g.wedding_id = w.id and g.open and g.active limit 1),
      'opens', (select coalesce(sum(g.open_count),0) from guests g where g.wedding_id = w.id and g.open),
      'yes', (select count(*) from open_rsvps r join guests g using(token) where g.wedding_id = w.id and not r.hidden and r.attending),
      'no', (select count(*) from open_rsvps r join guests g using(token) where g.wedding_id = w.id and not r.hidden and not r.attending),
      'persons', (select coalesce(sum(jsonb_array_length(r.persons)),0) from open_rsvps r join guests g using(token) where g.wedding_id = w.id and not r.hidden and r.attending)) x
    from weddings w where w.owner = u and not w.archived) s), '[]'::jsonb);
end $$;

create or replace function hochzeit.my_card(p_id text) returns jsonb
language plpgsql stable security definer set search_path to 'hochzeit', 'extensions' as $$
declare u uuid := _uid(); w weddings;
begin
  select * into w from weddings where id = p_id and owner = u and not archived;
  if not found then raise exception 'not found'; end if;
  return jsonb_build_object('id', w.id, 'config', w.config, 'notify_email', w.notify_email,
    'token', (select g.token from guests g where g.wedding_id = w.id and g.open and g.active limit 1));
end $$;

create or replace function hochzeit.save_my_card(p_id text, p_config jsonb, p_notify text) returns jsonb
language plpgsql security definer set search_path to 'hochzeit', 'extensions' as $$
declare u uuid := _uid(); v_id text := nullif(p_id,''); v_cfg jsonb; v_tok text; v_max int; v_lang text;
begin
  if jsonb_typeof(p_config) <> 'object' or length(p_config::text) > 150000 then raise exception 'invalid config'; end if;
  if p_notify is not null and p_notify <> '' and p_notify !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'invalid email'; end if;
  v_max := least(greatest(coalesce((p_config->'rsvp'->>'maxPersons')::int, 6), 1), 20);
  v_lang := case when p_config->>'defaultLang' = 'tr' then 'tr' else 'de' end;
  if v_id is null then
    if (select count(*) from weddings where owner = u and not archived) >= 20 then raise exception 'limit'; end if;
    v_id := 'k-' || encode(gen_random_bytes(6), 'hex');
    v_cfg := (p_config - 'guests' - 'backend') || jsonb_build_object('id', v_id, 'demo', false);
    insert into weddings(id, config, owner, notify_email) values (v_id, v_cfg, u, nullif(p_notify,''));
    v_tok := encode(gen_random_bytes(10), 'hex');
    insert into guests(token, wedding_id, name, max, lang, active, open) values (v_tok, v_id, '', v_max, v_lang, true, true);
  else
    if not exists (select 1 from weddings where id = v_id and owner = u and not archived) then raise exception 'not found'; end if;
    v_cfg := (p_config - 'guests' - 'backend') || jsonb_build_object('id', v_id, 'demo', false);
    update weddings set config = v_cfg, notify_email = nullif(p_notify,''), updated_at = now() where id = v_id;
    update guests set max = v_max, lang = v_lang where wedding_id = v_id and open;
    select token into v_tok from guests where wedding_id = v_id and open and active limit 1;
  end if;
  return jsonb_build_object('id', v_id, 'token', v_tok);
end $$;

create or replace function hochzeit.my_rsvps(p_id text) returns jsonb
language plpgsql stable security definer set search_path to 'hochzeit', 'extensions' as $$
declare u uuid := _uid();
begin
  if not exists (select 1 from weddings where id = p_id and owner = u) then raise exception 'not found'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'attending', r.attending, 'persons', r.persons,
      'message', r.message, 'lang', r.lang, 'created_at', r.created_at, 'updated_at', r.updated_at) order by r.updated_at desc)
    from open_rsvps r join guests g using(token) where g.wedding_id = p_id and not r.hidden), '[]'::jsonb);
end $$;

create or replace function hochzeit.hide_my_rsvp(p_rid uuid) returns boolean
language plpgsql security definer set search_path to 'hochzeit', 'extensions' as $$
declare u uuid := _uid();
begin
  update open_rsvps r set hidden = true from guests g, weddings w
  where r.id = p_rid and g.token = r.token and w.id = g.wedding_id and w.owner = u;
  return found;
end $$;

create or replace function hochzeit.archive_my_card(p_id text) returns boolean
language plpgsql security definer set search_path to 'hochzeit', 'extensions' as $$
declare u uuid := _uid();
begin
  update weddings set archived = true, updated_at = now() where id = p_id and owner = u;
  if not found then raise exception 'not found'; end if;
  update guests set active = false where wedding_id = p_id;
  return true;
end $$;

create or replace function hochzeit.admin_list_weddings(p_key text) returns jsonb
language plpgsql stable security definer set search_path to 'hochzeit', 'extensions' as $$
begin
  if not _is_admin(p_key) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(x order by x->>'date') from (
    select jsonb_build_object('id', w.id, 'couple', w.config->'couple', 'date', w.config->>'date',
      'guests', (select count(*) from guests g where g.wedding_id = w.id and g.active),
      'opened', (select count(*) from guests g where g.wedding_id = w.id and g.active and g.opened_at is not null),
      'yes', (select count(*) from rsvps r join guests g using(token) where g.wedding_id = w.id and g.active and r.attending),
      'no', (select count(*) from rsvps r join guests g using(token) where g.wedding_id = w.id and g.active and not r.attending),
      'persons', (select coalesce(sum(jsonb_array_length(r.persons)),0) from rsvps r join guests g using(token) where g.wedding_id = w.id and g.active and r.attending)) x
    from weddings w where w.owner is null) s), '[]'::jsonb);
end $$;

create or replace function hochzeit._notify_rsvp() returns trigger
language plpgsql security definer set search_path to 'hochzeit', 'extensions' as $$
declare v_wid text; v_secret text; v_kind text := case when tg_table_name = 'open_rsvps' then 'open' else 'personal' end;
begin
  if tg_op = 'UPDATE' and old.attending is not distinct from new.attending and old.persons is not distinct from new.persons
     and old.message is not distinct from new.message then return new; end if;
  select g.wedding_id into v_wid from guests g join weddings w on w.id = g.wedding_id
   where g.token = new.token and (w.owner is not null or w.notify_email is not null);
  if v_wid is null then return new; end if;
  select value into v_secret from app_secrets where name = 'hook';
  perform net.http_post(
    url := 'https://ikjcmqlafpynogzirndz.supabase.co/functions/v1/rsvp-mail',
    body := jsonb_build_object('kind', v_kind, 'ref', case when v_kind = 'open' then (to_jsonb(new)->>'id') else new.token end, 'op', tg_op),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-hook-secret', v_secret));
  return new;
exception when others then
  return new;
end $$;

create or replace trigger open_rsvps_notify after insert or update on hochzeit.open_rsvps for each row execute function hochzeit._notify_rsvp();
create or replace trigger rsvps_notify after insert or update on hochzeit.rsvps for each row execute function hochzeit._notify_rsvp();

grant execute on function hochzeit.my_cards(), hochzeit.my_card(text), hochzeit.save_my_card(text, jsonb, text),
  hochzeit.my_rsvps(text), hochzeit.hide_my_rsvp(uuid), hochzeit.archive_my_card(text) to authenticated;
grant execute on function hochzeit.submit_open_rsvp(text, jsonb), hochzeit.get_invitation(text) to anon, authenticated;
alter function hochzeit._uid() set search_path to 'hochzeit', 'extensions';
