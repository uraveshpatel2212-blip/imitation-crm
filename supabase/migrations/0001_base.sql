-- Imitation CRM: logins, records and per-department permissions.
-- Every business item (order, customer, worker ...) is one row in public.records.
-- Row level security decides who reads it; a trigger decides which fields each department may change.

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to authenticated, service_role;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  username text not null unique check (username ~ '^[a-z0-9][a-z0-9._-]{2,29}$'),
  name text not null check (length(name) between 1 and 80),
  role text not null check (role in ('admin','file','material','wfh','branch','checking','plating','packaging','ordertracking')),
  branch int not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  check (role <> 'branch' or branch > 0)
);
alter table public.profiles enable row level security;
revoke all on public.profiles from anon, authenticated;
grant select on public.profiles to authenticated;
grant all on public.profiles to service_role;

create function private.my_role() returns text
language sql stable security definer set search_path = '' as $$
  select role from public.profiles where id = (select auth.uid()) and active
$$;
create function private.dept(r text) returns int
language sql immutable set search_path = '' as $$
  select case r when 'file' then 0 when 'material' then 1 when 'wfh' then 2 when 'checking' then 3
    when 'plating' then 4 when 'packaging' then 5 when 'branch' then 6 when 'admin' then 7 end
$$;
revoke all on function private.my_role(), private.dept(text) from public, anon;
grant execute on function private.my_role(), private.dept(text) to authenticated, service_role;

create policy "own profile, or all for admin" on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select private.my_role()) = 'admin');

create table public.records (
  kind text not null check (kind in ('order','customer','worker','branch','vendor','manual','account','voucher','task','log')),
  id text not null check (length(id) between 1 and 60),
  data jsonb not null check (jsonb_typeof(data) = 'object' and pg_column_size(data) < 200000),
  ver int not null default 1,
  updated_at timestamptz not null default now(),
  updated_by uuid,
  primary key (kind, id)
);
create index records_updated_at on public.records (updated_at);
alter table public.records enable row level security;
revoke all on public.records from anon, authenticated;
grant select, insert, update on public.records to authenticated;
grant all on public.records to service_role;

create function private.can_read(r text, k text, d jsonb) returns boolean
language sql immutable set search_path = '' as $$
  select case
    when r is null then false
    when r = 'admin' then true
    when k = 'task' then coalesce((d->>'from')::int = private.dept(r) or (d->>'to')::int = private.dept(r), false)
    when k = 'order' then r <> 'branch'
    when k = 'customer' then r = 'file'
    when k in ('worker','branch') then r in ('wfh','checking')
    when k = 'manual' then r = 'wfh'
    when k = 'vendor' then r = 'plating'
    else false end
$$;
create function private.can_write(r text, k text, d jsonb, is_new boolean) returns boolean
language sql immutable set search_path = '' as $$
  select case
    when r is null or r = 'ordertracking' then false
    when r = 'admin' then true
    when k = 'task' and is_new then coalesce((d->>'from')::int = private.dept(r), false)
    when k = 'task' then coalesce((d->>'from')::int = private.dept(r) or (d->>'to')::int = private.dept(r), false)
    when k = 'log' then is_new
    when k = 'order' and is_new then r = 'file'
    when k = 'order' then r <> 'branch'
    when k = 'customer' then r = 'file'
    when k in ('worker','manual') then r = 'wfh'
    when k = 'vendor' then r = 'plating'
    else false end
$$;
revoke all on function private.can_read(text,text,jsonb), private.can_write(text,text,jsonb,boolean) from public, anon;
grant execute on function private.can_read(text,text,jsonb), private.can_write(text,text,jsonb,boolean) to authenticated, service_role;

create policy "read by department" on public.records for select to authenticated
  using (private.can_read((select private.my_role()), kind, data));
create policy "add by department" on public.records for insert to authenticated
  with check (private.can_write((select private.my_role()), kind, data, true));
create policy "change by department" on public.records for update to authenticated
  using (private.can_write((select private.my_role()), kind, data, false))
  with check (private.can_write((select private.my_role()), kind, data, false));

-- Which order fields each department owns, plus version and author stamps.
create function private.guard_record() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  r text := private.my_role();
  uid uuid := (select auth.uid());
  allowed text[];
  bad text;
begin
  new.updated_at := now();
  new.updated_by := uid;
  if tg_op = 'INSERT' then
    new.ver := 1;
    if new.kind = 'order' and uid is not null then
      if coalesce((new.data->>'qty')::numeric, 0) <= 0 or new.data->>'k' is distinct from new.id then
        raise exception 'invalid order' using errcode = '22023';
      end if;
      if r = 'file' and (new.data->'wfh' is distinct from '[]' or new.data->'pl' is distinct from '[]'
         or new.data->'mp' is distinct from '0' or new.data->'md' is distinct from 'false'
         or new.data->'pack' is distinct from '0' or new.data ? 'sent') then
        raise exception 'a new file starts before Material' using errcode = '42501';
      end if;
    end if;
    return new;
  end if;
  if new.kind <> old.kind or new.id <> old.id then
    raise exception 'record identity cannot change' using errcode = '42501';
  end if;
  new.ver := old.ver + 1;
  if uid is null or r = 'admin' then return new; end if;
  if new.kind = 'order' then
    allowed := case r
      when 'file' then array['cust','cname','desc','design','qty','imgs','img']
      when 'material' then array['mp','md','why','ppp']
      when 'wfh' then array['wfh','ba']
      when 'checking' then array['wfh']
      when 'plating' then array['pl']
      when 'packaging' then array['pack','pdmg','sent']
      else array[]::text[] end;
    select x.key into bad from (
      select key from jsonb_each(new.data) union select key from jsonb_each(old.data)) x
      where new.data->x.key is distinct from old.data->x.key and x.key <> all (allowed) limit 1;
    if bad is not null then
      raise exception '% department cannot change %', r, bad using errcode = '42501';
    end if;
    if r = 'file' and new.data->'qty' is distinct from old.data->'qty'
       and ((old.data->>'mp')::int > 0 or (old.data->>'md')::boolean or old.data->'wfh' <> '[]') then
      raise exception 'quantity is fixed once Material has started' using errcode = '42501';
    end if;
  end if;
  if new.kind in ('order','manual') and
     jsonb_path_query_array(new.data, '$.**.paid') is distinct from jsonb_path_query_array(old.data, '$.**.paid') then
    raise exception 'only the admin records salary payments' using errcode = '42501';
  end if;
  if new.kind = 'task' and ((new.data - 's' - 'up') is distinct from (old.data - 's' - 'up')) then
    raise exception 'only the status and notes of a task can change' using errcode = '42501';
  end if;
  return new;
end $$;
revoke all on function private.guard_record() from public, anon, authenticated;
create trigger guard_record before insert or update on public.records
  for each row execute function private.guard_record();

-- Saves a set of changes together: all of them, or none if anyone else changed a row first.
create function public.save_records(changes jsonb) returns timestamptz
language plpgsql security invoker set search_path = '' as $$
declare c jsonb;
begin
  if jsonb_typeof(changes) <> 'array' or jsonb_array_length(changes) > 500 then
    raise exception 'invalid changes' using errcode = '22023';
  end if;
  for c in select value from jsonb_array_elements(changes) loop
    if (c->>'ver')::int = 0 then
      begin
        insert into public.records (kind, id, data) values (c->>'kind', c->>'id', c->'data');
      exception when unique_violation then
        raise exception 'conflict' using errcode = 'PT409';
      end;
    else
      update public.records set data = c->'data'
        where kind = c->>'kind' and id = c->>'id' and ver = (c->>'ver')::int;
      if not found then raise exception 'conflict' using errcode = 'PT409'; end if;
    end if;
  end loop;
  return now();
end $$;
revoke all on function public.save_records(jsonb) from public, anon;
grant execute on function public.save_records(jsonb) to authenticated;

-- One-time code for creating the first admin login.
create table private.setup_code (hash bytea not null, expires_at timestamptz not null, used_at timestamptz);
create function public.use_setup_code(code text, consume boolean) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.profiles where role = 'admin') then return false; end if;
  if consume then
    update private.setup_code set used_at = now()
      where used_at is null and expires_at > now() and hash = sha256(convert_to(code, 'UTF8'));
    return found;
  end if;
  return exists (select 1 from private.setup_code
    where used_at is null and expires_at > now() and hash = sha256(convert_to(code, 'UTF8')));
end $$;
revoke all on function public.use_setup_code(text, boolean) from public, anon, authenticated;
grant execute on function public.use_setup_code(text, boolean) to service_role;

insert into public.records (kind, id, data) values
  ('branch','0', jsonb_build_object('id',0,'name','સીધા કારીગર (બ્રાન્ચ વગર)','slug','direct','on',true,'at',to_char(now(),'YYYY-MM-DD'))),
  ('account','1','{"id":1,"name":"રોકડ","open":0}'),
  ('account','2','{"id":2,"name":"બેંક","open":0}'),
  ('account','3','{"id":3,"name":"UPI","open":0}');

-- Design photos: private, readable by staff who can see orders, added by File and Admin.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('designs','designs', false, 2097152, array['image/jpeg','image/png','image/webp']);
create policy "staff see design photos" on storage.objects for select to authenticated
  using (bucket_id = 'designs' and (select private.my_role()) <> 'branch');
create policy "file adds design photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'designs' and (select private.my_role()) in ('admin','file'));
