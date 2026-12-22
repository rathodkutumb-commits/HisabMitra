-- Executable tests for push notifications (app 1.4.0): who receives, what
-- never notifies, one notification per change, tokens and the queue.
-- Run with: tool/run_supabase_tests.sh (after the other tests). Every check
-- raises on failure.
\set ON_ERROR_STOP 1
set client_min_messages = notice;

create or replace function pg_temp.as_user(p_uid text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_uid, ''), false);
end $$;

create or replace function pg_temp.ok(p_cond boolean, p_msg text) returns void language plpgsql as $$
begin
  if p_cond is distinct from true then raise exception 'ASSERTION FAILED: %', p_msg; end if;
  raise notice 'ok - %', p_msg;
end $$;

create or replace function pg_temp.fails(p_sql text, p_expected text, p_msg text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if position(p_expected in sqlerrm) > 0 then
      raise notice 'ok - % (got: %)', p_msg, sqlerrm;
      return;
    end if;
    raise exception 'ASSERTION FAILED: % (expected "%", got "%")', p_msg, p_expected, sqlerrm;
  end;
  raise exception 'ASSERTION FAILED: % (no error raised)', p_msg;
end $$;

create or replace function pg_temp.gop(
  p_op text, p_group text, p_type text, p_entity text, p_kind text, p_base int, p_payload jsonb
) returns jsonb language sql as $$
  select public.apply_group_op(jsonb_build_object(
    'op_id', p_op, 'group_id', p_group, 'entity_type', p_type, 'entity_id', p_entity,
    'op_type', p_kind, 'base_revision', p_base, 'payload', p_payload))
$$;

create or replace function pg_temp.fop(
  p_op text, p_family text, p_type text, p_entity text, p_kind text, p_base int, p_payload jsonb
) returns jsonb language sql as $$
  select public.apply_family_op(jsonb_build_object(
    'op_id', p_op, 'family_id', p_family, 'entity_type', p_type, 'entity_id', p_entity,
    'op_type', p_kind, 'base_revision', p_base, 'payload', p_payload))
$$;

-- An expense paid by one member, all of it his share.
create or replace function pg_temp.expense(p_op text, p_group text, p_id text, p_paise bigint,
                                           p_payer text, p_base int default 0, p_text text default 'Dinner')
returns jsonb language sql as $$
  select pg_temp.gop(p_op, p_group, 'expense', p_id, 'upsert', p_base, jsonb_build_object(
    'description', p_text, 'category_key', 'food', 'amount_paise', p_paise,
    'paid_by_member_id', p_payer, 'expense_date', '2026-12-20', 'split_method', 'equal',
    'splits', jsonb_build_array(jsonb_build_object(
      'id', gen_random_uuid(), 'member_id', p_payer, 'share_paise', p_paise))))
$$;

create or replace function pg_temp.device(p_id text, p_token text, p_lang text default 'en',
                                          p_hide boolean default true, p_on boolean default true)
returns void language sql as $$
  select public.register_push_device(p_id::uuid, p_token, p_lang, p_hide, p_on, '1.4.0+12')
$$;

-- Push events of one group / Family hisab not yet batched.
create or replace function pg_temp.queued(p_scope_id text) returns bigint language sql as $$
  select count(*) from public.push_events where scope_id = p_scope_id::uuid and batch_id is null
$$;

grant execute on all functions in schema pg_temp to authenticated, anon, service_role;

-- People ----------------------------------------------------------------------
\set P1 '''a7000000-0000-0000-0000-000000000001'''
\set P2 '''a7000000-0000-0000-0000-000000000002'''
\set P3 '''a7000000-0000-0000-0000-000000000003'''
\set P4 '''a7000000-0000-0000-0000-000000000004'''
\set P5 '''a7000000-0000-0000-0000-000000000005'''
\set P6 '''a7000000-0000-0000-0000-000000000006'''
\set P7 '''a7000000-0000-0000-0000-000000000007'''
\set P8 '''a7000000-0000-0000-0000-000000000008'''
-- Phones
\set D1 '''d7000000-0000-0000-0000-000000000001'''
\set D1B '''d7000000-0000-0000-0000-00000000001b'''
\set D2 '''d7000000-0000-0000-0000-000000000002'''
\set D3 '''d7000000-0000-0000-0000-000000000003'''
\set D4 '''d7000000-0000-0000-0000-000000000004'''
\set D5 '''d7000000-0000-0000-0000-000000000005'''
\set D6 '''d7000000-0000-0000-0000-000000000006'''
\set DS '''d7000000-0000-0000-0000-0000000000ff'''
\set DN '''d7000000-0000-0000-0000-0000000000fe'''
-- Groups, members, Family hisab
\set G1 '''71000000-0000-0000-0000-000000000001'''
\set G2 '''71000000-0000-0000-0000-000000000002'''
\set M1 '''72000000-0000-0000-0000-000000000001'''
\set M5 '''72000000-0000-0000-0000-000000000005'''
\set MN '''72000000-0000-0000-0000-0000000000aa'''
\set F1 '''73000000-0000-0000-0000-000000000001'''
\set FM1 '''74000000-0000-0000-0000-000000000001'''
\set FN '''74000000-0000-0000-0000-0000000000aa'''

insert into auth.users (id) values
  (:P1), (:P2), (:P3), (:P4), (:P5), (:P6), (:P7), (:P8)
on conflict do nothing;

set role authenticated;

-- 1. Phones register their tokens -------------------------------------------------
select pg_temp.as_user(:P1);
select pg_temp.device(:D1, 'token-p1-aaaaaaaaaaaaaaaaaaaa', 'en', false);   -- shows amounts
select pg_temp.device(:D1B, 'token-p1-second-phone-bbbbbbbbb', 'en', false); -- P1's other phone
select pg_temp.as_user(:P2);
select pg_temp.device(:D2, 'token-p2-aaaaaaaaaaaaaaaaaaaa', 'gu', true);    -- hides amounts
select pg_temp.as_user(:P3);
select pg_temp.device(:D3, 'token-p3-aaaaaaaaaaaaaaaaaaaa');
select pg_temp.as_user(:P4);
select pg_temp.device(:D4, 'token-p4-aaaaaaaaaaaaaaaaaaaa');
select pg_temp.as_user(:P5);
select pg_temp.device(:D5, 'token-p5-aaaaaaaaaaaaaaaaaaaa');
select pg_temp.as_user(:P6);
select pg_temp.device(:D6, 'token-p6-aaaaaaaaaaaaaaaaaaaa');

-- 2. Nobody reads someone else's token or the queue -----------------------------------
select pg_temp.as_user(:P2);
select pg_temp.ok((select count(*) from public.user_devices) = 1, 'a user sees only their own phone');
select pg_temp.ok((select count(*) from public.user_devices where fcm_token like 'token-p1%') = 0,
  'a user cannot read another user''s token');
select pg_temp.fails('select count(*) from public.push_events', 'permission denied', 'users cannot read the queue');
select pg_temp.fails('select count(*) from public.push_deliveries', 'permission denied',
  'users cannot read deliveries');
select pg_temp.fails('select public.push_claim()', 'permission denied', 'users cannot run the sender');
select pg_temp.fails('select public.push_report(''[]'')', 'permission denied', 'users cannot report sends');
select pg_temp.fails(format('update public.user_devices set fcm_token = %L where id = %L',
  'token-p1-aaaaaaaaaaaaaaaaaaaa', :D2), 'permission denied', 'tokens are not written directly');
update public.user_devices set user_id = :P2 where id = :D1;  -- invisible row: updates nothing
reset role;
select pg_temp.ok((select user_id = :P1 from public.user_devices where id = :D1),
  'a direct update never reaches another user''s phone');
set role anon;
select pg_temp.fails('select public.register_push_device(gen_random_uuid(), ''x'', ''en'', true, true, ''1'')',
  'permission denied', 'anonymous requests cannot register a token');
select pg_temp.fails('select public.push_claim()', 'permission denied', 'anonymous requests cannot run the sender');
set role authenticated;

-- 3. Group G1: P1 owner, P2 and P4 join by code, a person by name only ----------------
select pg_temp.as_user(:P1);
select pg_temp.ok(pg_temp.gop('e7000000-0000-0000-0000-000000000001', :G1, 'group', :G1, 'upsert', 0,
  jsonb_build_object('name', 'Goa trip', 'group_type', 'trip', 'owner_member_id', :M1,
                     'owner_display_name', 'Ramesh')) ->> 'status' = 'applied', 'P1 creates Goa trip');
reset role;
select pg_temp.ok(pg_temp.queued(:G1) = 0, 'creating a group notifies nobody');
set role authenticated;
create temp table g1_inv as
  select public.create_group_invitation(:G1) ->> 'code' as c2, public.create_group_invitation(:G1) ->> 'code' as c4;
grant select on g1_inv to authenticated;
select pg_temp.as_user(:P2);
select public.accept_invitation((select c2 from g1_inv), 'Sita');
select pg_temp.as_user(:P4);
create temp table p4_join as select public.accept_invitation((select c4 from g1_inv), 'Kiran') as r;
grant select on p4_join to authenticated;
select pg_temp.as_user(:P1);
select pg_temp.ok(pg_temp.gop('e7000000-0000-0000-0000-000000000002', :G1, 'member', :MN, 'upsert', 0,
  '{"display_name": "Dada", "sort_order": 5}') ->> 'status' = 'applied', 'P1 adds Dada by name');
-- P5's own group G2.
select pg_temp.as_user(:P5);
select pg_temp.gop('e7000000-0000-0000-0000-000000000003', :G2, 'group', :G2, 'upsert', 0,
  jsonb_build_object('name', 'Office lunch', 'group_type', 'friends', 'owner_member_id', :M5,
                     'owner_display_name', 'Vikram'));

reset role;
select pg_temp.ok((select array_agg(kind order by id) = array['member_joined', 'member_joined', 'member_added']
                   from public.push_events where scope_id = :G1),
  'two joins and an add are queued (server joins have no op_id)');
select pg_temp.ok((select count(*) from public.push_events where scope_id = :G1 and dedupe_key like 'seq:%') = 2,
  'a change without op_id is keyed by its feed event');

-- 4. Who receives: everyone in G1 with an account and a phone, except the actor -------
set role service_role;
create temp table c1 as select public.push_claim(100, 0) as items;
reset role;
select pg_temp.ok((select count(*) from public.push_deliveries where scope_id = :G1 and user_id = :P2) = 1
  and (select count(*) from public.push_deliveries where scope_id = :G1 and user_id = :P1) = 2,
  'P2 hears of P4 joining; P1 (both phones) hears of P2 and P4');
select pg_temp.ok((select count(*) from public.push_deliveries where scope_id = :G1 and user_id = :P4) = 1,
  'P4 hears of P1 adding Dada (P4 is still a member)');
-- P4's own join is not news to P4.
select pg_temp.ok((select jsonb_array_length(i -> 'events') = 2
                     and i -> 'events' -> 0 ->> 'kind' = 'member_joined' and i -> 'events' -> 1 ->> 'kind' = 'member_added'
                   from c1, jsonb_array_elements(items) i where (i ->> 'token') like 'token-p4%'),
  'a person''s own change is not in their notification');
select pg_temp.ok((select count(*) from public.push_deliveries
                   where scope_id = :G1 and user_id in (:P3, :P5, :P6)) = 0,
  'outsiders and people of other groups receive nothing');

set role service_role;
select public.push_report((select jsonb_agg(jsonb_build_object('id', i -> 'id', 'outcome', 'sent'))
                           from c1, jsonb_array_elements(items) i));
reset role;

-- 5. P1 removes P4; P1 adds an expense -----------------------------------------------
set role authenticated;
select pg_temp.as_user(:P1);
select pg_temp.ok(pg_temp.gop('e7000000-0000-0000-0000-000000000004', :G1, 'member',
  (select r ->> 'member_id' from p4_join), 'delete',
  (select revision::int from public.group_members where id = (select (r ->> 'member_id')::uuid from p4_join)),
  '{}') ->> 'status' = 'applied', 'P1 removes P4');
select pg_temp.ok(pg_temp.expense('e7000000-0000-0000-0000-000000000005', :G1,
  '75000000-0000-0000-0000-000000000001', 50000, :M1) ->> 'status' = 'applied', 'P1 adds Dinner ₹500');
-- The client retries the same op (lost answer): one notification only.
select pg_temp.ok(pg_temp.expense('e7000000-0000-0000-0000-000000000005', :G1,
  '75000000-0000-0000-0000-000000000001', 50000, :M1) ->> 'status' = 'applied', 'the retry gets the same answer');
reset role;
select pg_temp.ok((select count(*) from public.push_events where scope_id = :G1 and batch_id is null) = 2,
  'a retried op is queued once');

set role service_role;
create temp table c2 as select public.push_claim(100, 0) as items;
reset role;
select pg_temp.ok((select count(*) from public.push_deliveries d
                   where d.scope_id = :G1 and d.status = 'sending' and d.user_id = :P2) = 1,
  'P2 gets the removal and the expense in one notification');
select pg_temp.ok((select count(*) from public.push_deliveries d
                   where d.scope_id = :G1 and d.status = 'sending' and d.user_id in (:P1, :P4)) = 0,
  'the actor (on every phone) and the removed person get nothing');
select pg_temp.ok((select jsonb_array_length(i -> 'events') = 2 from c2, jsonb_array_elements(items) i
                   where (i ->> 'token') like 'token-p2%'), 'both changes are in it');
-- P2 hides amounts: no amounts, names or notes leave the database.
select pg_temp.ok((select i ->> 'language' = 'gu' and (i ->> 'hide_amounts')::boolean
                     and i ->> 'title' = 'Goa trip'
                     and not (i -> 'events' -> 1 ? 'amount_paise') and not (i -> 'events' -> 1 ? 'description')
                     and not (i -> 'events' -> 1 ? 'actor_name') and not (i -> 'events' -> 0 ? 'name')
                   from c2, jsonb_array_elements(items) i where (i ->> 'token') like 'token-p2%'),
  'hidden amounts: only what happened is sent');

set role service_role;
select public.push_report((select jsonb_agg(jsonb_build_object('id', i -> 'id', 'outcome', 'sent'))
                           from c2, jsonb_array_elements(items) i));
create temp table c3 as select public.push_claim(100, 0) as items;
reset role;
select pg_temp.ok((select jsonb_array_length(items) from c3) = 0, 'a sent notification is never sent again');

-- 6. P2 syncs three offline changes: one notification with three events -----------
set role authenticated;
select pg_temp.as_user(:P2);
\set M2 '(select id::text from public.group_members where group_id = ''71000000-0000-0000-0000-000000000001'' and user_id = ''a7000000-0000-0000-0000-000000000002'')'
select pg_temp.expense('e7000000-0000-0000-0000-000000000011', :G1, '75000000-0000-0000-0000-000000000011', 12000, :M2, 0, 'Tea');
select pg_temp.expense('e7000000-0000-0000-0000-000000000012', :G1, '75000000-0000-0000-0000-000000000012', 30000, :M2, 0, 'Taxi');
select pg_temp.expense('e7000000-0000-0000-0000-000000000013', :G1, '75000000-0000-0000-0000-000000000011', 15000, :M2, 1, 'Tea and snacks');
-- A bill upload never notifies (Family hisab bills: register after upload).
reset role;
select pg_temp.ok(pg_temp.queued(:G1) = 3, 'three changes queued');

-- The batch waits while changes keep coming (quiet window).
set role service_role;
select pg_temp.ok(jsonb_array_length(public.push_claim(100, 3600)) = 0, 'nothing is sent while changes keep arriving');
create temp table c4 as select public.push_claim(100, 0) as items;
reset role;
select pg_temp.ok((select count(*) from c4, jsonb_array_elements(items) i) = 2
  and (select bool_and(jsonb_array_length(i -> 'events') = 3) from c4, jsonb_array_elements(items) i),
  'P1''s two phones each get one notification for the three changes');
select pg_temp.ok((select bool_and(i -> 'events' -> 0 ->> 'actor_name' = 'Sita'
                                   and (i -> 'events' -> 0 ->> 'amount_paise')::bigint = 12000
                                   and i -> 'events' -> 0 ->> 'description' = 'Tea'
                                   and i -> 'events' -> 2 ->> 'kind' = 'expense_edited')
                   from c4, jsonb_array_elements(items) i),
  'amounts shown: actor, amount and text are sent');

-- 7. Delivery outcomes -------------------------------------------------------------
set role service_role;
select public.push_report(jsonb_build_array(
  jsonb_build_object('id', (select (i ->> 'id')::bigint from c4, jsonb_array_elements(items) i
                            where (i ->> 'token') like 'token-p1-a%'), 'outcome', 'retry', 'retry_after', 0),
  jsonb_build_object('id', (select (i ->> 'id')::bigint from c4, jsonb_array_elements(items) i
                            where (i ->> 'token') like 'token-p1-s%'), 'outcome', 'unregistered',
                     'token', 'token-p1-second-phone-bbbbbbbbb')));
reset role;
select pg_temp.ok((select status = 'pending' and next_attempt_at > now() from public.push_deliveries d
                   where d.device_id = :D1 and d.status <> 'sent' order by id desc limit 1),
  'a temporary failure is retried later');
select pg_temp.ok((select fcm_token is null from public.user_devices where id = :D1B),
  'a token FCM no longer knows is removed');
update public.push_deliveries set next_attempt_at = now() where device_id = :D1 and status = 'pending';
set role service_role;
create temp table c5 as select public.push_claim(100, 0) as items;
reset role;
select pg_temp.ok((select count(*) from c5, jsonb_array_elements(items) i) = 1
  and (select (i ->> 'token') like 'token-p1-a%' from c5, jsonb_array_elements(items) i),
  'the retry goes only to the phone that failed');
-- Lost mid-send (the function stopped): marked unknown, never sent twice.
update public.push_deliveries set claimed_at = now() - interval '5 minutes' where status = 'sending';
set role service_role;
select pg_temp.ok(jsonb_array_length(public.push_claim(100, 0)) = 0, 'a delivery lost mid-send is not resent');
reset role;
select pg_temp.ok((select count(*) from public.push_deliveries where device_id = :D1 and status = 'unknown') = 1,
  'it is marked unknown');

-- 8. Removed after the batch was made, or updates turned off: dropped ---------------
set role authenticated;
select pg_temp.as_user(:P1);
select pg_temp.expense('e7000000-0000-0000-0000-000000000021', :G1, '75000000-0000-0000-0000-000000000021', 1000, :M1);
reset role;
-- Make the batch, then P2 turns updates off before it is sent.
set role service_role;
select pg_temp.ok((select count(*) from jsonb_array_elements(public.push_claim(100, 0)) i
                   where (i ->> 'token') like 'token-p2%') = 1, 'P2 would get it');
reset role;
update public.push_deliveries set status = 'pending' where status = 'sending' and device_id = :D2;
set role authenticated;
select pg_temp.as_user(:P2);
select pg_temp.device(:D2, 'token-p2-aaaaaaaaaaaaaaaaaaaa', 'gu', true, false);
reset role;
set role service_role;
select pg_temp.ok(jsonb_array_length(public.push_claim(100, 0)) = 0, 'turned off before sending: not sent');
reset role;
select pg_temp.ok((select status = 'dropped' from public.push_deliveries where device_id = :D2 order by id desc limit 1),
  'the delivery is dropped');
set role authenticated;
select pg_temp.as_user(:P2);
select pg_temp.device(:D2, 'token-p2-aaaaaaaaaaaaaaaaaaaa', 'gu', true, true);

-- 9. Group renamed and archived ----------------------------------------------------
select pg_temp.as_user(:P1);
select pg_temp.gop('e7000000-0000-0000-0000-000000000031', :G1, 'group', :G1, 'upsert',
  (select revision::int from public.groups where id = :G1),
  '{"name": "Goa trip 2026", "group_type": "trip", "status": "active"}');
select pg_temp.gop('e7000000-0000-0000-0000-000000000032', :G1, 'group', :G1, 'upsert',
  (select revision::int from public.groups where id = :G1),
  '{"name": "Goa trip 2026", "group_type": "trip", "status": "archived"}');
select pg_temp.gop('e7000000-0000-0000-0000-000000000033', :G1, 'group', :G1, 'upsert',
  (select revision::int from public.groups where id = :G1),
  '{"name": "Goa trip 2026", "group_type": "trip", "status": "archived", "description": "Dec"}');
reset role;
select pg_temp.ok((select array_agg(kind order by id) = array['group_renamed', 'group_archived']
                   from public.push_events where scope_id = :G1 and batch_id is null),
  'renamed and archived notify; other edits do not');

-- 10. Family hisab F1: P1 owner, P6 joins, a person by name -------------------------
set role authenticated;
select pg_temp.as_user(:P1);
select pg_temp.fop('e7000000-0000-0000-0000-000000000041', :F1, 'family', :F1, 'upsert', 0,
  jsonb_build_object('name', 'Ghar', 'owner_member_id', :FM1, 'owner_display_name', 'Ramesh'));
select pg_temp.fop('e7000000-0000-0000-0000-000000000042', :F1, 'member', :FN, 'upsert', 0,
  '{"name": "Ba", "sort_order": 1}');
create temp table f_inv as select public.create_family_invitation(:F1) ->> 'code' as c;
grant select on f_inv to authenticated;
select pg_temp.as_user(:P6);
create temp table p6_join as select public.accept_invitation((select c from f_inv), 'Meena') as r;
grant select on p6_join to authenticated;
select pg_temp.as_user(:P1);
select public.set_family_member_role((select (r ->> 'member_id')::uuid from p6_join), 'admin');
select pg_temp.fop('e7000000-0000-0000-0000-000000000043', :F1, 'entry', '76000000-0000-0000-0000-000000000001',
  'upsert', 0, jsonb_build_object('member_id', :FM1, 'kind', 'expense', 'amount_paise', 50000,
  'entry_date', '2026-12-20', 'category_id', 'food', 'category_name', 'Food', 'category_name_gu', 'ખોરાક',
  'note', 'Dinner'));
reset role;
select pg_temp.ok((select array_agg(kind order by id) = array['member_added', 'member_joined', 'role_changed', 'entry_added']
                   from public.push_events where scope_id = :F1),
  'Family hisab: created quietly; add, join, role and money entry notify');
set role service_role;
create temp table c6 as select public.push_claim(100, 0) as items;
reset role;
select pg_temp.ok((select count(*) from public.push_deliveries where scope_id = :F1 and user_id = :P6) = 1
  and (select count(*) from public.push_deliveries where scope_id = :F1 and user_id = :P1) = 1,
  'Family hisab people receive it (P6: P1''s changes, P1: P6''s join)');
select pg_temp.ok((select count(*) from public.push_deliveries where scope_id = :F1
                   and user_id in (:P2, :P3, :P4, :P5)) = 0,
  'a Family hisab change never reaches group members or outsiders');
select pg_temp.ok((select count(*) from public.push_deliveries where scope_id = :G1 and user_id = :P6) = 0,
  'a group change never reaches a Family hisab member');
select pg_temp.ok((select jsonb_array_length(i -> 'events') = 3
                     and i -> 'events' -> 2 ->> 'entry_kind' = 'expense' and not (i -> 'events' -> 2 ? 'amount_paise')
                   from c6, jsonb_array_elements(items) i where (i ->> 'token') like 'token-p6%'),
  'hidden amounts still say what kind of entry it was');

-- 11. Bills and account deletion never notify ----------------------------------------
insert into storage.objects (bucket_id, name)
values ('family-attachments', '73000000-0000-0000-0000-000000000001/76000000-0000-0000-0000-000000000001/bill.jpg');
set role authenticated;
select pg_temp.as_user(:P1);
select public.register_family_attachment(jsonb_build_object(
  'id', '77000000-0000-0000-0000-000000000001', 'family_id', :F1,
  'entry_id', '76000000-0000-0000-0000-000000000001',
  'storage_path', '73000000-0000-0000-0000-000000000001/76000000-0000-0000-0000-000000000001/bill.jpg',
  'mime_type', 'image/jpeg', 'size_bytes', 1000, 'sha256', repeat('a', 64)));
reset role;
select pg_temp.ok(pg_temp.queued(:F1) = 0, 'a bill upload notifies nobody');
set role authenticated;
select pg_temp.as_user(:P1);
select public.prepare_account_deletion();
reset role;
select pg_temp.ok(pg_temp.queued(:F1) = 0 and pg_temp.queued(:G1) = 0,
  'account-deletion clean-up notifies nobody');
select pg_temp.ok((select count(*) from public.family_sync_events where family_id = :F1
                   and actor_id = :P1 and op_id is null) >= 2,
  '(it did write feed events)');
select pg_temp.ok((select count(*) from public.user_devices where user_id = :P1) = 0,
  'account deletion removes the user''s phones');

-- 12. A token belongs to one account: it moves -------------------------------------
set role authenticated;
select pg_temp.as_user(:P7);
select pg_temp.device(:DS, 'token-shared-phone-aaaaaaaaaaaa');
select pg_temp.as_user(:P8);   -- P8 signs in on the same phone
select pg_temp.device(:DS, 'token-shared-phone-aaaaaaaaaaaa');
reset role;
select pg_temp.ok((select user_id = :P8 from public.user_devices where id = :DS)
  and (select count(*) from public.user_devices where fcm_token = 'token-shared-phone-aaaaaaaaaaaa') = 1,
  'another account signing in on the phone takes its token');
set role authenticated;
select pg_temp.as_user(:P7);   -- the app was reinstalled (new phone id), same token
select pg_temp.device(:DN, 'token-shared-phone-aaaaaaaaaaaa');
reset role;
select pg_temp.ok((select fcm_token is null from public.user_devices where id = :DS)
  and (select user_id = :P7 from public.user_devices where id = :DN),
  'a token is held by one row only');
set role authenticated;
select pg_temp.as_user(:P8);
select public.register_device(:DN, 'android', '1.4.0+12');  -- sign-in profile step on that phone
select pg_temp.as_user(:P7);
select public.unregister_push_device(:DN);                 -- P7 cannot clear what is P8's now
reset role;
select pg_temp.ok((select user_id = :P8 and fcm_token is not null from public.user_devices where id = :DN),
  'register_device moves the phone; others cannot clear its token');
set role authenticated;
-- Apps 1.3.x still upsert their own phone row directly (twice: insert, then
-- update) without touching the push columns.
select pg_temp.as_user(:P7);
insert into public.user_devices (id, user_id, platform, app_version, last_seen_at)
values ('d7000000-0000-0000-0000-0000000000a7', :P7, 'android', '1.3.5+11', now())
on conflict (id) do update set id = excluded.id, user_id = excluded.user_id, platform = excluded.platform,
  app_version = excluded.app_version, last_seen_at = excluded.last_seen_at;
insert into public.user_devices (id, user_id, platform, app_version, last_seen_at)
values ('d7000000-0000-0000-0000-0000000000a7', :P7, 'android', '1.3.5+11', now())
on conflict (id) do update set id = excluded.id, user_id = excluded.user_id, platform = excluded.platform,
  app_version = excluded.app_version, last_seen_at = excluded.last_seen_at;
select pg_temp.ok((select count(*) from public.user_devices where id = 'd7000000-0000-0000-0000-0000000000a7') = 1,
  'apps 1.3.x keep registering their own phone directly');
-- Why sign-in now uses register_device: the 1.3.x direct upsert of a phone
-- row that another account used before is refused by RLS.
select pg_temp.fails(format(
  'insert into public.user_devices (id, user_id, platform, app_version, last_seen_at) '
  'values (%L, %L, ''android'', ''1.3.5+11'', now()) on conflict (id) do update set '
  'user_id = excluded.user_id, app_version = excluded.app_version', :DN, :P7),
  'row-level security', 'a direct upsert cannot take over another account''s phone row');
select pg_temp.as_user(:P8);
select public.unregister_push_device(:DN);                 -- sign-out
reset role;
select pg_temp.ok((select fcm_token is null from public.user_devices where id = :DN),
  'signing out removes the token');

-- 13. Queuing never fails a save ---------------------------------------------------
alter table public.push_events add constraint push_events_break check (kind = 'never') not valid;
set role authenticated;
select pg_temp.as_user(:P2);
select pg_temp.ok(pg_temp.expense('e7000000-0000-0000-0000-000000000051', :G1,
  '75000000-0000-0000-0000-000000000051', 2000, :M2) ->> 'status' = 'applied',
  'a broken queue does not fail the user''s save');
reset role;
select pg_temp.ok((select count(*) from public.group_expenses where id = '75000000-0000-0000-0000-000000000051') = 1,
  'the change is saved');
alter table public.push_events drop constraint push_events_break;

-- 14. The sender was down for hours: old changes are not sent late ---------
-- P2 (owner since P1's account was deleted) invites P5, who has a phone.
set role authenticated;
select pg_temp.as_user(:P2);
create temp table p5_inv as select public.create_group_invitation(:G1) ->> 'code' as c;
grant select on p5_inv to authenticated;
select pg_temp.as_user(:P5);
select public.accept_invitation((select c from p5_inv), 'Vikram');
reset role;
set role service_role;
select public.push_claim(100, 0);   -- P5's join goes out now
reset role;
update public.push_deliveries set status = 'sent' where status = 'sending';
set role authenticated;
select pg_temp.as_user(:P2);
select pg_temp.expense('e7000000-0000-0000-0000-000000000062', :G1,
  '75000000-0000-0000-0000-000000000062', 3000, :M2);
reset role;
update public.push_events set created_at = now() - interval '2 hours'
  where dedupe_key = 'e7000000-0000-0000-0000-000000000062';
set role service_role;
select pg_temp.ok(jsonb_array_length(public.push_claim(100, 0)) = 0, 'a change queued for hours is not sent');
reset role;
select pg_temp.ok((select batch_id = 0 from public.push_events
                   where dedupe_key = 'e7000000-0000-0000-0000-000000000062'), 'it is marked expired');
-- The same change made now does reach P5.
set role authenticated;
select pg_temp.as_user(:P2);
select pg_temp.expense('e7000000-0000-0000-0000-000000000063', :G1,
  '75000000-0000-0000-0000-000000000063', 3000, :M2);
reset role;
set role service_role;
select pg_temp.ok((select count(*) from jsonb_array_elements(public.push_claim(100, 0)) i
                   where (i ->> 'token') like 'token-p5%') = 1, 'a fresh change is sent as usual');
reset role;

-- 15. Kinds: what each feed event means --------------------------------------------
select pg_temp.ok(public._push_group_kind('attachment', 'upsert', 1, '{}', null) is null, 'group bills: no kind');
select pg_temp.ok(public._push_group_kind('settlement', 'upsert', 1, '{}', null) = 'settlement_added', 'settlement added');
select pg_temp.ok(public._push_group_kind('settlement', 'delete', 2, '{}', '{}') = 'settlement_deleted', 'settlement deleted');
select pg_temp.ok(public._push_group_kind('group', 'upsert', 5, '{"deleted_at": "2026-12-22"}', '{}') = 'group_deleted',
  'group deleted');
select pg_temp.ok(public._push_group_kind('group', 'upsert', 3, '{"status": "active", "name": "A"}',
  '{"status": "archived", "name": "A"}') is null, 'restoring a group is not notified');
select pg_temp.ok(public._push_group_kind('member', 'upsert', 3, '{"display_name": "B"}', '{"display_name": "A"}') is null,
  'renaming a person is not notified');
select pg_temp.ok(public._push_family_kind('entry', 'upsert', 2, '{}', '{}') = 'entry_edited', 'entry edited');
select pg_temp.ok(public._push_family_kind('entry', 'delete', 3, '{}', '{}') = 'entry_deleted', 'entry deleted');
select pg_temp.ok(public._push_family_kind('family', 'delete', 4, '{}', '{}') = 'family_deleted', 'Family hisab deleted');
select pg_temp.ok(public._push_family_kind('family', 'upsert', 4, '{"name": "B"}', '{"name": "A"}') = 'family_renamed',
  'Family hisab renamed');
select pg_temp.ok(public._push_family_kind('family', 'upsert', 4, '{"name": "A", "opening_balance_paise": 5}',
  '{"name": "A"}') is null, 'a new starting balance is not notified');

\echo 'ALL PUSH TESTS PASSED'
