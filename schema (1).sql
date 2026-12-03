-- Diesel Utilization System: Supabase (PostgreSQL) database.
-- Paste this whole file into Supabase > SQL Editor and press Run. It is safe to run again: it drops and
-- recreates the functions and policies, and keeps the tables and their data.
--
-- Design
--   * One table per collection (dus_issuances, dus_receipts, ...), each row = { id, data jsonb, updated_at }.
--     The app reads them like documents, so the same app works with Firebase or Supabase.
--   * Reading: Row Level Security lets active accounts read; the sign-in directory and logins are public.
--   * Writing: nobody may write the tables directly. Every save goes through the dus_set / dus_update /
--     dus_delete / dus_array functions, which check the same rules as the Firebase version (roles, plant scope,
--     edit history, approvals, closed months) inside dus_check() before writing.
--   * Live updates: the tables are in the supabase_realtime publication.

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------- tables
do $$
declare t text;
begin
  foreach t in array array['users','pub','logins','config','balances','unitbook','issuances','receipts','dipsticks','adjustments','approvals'] loop
    execute format('create table if not exists public.%I (id text primary key, data jsonb not null default ''{}''::jsonb, updated_at timestamptz not null default now())', 'dus_'||t);
    execute format('alter table public.%I enable row level security', 'dus_'||t);
    execute format('revoke insert, update, delete, truncate on public.%I from anon, authenticated', 'dus_'||t);
    execute format('grant select on public.%I to anon, authenticated', 'dus_'||t);
  end loop;
end $$;

-- Date range queries (open period, archive) on the transactions.
create index if not exists dus_issuances_date on public.dus_issuances ((data->>'date'));
create index if not exists dus_receipts_date on public.dus_receipts ((data->>'date'));
create index if not exists dus_dipsticks_date on public.dus_dipsticks ((data->>'date'));

-- ---------------------------------------------------------------- helpers
-- Collection name used by the app -> table.
create or replace function public.dus_table(col text) returns text
language sql immutable as $$
  select case col
    when 'users' then 'dus_users' when 'public' then 'dus_pub' when 'logins' then 'dus_logins'
    when 'config' then 'dus_config' when 'balances' then 'dus_balances' when 'unitbook' then 'dus_unitbook'
    when 'issuances' then 'dus_issuances' when 'receipts' then 'dus_receipts' when 'dipsticks' then 'dus_dipsticks'
    when 'adjustments' then 'dus_adjustments' when 'approvals' then 'dus_approvals' end
$$;

create or replace function public.dus_uid() returns text
language sql stable as $$ select auth.uid()::text $$;

-- The signed-in person's profile (users row), or null.
create or replace function public.dus_me() returns jsonb
language sql stable security definer set search_path = public as $$
  select data from public.dus_users where id = auth.uid()::text
$$;

create or replace function public.dus_active() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select (data->'active') = 'true'::jsonb from public.dus_users where id = auth.uid()::text), false)
$$;

create or replace function public.dus_has_role(roles text[]) returns boolean
language sql stable as $$ select public.dus_active() and (public.dus_me()->>'role') = any(roles) $$;

create or replace function public.dus_valid_plant(p jsonb) returns boolean
language sql immutable as $$ select p is not null and jsonb_typeof(p) = 'string' and (p#>>'{}') in ('RMC','RMP') $$;

-- Plant scope for recording: head and auditors both plants; controllers and staff their own.
create or replace function public.dus_in_scope(p jsonb) returns boolean
language sql stable as $$
  select public.dus_valid_plant(p) and (public.dus_has_role(array['head','auditor'])
    or (public.dus_active() and (public.dus_me()->>'plant') = (p#>>'{}')))
$$;
create or replace function public.dus_can_encode(p jsonb) returns boolean
language sql stable as $$ select public.dus_has_role(array['head','controller','staff']) and public.dus_in_scope(p) $$;
create or replace function public.dus_can_record(p jsonb) returns boolean
language sql stable as $$ select public.dus_active() and public.dus_in_scope(p) $$;
create or replace function public.dus_can_manage(p jsonb) returns boolean
language sql stable as $$
  select public.dus_has_role(array['head'])
    or (public.dus_has_role(array['controller']) and (public.dus_me()->>'plant') = (p#>>'{}'))
$$;

-- Month-end closing: config/main.openFrom ("YYYY-MM-01") starts the open period.
create or replace function public.dus_open_from() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select data->>'openFrom' from public.dus_config where id = 'main'), '')
$$;
create or replace function public.dus_is_open(d jsonb) returns boolean
language sql stable as $$ select d is not null and jsonb_typeof(d) = 'string' and (d#>>'{}') >= public.dus_open_from() $$;

create or replace function public.dus_positive(doc jsonb, f text) returns boolean
language sql immutable as $$ select jsonb_typeof(doc->f) = 'number' and (doc->>f)::numeric > 0 $$;
create or replace function public.dus_is_number(v jsonb) returns boolean
language sql immutable as $$ select v is not null and jsonb_typeof(v) = 'number' $$;

-- Top-level keys whose value differs between two documents.
create or replace function public.dus_changed(a jsonb, b jsonb) returns text[]
language sql immutable as $$
  select coalesce(array_agg(k), '{}') from (
    select jsonb_object_keys(case when jsonb_typeof(a) = 'object' then a else '{}'::jsonb end) k
    union select jsonb_object_keys(case when jsonb_typeof(b) = 'object' then b else '{}'::jsonb end)) s
  where (a->k) is distinct from (b->k)
$$;
create or replace function public.dus_only(changed text[], allowed text[]) returns boolean
language sql immutable as $$ select changed <@ allowed $$;
create or replace function public.dus_edit_meta() returns text[]
language sql immutable as $$ select array['history','editedAt','editedBy','editedByName'] $$;

-- Exactly one history entry appended by the editor, earlier entries untouched.
create or replace function public.dus_history_appended(old jsonb, new jsonb) returns boolean
language plpgsql immutable as $$
declare before jsonb := coalesce(old->'history', '[]'::jsonb); after jsonb := new->'history'; n int; last jsonb; uid text := auth.uid()::text;
begin
  if after is null or jsonb_typeof(after) <> 'array' or jsonb_typeof(before) <> 'array' then return false; end if;
  n := jsonb_array_length(before);
  if jsonb_array_length(after) <> n + 1 then return false; end if;
  if n > 0 and (select jsonb_agg(e order by i) from jsonb_array_elements(after) with ordinality t(e, i) where i <= n) is distinct from before then
    return false;
  end if;
  last := after->n;
  return (last->>'by') = uid and jsonb_typeof(last->'reason') = 'string' and length(last->>'reason') > 0
    and (new->>'editedBy') = uid;
end $$;

create or replace function public.dus_same_owner(old jsonb, new jsonb) returns boolean
language sql immutable as $$ select (new->'plant') = (old->'plant') and (new->'by') is not distinct from (old->'by') $$;

-- Elements of a that are not (exactly) in b.
create or replace function public.dus_array_minus(a jsonb, b jsonb) returns int
language sql immutable as $$
  select count(*)::int from jsonb_array_elements(coalesce(a, '[]'::jsonb)) e
  where not exists (select 1 from jsonb_array_elements(coalesce(b, '[]'::jsonb)) o where o = e)
$$;

-- Set a value at a dotted path, creating maps on the way ("plants.RMP.capacity").
create or replace function public.dus_set_path(doc jsonb, path text[], val jsonb) returns jsonb
language plpgsql immutable as $$
declare head text := path[1]; child jsonb;
begin
  if doc is null or jsonb_typeof(doc) <> 'object' then doc := '{}'::jsonb; end if;
  if array_length(path, 1) = 1 then return doc || jsonb_build_object(head, val); end if;
  child := doc->head;
  return doc || jsonb_build_object(head, public.dus_set_path(child, path[2:], val));
end $$;

create or replace function public.dus_deny(msg text) returns void
language plpgsql as $$ begin raise exception using errcode = '42501', message = 'permission-denied: ' || msg; end $$;

-- ---------------------------------------------------------------- the rules
-- op: 'create' | 'update' | 'delete'. old is null on create, new is null on delete. Raises when not allowed.
create or replace function public.dus_check(col text, doc_id text, op text, old jsonb, new jsonb) returns void
language plpgsql volatile security definer set search_path = public as $$
declare
  uid text := auth.uid()::text; me jsonb := public.dus_me(); ch text[]; req jsonb; p text; ok boolean := false;
  staff_tank text[] := array['tankName','capacity','reorderLevel'];
begin
  if uid is null then perform public.dus_deny('sign in first'); end if;
  ch := public.dus_changed(old, new);

  if col = 'users' then
    if op in ('create','delete') then ok := public.dus_has_role(array['head']);
    else ok := public.dus_has_role(array['head'])
      or (uid = doc_id and public.dus_only(ch, array['mustChangePassword','passwordChangedAt'])
          and (new->'mustChangePassword') = 'false'::jsonb);
    end if;

  elsif col in ('public','logins') then
    ok := public.dus_has_role(array['head']);

  elsif col = 'config' then
    p := me->>'plant';
    if op = 'delete' then ok := public.dus_has_role(array['head']);
    elsif public.dus_has_role(array['head']) then ok := true;
    elsif doc_id = 'main' and public.dus_has_role(array['controller','staff']) and p is not null then
      if op = 'create' then
        ok := public.dus_only(public.dus_changed('{}'::jsonb, new), array['plants'])
          and jsonb_typeof(new->'plants') = 'object'
          and public.dus_only(public.dus_changed('{}'::jsonb, new->'plants'), array[p])
          and jsonb_typeof(new->'plants'->p) = 'object'
          and (public.dus_has_role(array['controller'])
               or public.dus_only(public.dus_changed('{}'::jsonb, new->'plants'->p), staff_tank));
      else
        ok := public.dus_only(ch, array['plants'])
          and jsonb_typeof(new->'plants') = 'object'
          and public.dus_only(public.dus_changed(coalesce(old->'plants','{}'::jsonb), new->'plants'), array[p])
          and jsonb_typeof(new->'plants'->p) = 'object'
          and (public.dus_has_role(array['controller'])
               or public.dus_only(public.dus_changed(coalesce(old->'plants'->p,'{}'::jsonb), new->'plants'->p), staff_tank));
      end if;
    end if;

  elsif col = 'balances' then
    ok := op in ('create','delete') and public.dus_has_role(array['head']);

  elsif col = 'unitbook' then
    if public.dus_has_role(array['head','controller']) then ok := true;
    elsif public.dus_has_role(array['staff']) then
      -- Staff add or edit one unit at a time; no deletes, no emptying, no replacing the list.
      if op = 'create' then
        ok := public.dus_only(public.dus_changed('{}'::jsonb, new), array['seq','units'])
          and jsonb_typeof(new->'units') = 'array' and jsonb_array_length(new->'units') = 1;
      elsif op = 'update' then
        ok := public.dus_only(ch, array['units']) and jsonb_typeof(new->'units') = 'array'
          and jsonb_array_length(new->'units') >= jsonb_array_length(coalesce(old->'units','[]'::jsonb))
          and public.dus_array_minus(new->'units', old->'units') <= 1
          and public.dus_array_minus(old->'units', new->'units') <= 1;
      end if;
    end if;

  elsif col = 'issuances' then
    if op = 'create' then
      ok := public.dus_can_encode(new->'plant') and (new->>'by') = uid and public.dus_positive(new,'liters') and public.dus_is_open(new->'date');
    elsif op = 'update' then
      ok := public.dus_can_encode(old->'plant') and public.dus_same_owner(old,new) and public.dus_positive(new,'liters')
        and public.dus_is_open(old->'date') and public.dus_is_open(new->'date') and public.dus_history_appended(old,new)
        and public.dus_only(ch, array['date','time','unitId','unitCode','reqNo','site','liters','operator','equipment','location','remarks',
             'odoOpen','odoClose','hrOpen','hrClose','odoOpenFlag','odoCloseFlag','hrOpenFlag','hrCloseFlag'] || public.dus_edit_meta());
    else ok := public.dus_can_manage(old->'plant') and public.dus_is_open(old->'date');
    end if;

  elsif col = 'receipts' then
    if op = 'create' then
      ok := public.dus_can_encode(new->'plant') and (new->>'by') = uid and public.dus_positive(new,'liters') and public.dus_positive(new,'price')
        and public.dus_is_open(new->'date');
    elsif op = 'update' then
      ok := public.dus_can_encode(old->'plant') and public.dus_same_owner(old,new) and public.dus_positive(new,'liters') and public.dus_positive(new,'price')
        and public.dus_is_open(old->'date') and public.dus_is_open(new->'date') and public.dus_history_appended(old,new)
        and public.dus_only(ch, array['date','time','supplier','liters','price'] || public.dus_edit_meta());
    else ok := public.dus_can_manage(old->'plant') and public.dus_is_open(old->'date');
    end if;

  elsif col = 'dipsticks' then
    if op = 'create' then
      ok := public.dus_can_record(new->'plant') and (new->>'by') = uid and public.dus_is_number(new->'openDip') and public.dus_is_number(new->'closeDip')
        and public.dus_is_open(new->'date');
    elsif op = 'update' then
      ok := public.dus_can_record(old->'plant') and public.dus_same_owner(old,new) and public.dus_is_open(old->'date') and public.dus_history_appended(old,new)
        and public.dus_is_number(new->'openDip') and public.dus_is_number(new->'closeDip')
        and public.dus_only(ch, array['openDip','closeDip','liters','openCm','closeCm','cal1','cal2','om1','cm1','om2','cm2','om1f','cm1f','om2f','cm2f','notes','bookLiters'] || public.dus_edit_meta());
    else ok := public.dus_can_manage(old->'plant') and public.dus_is_open(old->'date');
    end if;

  elsif col = 'adjustments' then
    if op = 'create' then
      ok := public.dus_can_record(new->'plant') and (new->>'by') = uid
        and (new->>'direction') in ('decrease','increase') and public.dus_positive(new,'liters') and public.dus_is_open(new->'date')
        and not (new ? 'editors') and not (new ? 'history');
    elsif op = 'update' then
      ok := public.dus_can_record(old->'plant') and public.dus_same_owner(old,new)
        and not exists (select 1 from public.dus_approvals where id = doc_id)
        and ((old->>'by') = uid or public.dus_can_manage(old->'plant') or public.dus_has_role(array['staff']))
        and public.dus_is_open(old->'date') and public.dus_is_open(new->'date')
        and (new->>'direction') in ('decrease','increase') and public.dus_positive(new,'liters') and public.dus_history_appended(old,new)
        and jsonb_typeof(coalesce(new->'editors','[]'::jsonb)) = 'array'
        and public.dus_array_minus(coalesce(old->'editors','[]'::jsonb), coalesce(new->'editors','[]'::jsonb)) = 0
        and coalesce(new->'editors','[]'::jsonb) @> jsonb_build_array(uid)
        and public.dus_only(ch, array['date','direction','liters','reason','remarks','editors'] || public.dus_edit_meta());
    else
      ok := public.dus_active() and not exists (select 1 from public.dus_approvals where id = doc_id)
        and ((old->>'by') = uid or public.dus_can_manage(old->'plant'));
    end if;

  elsif col = 'approvals' then
    if op = 'create' then
      select data into req from public.dus_adjustments where id = doc_id for update;
      ok := req is not null and public.dus_can_manage(req->'plant')
        and (req->>'by') is distinct from uid
        and not (coalesce(req->'editors','[]'::jsonb) @> jsonb_build_array(uid))
        and (new->>'decidedBy') = uid
        and (new->'plant') = (req->'plant') and (new->'date') = (req->'date')
        and (new->>'status') in ('approved','rejected')
        and public.dus_is_open(req->'date')
        and public.dus_is_number(new->'liters')
        and (new->>'liters')::numeric = case when req->>'direction' = 'increase' then (req->>'liters')::numeric else -(req->>'liters')::numeric end;
    end if;  -- decisions are final: no update, no delete
  end if;

  if not coalesce(ok, false) then
    perform public.dus_deny(op || ' ' || col || '/' || doc_id);
  end if;
end $$;

-- ---------------------------------------------------------------- writes (the only way in)
-- set: create the document, or replace it when it exists (checked as an update, like Firestore).
create or replace function public.dus_set(col text, doc_id text, doc jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare t text := public.dus_table(col); old jsonb;
begin
  if t is null or doc_id is null or doc_id = '' or jsonb_typeof(doc) <> 'object' then raise exception 'invalid-argument'; end if;
  execute format('select data from public.%I where id = $1 for update', t) into old using doc_id;
  if old is null then
    perform public.dus_check(col, doc_id, 'create', null, doc);
    execute format('insert into public.%I (id, data) values ($1, $2)', t) using doc_id, doc;
  else
    perform public.dus_check(col, doc_id, 'update', old, doc);
    execute format('update public.%I set data = $2, updated_at = now() where id = $1', t) using doc_id, doc;
  end if;
end $$;

-- update: patch with keys that may be dotted paths. The document must exist.
create or replace function public.dus_update(col text, doc_id text, patch jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare t text := public.dus_table(col); old jsonb; new jsonb; k text; v jsonb;
begin
  if t is null or jsonb_typeof(patch) <> 'object' then raise exception 'invalid-argument'; end if;
  execute format('select data from public.%I where id = $1 for update', t) into old using doc_id;
  if old is null then raise exception using errcode = 'P0002', message = 'not-found: ' || col || '/' || doc_id; end if;
  new := old;
  for k, v in select * from jsonb_each(patch) loop
    new := public.dus_set_path(new, string_to_array(k, '.'), v);
  end loop;
  perform public.dus_check(col, doc_id, 'update', old, new);
  execute format('update public.%I set data = $2, updated_at = now() where id = $1', t) using doc_id, new;
end $$;

create or replace function public.dus_delete(col text, doc_id text) returns void
language plpgsql security definer set search_path = public as $$
declare t text := public.dus_table(col); old jsonb;
begin
  if t is null then raise exception 'invalid-argument'; end if;
  execute format('select data from public.%I where id = $1 for update', t) into old using doc_id;
  if old is null then return; end if;
  perform public.dus_check(col, doc_id, 'delete', old, null);
  execute format('delete from public.%I where id = $1', t) using doc_id;
end $$;

-- Atomic edit of one array field: remove every element equal to rem (if given), then add ins (if not present).
create or replace function public.dus_array(col text, doc_id text, field text, rem jsonb, ins jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare t text := public.dus_table(col); old jsonb; arr jsonb; new jsonb;
begin
  if t is null then raise exception 'invalid-argument'; end if;
  execute format('select data from public.%I where id = $1 for update', t) into old using doc_id;
  if old is null then raise exception using errcode = 'P0002', message = 'not-found: ' || col || '/' || doc_id; end if;
  arr := coalesce(old->field, '[]'::jsonb);
  if rem is not null then
    arr := coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(arr) with ordinality x(e, i) where e <> rem), '[]'::jsonb);
  end if;
  if ins is not null and not exists (select 1 from jsonb_array_elements(arr) e where e = ins) then
    arr := arr || jsonb_build_array(ins);
  end if;
  new := old || jsonb_build_object(field, arr);
  perform public.dus_check(col, doc_id, 'update', old, new);
  execute format('update public.%I set data = $2, updated_at = now() where id = $1', t) using doc_id, new;
end $$;

-- ---------------------------------------------------------------- moving the data from Firebase
-- Loading skips the rules, so it is allowed only while the import window is open. dus_bootstrap_head opens it;
-- the app closes it when a load finishes (dus_import_done). To load again later, run in the SQL Editor:
--   select public.dus_allow_import();
create table if not exists public.dus_admin (key text primary key, value text);
alter table public.dus_admin enable row level security;
revoke all on public.dus_admin from anon, authenticated;

create or replace function public.dus_import_open() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select value = 'yes' from public.dus_admin where key = 'import'), false)
$$;
create or replace function public.dus_allow_import() returns text
language sql security definer set search_path = public as $$
  insert into public.dus_admin values ('import', 'yes') on conflict (key) do update set value = 'yes';
  select 'Loading a backup is allowed until the next load finishes.'::text
$$;
create or replace function public.dus_import_done() returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.dus_has_role(array['head']) then perform public.dus_deny('import'); end if;
  update public.dus_admin set value = 'no' where key = 'import';
end $$;

-- Head only, import window open. payload = { "<collection>": { "<id>": {...}, ... } }. With wipe, the collection is emptied first;
-- without it the rows are added or replaced (for loading a big collection in parts).
-- The caller must still be an active head afterwards (their own profile must be in the import).
create or replace function public.dus_import(payload jsonb, wipe boolean default true) returns jsonb
language plpgsql security definer set search_path = public as $$
declare col text; docs jsonb; t text; n int; total jsonb := '{}'::jsonb;
begin
  if not public.dus_has_role(array['head']) then perform public.dus_deny('import'); end if;
  if not public.dus_import_open() then
    raise exception using errcode = '42501', message = 'permission-denied: loading a backup is closed (run select public.dus_allow_import(); in the SQL Editor)';
  end if;
  for col, docs in select * from jsonb_each(payload) loop
    t := public.dus_table(col);
    if t is null or jsonb_typeof(docs) <> 'object' then raise exception 'invalid-argument: %', col; end if;
    -- Rows not in the file go; the rest are replaced in place (no delete + insert, so open screens see an update).
    if wipe then execute format('delete from public.%I where not ($1 ? id)', t) using docs; end if;
    execute format('insert into public.%I (id, data) select key, value from jsonb_each($1) '
                   'on conflict (id) do update set data = excluded.data, updated_at = now()', t) using docs;
    get diagnostics n = row_count;
    total := total || jsonb_build_object(col, n);
  end loop;
  if not public.dus_has_role(array['head']) then
    raise exception using errcode = '42501', message = 'permission-denied: the import must keep your own head account';
  end if;
  return total;
end $$;
drop function if exists public.dus_import(jsonb);

-- ---------------------------------------------------------------- first head account
-- After creating the head's sign-in under Authentication > Users (email aroxas@bigben-diesel.local),
-- run in the SQL Editor:  select public.dus_bootstrap_head('aroxas', 'Aries Roxas');
create or replace function public.dus_bootstrap_head(p_username text, p_name text) returns text
language plpgsql security definer set search_path = public, auth as $$
declare u record;
begin
  select id, email into u from auth.users where lower(email) like lower(p_username) || '@%' order by created_at desc limit 1;
  if u.id is null then raise exception 'No sign-in with username % found under Authentication > Users', p_username; end if;
  insert into public.dus_users (id, data) values (u.id::text, jsonb_build_object(
    'username', lower(p_username), 'name', p_name, 'role', 'head', 'plant', '', 'title', 'Inventory Management Head',
    'active', true, 'mustChangePassword', true, 'authEmail', u.email, 'createdAt', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')))
  on conflict (id) do update set data = excluded.data, updated_at = now();
  insert into public.dus_logins (id, data) values (lower(p_username), jsonb_build_object('email', u.email))
  on conflict (id) do update set data = excluded.data, updated_at = now();
  perform public.dus_allow_import();
  return 'Head account ready: ' || u.email;
end $$;
revoke execute on function public.dus_bootstrap_head(text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------- permissions on functions
-- Nothing is callable through the API except the write functions, and dus_active for the read rules.
do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'dus\_%' loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['dus_set(text,text,jsonb)','dus_update(text,text,jsonb)','dus_delete(text,text)',
                           'dus_array(text,text,text,jsonb,jsonb)','dus_import(jsonb,boolean)','dus_import_done()','dus_active()'] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------------------------------------------------------------- reading (Row Level Security)
do $$
declare t text;
begin
  foreach t in array array['config','balances','unitbook','issuances','receipts','dipsticks','adjustments','approvals'] loop
    execute format('drop policy if exists dus_read on public.%I', 'dus_'||t);
    execute format('create policy dus_read on public.%I for select to authenticated using (public.dus_active())', 'dus_'||t);
  end loop;
end $$;
drop policy if exists dus_read on public.dus_users;
create policy dus_read on public.dus_users for select to authenticated using (public.dus_active() or id = auth.uid()::text);
-- The sign-in screen's quick select and the username -> sign-in email map are readable before sign-in.
drop policy if exists dus_read on public.dus_pub;
create policy dus_read on public.dus_pub for select to anon, authenticated using (true);
drop policy if exists dus_read on public.dus_logins;
create policy dus_read on public.dus_logins for select to anon, authenticated using (true);

-- ---------------------------------------------------------------- live updates
do $$
declare t text;
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    create publication supabase_realtime;
  end if;
  foreach t in array array['users','pub','logins','config','balances','unitbook','issuances','receipts','dipsticks','adjustments','approvals'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'dus_'||t) then
      execute format('alter publication supabase_realtime add table public.%I', 'dus_'||t);
    end if;
  end loop;
end $$;
