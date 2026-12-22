-- Push notifications for shared groups and Family hisabs (app 1.4.0).
--
-- Supabase stays the source of truth; Firebase Cloud Messaging only carries
-- the notification to the phone.
--
--   sync_events / family_sync_events ──trigger──► push_events (queue)
--   pg_cron (10 s) ─► push_kick() ─pg_net─► Edge Function `send-push`
--   send-push ─► push_claim() ─► FCM HTTP v1 ─► push_report()
--
-- * Recipients are worked out here, at send time: active people of that
--   group / Family hisab who have an account, except the person who made
--   the change. Nothing the app sends decides who receives.
-- * One client op_id is one notification (a server change without op_id is
--   one per feed event). Changes of one group / Family hisab that arrive
--   together are sent as one ("5 new changes").
-- * Queuing never fails or slows the user's save: the trigger only inserts
--   one row and swallows its own errors.
-- * Account-deletion clean-up notifies nobody (transaction-local flag).
-- * Clients cannot read the queue or anyone else's token: RLS without
--   policies and no grants; tokens are written only through the functions
--   below.

-- ------------------------------------------------------------- devices

alter table public.user_devices
  add column fcm_token text check (char_length(fcm_token) between 20 and 4096),
  add column language text not null default 'en' check (language in ('en', 'gu')),
  add column hide_amounts boolean not null default true,
  add column push_enabled boolean not null default true,
  add column token_updated_at timestamptz;

-- A token belongs to one phone and so to one account.
create unique index user_devices_fcm_token_idx on public.user_devices (fcm_token)
  where fcm_token is not null;

-- Apps up to 1.3.x upsert their own row directly; they keep exactly that.
-- The push columns are written only through register_push_device.
revoke insert, update on public.user_devices from authenticated;
grant insert (id, user_id, platform, app_version, last_seen_at) on public.user_devices to authenticated;
grant update (id, user_id, platform, app_version, last_seen_at) on public.user_devices to authenticated;

-- Registers this phone for the signed-in account (sign-in, app start). The
-- phone's row moves to this account if another account used it before, so
-- signing in with a different account on the same phone works.
create or replace function public.register_device(p_device_id uuid, p_platform text, p_app_version text)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  if p_device_id is null then
    raise exception 'invalid_data' using errcode = '22023';
  end if;
  insert into public.user_devices (id, user_id, platform, app_version, last_seen_at)
  values (p_device_id, v_uid, coalesce(p_platform, 'android'), left(p_app_version, 40), now())
  on conflict (id) do update set
    user_id = v_uid, platform = excluded.platform, app_version = excluded.app_version,
    last_seen_at = now();
end;
$$;

-- Stores this phone's push token and notification preferences for the
-- signed-in account. A token that another row (another account or an old
-- install) still holds is taken from it: the phone now belongs here.
-- p_token null clears it (notifications turned off, Firebase unavailable).
create or replace function public.register_push_device(
  p_device_id uuid, p_token text, p_language text, p_hide_amounts boolean,
  p_enabled boolean, p_app_version text
) returns void language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  v_token text := nullif(trim(p_token), '');
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  if p_device_id is null or (v_token is not null and char_length(v_token) not between 20 and 4096) then
    raise exception 'invalid_data' using errcode = '22023';
  end if;
  if v_token is not null then
    update public.user_devices set fcm_token = null, token_updated_at = now()
      where fcm_token = v_token and id <> p_device_id;
  end if;
  insert into public.user_devices (id, user_id, platform, app_version, last_seen_at, fcm_token, language,
                                   hide_amounts, push_enabled, token_updated_at)
  values (p_device_id, v_uid, 'android', left(p_app_version, 40), now(), v_token,
          case when p_language = 'gu' then 'gu' else 'en' end,
          coalesce(p_hide_amounts, true), coalesce(p_enabled, true), now())
  on conflict (id) do update set
    user_id = v_uid, app_version = coalesce(excluded.app_version, public.user_devices.app_version),
    last_seen_at = now(), fcm_token = excluded.fcm_token, language = excluded.language,
    hide_amounts = excluded.hide_amounts, push_enabled = excluded.push_enabled,
    token_updated_at = now();
end;
$$;

-- Sign-out: this phone gets nothing more for the account.
create or replace function public.unregister_push_device(p_device_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  update public.user_devices set fcm_token = null, token_updated_at = now()
    where id = p_device_id and user_id = auth.uid();
end;
$$;

-- --------------------------------------------------------------- queue

-- One row per change worth a notification. Only a reference to the feed
-- event is kept (no amounts or names): the text is built at send time.
create table public.push_events (
  id bigserial primary key,
  scope text not null check (scope in ('group', 'family')),
  scope_id uuid not null,
  feed_seq bigint not null,
  actor_id uuid,
  -- op_id of the client operation, or 'seq:<n>' for a server change.
  dedupe_key text not null,
  kind text not null,
  created_at timestamptz not null default now(),
  batch_id bigint,
  unique (scope, dedupe_key)
);
create index push_events_unbatched_idx on public.push_events (scope, scope_id) where batch_id is null;
create index push_events_batch_idx on public.push_events (batch_id) where batch_id is not null;
create index push_events_created_idx on public.push_events (created_at);

create sequence public.push_batch_seq;

-- One row per phone that should get a batch.
create table public.push_deliveries (
  id bigserial primary key,
  batch_id bigint not null,
  scope text not null,
  scope_id uuid not null,
  device_id uuid not null,
  user_id uuid not null,
  -- pending → sending → sent | pending (retry) | failed | dropped
  -- (no longer allowed) | unknown (lost mid-send; never sent again).
  status text not null default 'pending'
    check (status in ('pending', 'sending', 'sent', 'failed', 'dropped', 'unknown')),
  attempts integer not null default 0,
  next_attempt_at timestamptz not null default now(),
  claimed_at timestamptz,
  created_at timestamptz not null default now(),
  unique (batch_id, device_id)
);
create index push_deliveries_due_idx on public.push_deliveries (next_attempt_at) where status = 'pending';
create index push_deliveries_sending_idx on public.push_deliveries (claimed_at) where status = 'sending';
create index push_deliveries_created_idx on public.push_deliveries (created_at);

alter table public.push_events enable row level security;
alter table public.push_deliveries enable row level security;
-- No policies: no client role reads or writes the queue.
revoke all on public.push_events, public.push_deliveries from public, anon, authenticated;
revoke all on sequence public.push_events_id_seq, public.push_deliveries_id_seq, public.push_batch_seq
  from public, anon, authenticated;

-- Finding the previous state of an entity (renamed? joined? role?).
create index sync_events_entity_idx on public.sync_events (entity_id, seq);
create index family_sync_events_entity_idx on public.family_sync_events (entity_id, seq);

-- ------------------------------------------------------- what happened

-- The kind of notification for a group feed event, or null for none.
-- p_prev is the entity's previous event payload (null when it is new).
create or replace function public._push_group_kind(
  p_type text, p_op text, p_rev bigint, p_new jsonb, p_prev jsonb
) returns text language sql immutable set search_path = '' as $$
  select case
    when p_type = 'group' then case
      when p_op = 'delete' or p_new ->> 'deleted_at' is not null then 'group_deleted'
      when p_rev <= 1 or p_prev is null then null                       -- created (nobody else yet)
      when p_new ->> 'status' = 'archived' and p_prev ->> 'status' is distinct from 'archived' then 'group_archived'
      when p_new ->> 'name' is distinct from p_prev ->> 'name' then 'group_renamed'
      else null end
    when p_type = 'member' then case
      when p_op = 'delete' then 'member_removed'
      when p_new ->> 'role' = 'owner' and p_rev <= 1 then null         -- the creator
      when p_prev is null then case when p_new ->> 'user_id' is not null then 'member_joined' else 'member_added' end
      when p_prev ->> 'user_id' is null and p_new ->> 'user_id' is not null then 'member_joined'
      else null end
    when p_type = 'expense' then case
      when p_op = 'delete' then 'expense_deleted'
      when p_rev <= 1 then 'expense_added'
      else 'expense_edited' end
    when p_type = 'settlement' then case
      when p_op = 'delete' then 'settlement_deleted'
      when p_rev <= 1 then 'settlement_added'
      else 'settlement_edited' end
    else null                                                           -- attachments: never
  end;
$$;

create or replace function public._push_family_kind(
  p_type text, p_op text, p_rev bigint, p_new jsonb, p_prev jsonb
) returns text language sql immutable set search_path = '' as $$
  select case
    when p_type = 'family' then case
      when p_op = 'delete' or p_new ->> 'deleted_at' is not null then 'family_deleted'
      when p_rev <= 1 or p_prev is null then null
      when p_new ->> 'name' is distinct from p_prev ->> 'name' then 'family_renamed'
      else null end
    when p_type = 'member' then case
      when p_op = 'delete' then 'member_removed'
      when p_new ->> 'role' = 'owner' and p_rev <= 1 then null
      when p_prev is null then case when p_new ->> 'user_id' is not null then 'member_joined' else 'member_added' end
      when p_prev ->> 'user_id' is null and p_new ->> 'user_id' is not null then 'member_joined'
      when p_prev ->> 'role' is distinct from p_new ->> 'role' then 'role_changed'
      else null end
    when p_type = 'entry' then case
      when p_op = 'delete' then 'entry_deleted'
      when p_rev <= 1 then 'entry_added'
      else 'entry_edited' end
    else null
  end;
$$;

create or replace function public._push_enqueue_group() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_prev jsonb;
  v_kind text;
begin
  if coalesce(current_setting('hisabmitra.push_suppressed', true), '') = 'on' then
    return null;
  end if;
  if new.entity_type not in ('group', 'member', 'expense', 'settlement') then
    return null;
  end if;
  select e.payload into v_prev from public.sync_events e
    where e.entity_id = new.entity_id and e.group_id = new.group_id
      and e.entity_type = new.entity_type and e.seq < new.seq
    order by e.seq desc limit 1;
  v_kind := public._push_group_kind(new.entity_type, new.op_type, new.revision, new.payload, v_prev);
  if v_kind is not null then
    insert into public.push_events (scope, scope_id, feed_seq, actor_id, dedupe_key, kind)
    values ('group', new.group_id, new.seq, new.actor_id, coalesce(new.op_id::text, 'seq:' || new.seq), v_kind)
    on conflict (scope, dedupe_key) do nothing;
  end if;
  return null;
exception when others then
  -- Never fail or undo the user's change because of a notification.
  raise warning 'push_enqueue_failed %', sqlstate;
  return null;
end;
$$;

create or replace function public._push_enqueue_family() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_prev jsonb;
  v_kind text;
begin
  if coalesce(current_setting('hisabmitra.push_suppressed', true), '') = 'on' then
    return null;
  end if;
  if new.entity_type not in ('family', 'member', 'entry') then
    return null;
  end if;
  select e.payload into v_prev from public.family_sync_events e
    where e.entity_id = new.entity_id and e.family_id = new.family_id
      and e.entity_type = new.entity_type and e.seq < new.seq
    order by e.seq desc limit 1;
  v_kind := public._push_family_kind(new.entity_type, new.op_type, new.revision, new.payload, v_prev);
  if v_kind is not null then
    insert into public.push_events (scope, scope_id, feed_seq, actor_id, dedupe_key, kind)
    values ('family', new.family_id, new.seq, new.actor_id, coalesce(new.op_id::text, 'seq:' || new.seq), v_kind)
    on conflict (scope, dedupe_key) do nothing;
  end if;
  return null;
exception when others then
  raise warning 'push_enqueue_failed %', sqlstate;
  return null;
end;
$$;

create trigger sync_events_push after insert on public.sync_events
  for each row execute function public._push_enqueue_group();
create trigger family_sync_events_push after insert on public.family_sync_events
  for each row execute function public._push_enqueue_family();

-- ---------------------------------------------------------- recipients

-- People of a group / Family hisab who receive its notifications: active,
-- not removed, with an account. (People added by name have no user_id.)
create or replace function public._push_recipients(p_scope text, p_scope_id uuid)
returns table (user_id uuid) language sql stable security definer set search_path = '' as $$
  select distinct m.user_id from public.group_members m
    where p_scope = 'group' and m.group_id = p_scope_id and m.user_id is not null
      and m.status = 'active' and m.deleted_at is null
  union
  select distinct f.user_id from public.family_members f
    where p_scope = 'family' and f.family_id = p_scope_id and f.user_id is not null
      and f.status = 'active' and f.deleted_at is null;
$$;

-- The actor's name in that group / Family hisab (for "Ramesh added …").
create or replace function public._push_actor_name(p_scope text, p_scope_id uuid, p_actor uuid)
returns text language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select m.display_name from public.group_members m
      where p_scope = 'group' and m.group_id = p_scope_id and m.user_id = p_actor
      order by m.deleted_at nulls first limit 1),
    (select f.name from public.family_members f
      where p_scope = 'family' and f.family_id = p_scope_id and f.user_id = p_actor
      order by f.deleted_at nulls first limit 1));
$$;

-- What the text may show about one event. Amounts, names and notes only
-- leave the database when the recipient turned "hide amounts" off.
create or replace function public._push_event_json(
  p_scope text, p_scope_id uuid, p_seq bigint, p_kind text, p_actor uuid, p_show boolean
) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_p jsonb;
begin
  if p_scope = 'group' then
    select payload into v_p from public.sync_events where seq = p_seq;
  else
    select payload into v_p from public.family_sync_events where seq = p_seq;
  end if;
  v_p := coalesce(v_p, '{}'::jsonb);
  if not p_show then
    return jsonb_build_object('kind', p_kind, 'entry_kind', v_p ->> 'kind', 'role', v_p ->> 'role');
  end if;
  return jsonb_strip_nulls(jsonb_build_object(
    'kind', p_kind,
    'actor_name', public._push_actor_name(p_scope, p_scope_id, p_actor),
    'entry_kind', v_p ->> 'kind',
    'role', v_p ->> 'role',
    'amount_paise', (v_p ->> 'amount_paise')::bigint,
    'description', v_p ->> 'description',
    'note', v_p ->> 'note',
    'category_name', v_p ->> 'category_name',
    'category_name_gu', v_p ->> 'category_name_gu',
    'name', coalesce(v_p ->> 'display_name', v_p ->> 'name')));
end;
$$;

-- ---------------------------------------------------- sending (service)

-- Called by the `send-push` Edge Function (service role only):
--  1. a delivery left in `sending` for 2 minutes is marked `unknown` and
--     never sent again (it may have reached the phone); changes waiting
--     over an hour (the sender was down) expire unsent;
--  2. each group / Family hisab whose new changes have been quiet for
--     p_quiet_seconds (or waited 60 s) becomes one batch, with one
--     delivery per recipient phone — recipients decided now;
--  3. up to p_limit due deliveries are claimed (`sending`) and returned
--     with the token, language and what the text may show.
-- Calls are serialised, so no delivery is ever claimed twice.
create or replace function public.push_claim(p_limit integer default 100, p_quiet_seconds integer default 5)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_scope record;
  v_batch bigint;
  v_out jsonb := '[]'::jsonb;
  v_d record;
begin
  perform pg_advisory_xact_lock(hashtext('hisabmitra.push_claim'));

  update public.push_deliveries set status = 'unknown'
    where status = 'sending' and claimed_at < now() - interval '2 minutes';

  -- Changes nobody sent within an hour (the sender was down) are old news:
  -- batch 0 means "expired, never sent".
  update public.push_events set batch_id = 0
    where batch_id is null and created_at < now() - interval '1 hour';

  for v_scope in
    select e.scope, e.scope_id from public.push_events e
    where e.batch_id is null
    group by e.scope, e.scope_id
    having max(e.created_at) <= now() - make_interval(secs => greatest(p_quiet_seconds, 0))
        or min(e.created_at) <= now() - interval '60 seconds'
  loop
    v_batch := nextval('public.push_batch_seq');
    update public.push_events set batch_id = v_batch
      where scope = v_scope.scope and scope_id = v_scope.scope_id and batch_id is null;
    insert into public.push_deliveries (batch_id, scope, scope_id, device_id, user_id)
    select v_batch, v_scope.scope, v_scope.scope_id, d.id, d.user_id
    from public._push_recipients(v_scope.scope, v_scope.scope_id) r
    join public.user_devices d on d.user_id = r.user_id
    where d.fcm_token is not null and d.push_enabled
      -- Only changes made by someone else; the actor's phones stay quiet.
      and exists (select 1 from public.push_events e
                  where e.batch_id = v_batch and e.actor_id is distinct from r.user_id)
    on conflict (batch_id, device_id) do nothing;
  end loop;

  for v_d in
    with due as (
      select id from public.push_deliveries
      where status = 'pending' and next_attempt_at <= now()
      order by id limit greatest(p_limit, 1)
      for update skip locked
    )
    update public.push_deliveries p set status = 'sending', claimed_at = now(), attempts = p.attempts + 1
    from due where p.id = due.id
    returning p.*
  loop
    -- Still allowed? The phone may have moved, signed out or turned updates
    -- off; the person may have been removed since the batch was made.
    if not exists (select 1 from public.user_devices d
                   where d.id = v_d.device_id and d.user_id = v_d.user_id
                     and d.fcm_token is not null and d.push_enabled)
       or not exists (select 1 from public._push_recipients(v_d.scope, v_d.scope_id) r
                      where r.user_id = v_d.user_id) then
      update public.push_deliveries set status = 'dropped' where id = v_d.id;
      continue;
    end if;
    v_out := v_out || (
      select jsonb_build_object(
        'id', v_d.id,
        'token', d.fcm_token,
        'language', d.language,
        'hide_amounts', d.hide_amounts,
        'scope', v_d.scope,
        'scope_id', v_d.scope_id,
        'title', case v_d.scope
                   when 'group' then (select g.name from public.groups g where g.id = v_d.scope_id)
                   else (select f.name from public.family_hisabs f where f.id = v_d.scope_id) end,
        'events', coalesce((
          select jsonb_agg(public._push_event_json(e.scope, e.scope_id, e.feed_seq, e.kind, e.actor_id,
                                                   not d.hide_amounts) order by e.feed_seq)
          from public.push_events e
          where e.batch_id = v_d.batch_id and e.actor_id is distinct from v_d.user_id), '[]'::jsonb))
      from public.user_devices d where d.id = v_d.device_id);
  end loop;

  -- Housekeeping: a week of history is plenty.
  delete from public.push_deliveries where created_at < now() - interval '7 days' and status <> 'sending';
  delete from public.push_events where created_at < now() - interval '7 days' and batch_id is not null;

  return v_out;
end;
$$;

-- Results from the Edge Function: [{id, token, outcome, retry_after}] with
-- outcome sent | retry | unregistered | failed | unknown. Only deliveries
-- still `sending` change. A token FCM no longer knows is removed.
create or replace function public.push_report(p_results jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare
  r jsonb;
  v_d public.push_deliveries%rowtype;
  v_outcome text;
  v_wait integer;
begin
  for r in select * from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) loop
    select * into v_d from public.push_deliveries
      where id = (r ->> 'id')::bigint and status = 'sending' for update;
    if not found then
      continue;
    end if;
    v_outcome := r ->> 'outcome';
    if v_outcome = 'sent' then
      update public.push_deliveries set status = 'sent' where id = v_d.id;
    elsif v_outcome = 'retry' and v_d.attempts < 5 then
      -- 30 s, 2 min, 8 min, 32 min (or what FCM asked for, up to an hour).
      v_wait := least(greatest(coalesce((r ->> 'retry_after')::integer, 0),
                               30 * power(4, v_d.attempts - 1)::integer), 3600);
      update public.push_deliveries
        set status = 'pending', next_attempt_at = now() + make_interval(secs => v_wait)
        where id = v_d.id;
    elsif v_outcome = 'unregistered' then
      update public.push_deliveries set status = 'failed' where id = v_d.id;
      update public.user_devices set fcm_token = null, token_updated_at = now()
        where id = v_d.device_id and fcm_token = r ->> 'token';
    elsif v_outcome = 'unknown' then
      update public.push_deliveries set status = 'unknown' where id = v_d.id;
    else
      update public.push_deliveries set status = 'failed' where id = v_d.id;
    end if;
  end loop;
end;
$$;

-- Wakes the Edge Function when there is work. Run by pg_cron every 10 s;
-- the function's URL and shared secret live in Supabase Vault
-- (`push_function_url`, `push_function_secret`). pg_net sends the request
-- after this transaction, so nothing here waits for the network.
create or replace function public.push_kick()
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_url text;
  v_secret text;
begin
  if not exists (select 1 from public.push_events where batch_id is null
                 and created_at <= now() - interval '5 seconds')
     and not exists (select 1 from public.push_deliveries where status = 'pending'
                     and next_attempt_at <= now()) then
    return;
  end if;
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'push_function_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'push_function_secret';
  if v_url is null or v_secret is null then
    return;
  end if;
  perform net.http_post(
    url := v_url,
    body := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', v_secret),
    timeout_milliseconds := 30000);
end;
$$;

-- ------------------------------------------- account deletion stays quiet

-- As in 20261123000200_family_sharing.sql, plus the flag that tells the
-- push triggers this transaction is clean-up, not someone's change.
create or replace function public.prepare_account_deletion()
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  v_group record;
  v_family record;
  v_person record;
  v_next uuid;
  v_next_member uuid;
  v_rev bigint;
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  perform set_config('hisabmitra.push_suppressed', 'on', true);
  for v_group in select id from public.groups where owner_id = v_uid and deleted_at is null loop
    select m.user_id into v_next from public.group_members m
      where m.group_id = v_group.id and m.user_id is not null and m.user_id <> v_uid
        and m.status = 'active' and m.deleted_at is null
      order by (m.role = 'admin') desc, m.joined_at
      limit 1;
    if v_next is null then
      update public.groups set deleted_at = now(), revision = revision + 1, updated_at = now()
        where id = v_group.id;
    else
      update public.groups set owner_id = v_next, revision = revision + 1, updated_at = now()
        where id = v_group.id;
      update public.group_members set role = 'owner', revision = revision + 1, updated_at = now()
        where group_id = v_group.id and user_id = v_next;
    end if;
  end loop;
  update public.group_members set user_id = null, role = 'member', revision = revision + 1, updated_at = now()
    where user_id = v_uid;
  update public.group_invitations set status = 'cancelled' where created_by = v_uid and status = 'pending';

  for v_family in select id from public.family_hisabs where owner_id = v_uid and deleted_at is null loop
    v_next_member := null;
    select m.id into v_next_member from public.family_members m
      where m.family_id = v_family.id and m.user_id is not null and m.user_id <> v_uid
        and m.status = 'active' and m.deleted_at is null
      order by (m.role = 'admin') desc, m.created_at
      limit 1;
    if v_next_member is null then
      update public.family_hisabs set deleted_at = now(), revision = revision + 1, updated_at = now()
        where id = v_family.id returning revision into v_rev;
      perform public._family_emit(v_family.id, 'family', v_family.id, 'delete', v_rev,
                                  public._family_json(v_family.id), null);
    else
      update public.family_hisabs
        set owner_id = (select user_id from public.family_members where id = v_next_member),
            revision = revision + 1, updated_at = now()
        where id = v_family.id returning revision into v_rev;
      perform public._family_emit(v_family.id, 'family', v_family.id, 'upsert', v_rev,
                                  public._family_json(v_family.id), null);
      update public.family_members set role = 'owner', revision = revision + 1, updated_at = now()
        where id = v_next_member returning revision into v_rev;
      perform public._family_emit(v_family.id, 'member', v_next_member, 'upsert', v_rev,
                                  public._family_member_json(v_next_member), null);
    end if;
  end loop;
  for v_person in select id, family_id from public.family_members where user_id = v_uid loop
    update public.family_members set user_id = null, role = 'member', revision = revision + 1, updated_at = now()
      where id = v_person.id returning revision into v_rev;
    perform public._family_emit(v_person.family_id, 'member', v_person.id, 'upsert', v_rev,
                                public._family_member_json(v_person.id), null);
  end loop;
  update public.family_invitations set status = 'cancelled' where created_by = v_uid and status = 'pending';

  delete from public.user_devices where user_id = v_uid;
  delete from public.user_profiles where id = v_uid;
end;
$$;

-- ------------------------------------------------------------------ access

revoke execute on function
  public.register_device(uuid, text, text),
  public.register_push_device(uuid, text, text, boolean, boolean, text),
  public.unregister_push_device(uuid),
  public._push_group_kind(text, text, bigint, jsonb, jsonb),
  public._push_family_kind(text, text, bigint, jsonb, jsonb),
  public._push_enqueue_group(), public._push_enqueue_family(),
  public._push_recipients(text, uuid), public._push_actor_name(text, uuid, uuid),
  public._push_event_json(text, uuid, bigint, text, uuid, boolean),
  public.push_claim(integer, integer), public.push_report(jsonb), public.push_kick(),
  public.prepare_account_deletion()
  from public, anon, authenticated;
grant execute on function
  public.register_device(uuid, text, text),
  public.register_push_device(uuid, text, text, boolean, boolean, text),
  public.unregister_push_device(uuid),
  public.prepare_account_deletion()
  to authenticated;
-- Only the Edge Function (service role key, server-side secret) sends.
grant execute on function public.push_claim(integer, integer), public.push_report(jsonb) to service_role;

-- ---------------------------------------------------------- the schedule

-- On Supabase (pg_cron and pg_net available) wake the sender every 10 s.
-- Plain PostgreSQL (the test harness) has neither and skips this.
do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron')
     and exists (select 1 from pg_available_extensions where name = 'pg_net') then
    create extension if not exists pg_net with schema extensions;
    create extension if not exists pg_cron with schema pg_catalog;
    perform cron.schedule('hisabmitra-push', '10 seconds', 'select public.push_kick()');
  end if;
end $$;
