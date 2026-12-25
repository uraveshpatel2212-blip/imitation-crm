-- Products: a design with its photo and the material used in one piece. Files keep a copy as "bom".
alter table public.records drop constraint records_kind_check;
alter table public.records add constraint records_kind_check
  check (kind in ('order','customer','worker','branch','vendor','manual','account','voucher','task','log','setting','product'));
create unique index records_product_design on public.records (upper(regexp_replace(data->>'design', '\s', '', 'g')))
  where kind = 'product' and not (data ? 'off');

create or replace function private.can_read(r text, k text, d jsonb) returns boolean
language sql immutable set search_path = '' as $$
  select case
    when r is null then false
    when r = 'admin' then true
    when k = 'task' then coalesce((d->>'from')::int = private.dept(r) or (d->>'to')::int = private.dept(r), false)
    when k = 'order' then r <> 'branch'
    when k in ('customer','product') then r = 'file'
    when k in ('worker','branch') then r in ('wfh','checking')
    when k = 'manual' then r = 'wfh'
    when k = 'vendor' then r = 'plating'
    else false end
$$;

create or replace function private.can_write(r text, k text, d jsonb, is_new boolean) returns boolean
language sql immutable set search_path = '' as $$
  select case
    when r is null or r = 'ordertracking' then false
    when r = 'admin' then true
    when k = 'task' and is_new then coalesce((d->>'from')::int = private.dept(r), false)
    when k = 'task' then coalesce((d->>'from')::int = private.dept(r) or (d->>'to')::int = private.dept(r), false)
    when k = 'log' then is_new
    when k = 'order' and is_new then r = 'file'
    when k = 'order' then r <> 'branch'
    when k in ('customer','product') then r = 'file'
    when k in ('worker','manual') then r = 'wfh'
    when k = 'vendor' then r = 'plating'
    when k = 'voucher' and is_new then r = 'wfh' and coalesce(d->>'type' = 'expense' and d->>'status' = 'posted'
      and d ? 'worker' and (d->>'amt')::numeric > 0 and d->>'no' like 'WFH-%', false)
    else false end
$$;

create or replace function private.guard_record() returns trigger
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
         or new.data->'pack' is distinct from '0' or new.data ?| array['sent','ml','mat','mlog','plog']) then
        raise exception 'a new file starts before Material' using errcode = '42501';
      end if;
    end if;
    if r = 'wfh' and (new.kind = 'voucher' and new.data->>'no' is distinct from new.id
       or new.kind = 'manual' and new.data ? 'paid') then
      raise exception 'invalid entry' using errcode = '42501';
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
      when 'file' then array['cust','cname','desc','design','qty','imgs','img','bom']
      when 'material' then array['mp','md','ml','why','ppp','mat','mlog']
      when 'wfh' then array['wfh','ba']
      when 'checking' then array['wfh']
      when 'plating' then array['pl']
      when 'packaging' then array['pack','pdmg','sent','plog']
      else array[]::text[] end;
    select x.key into bad from (
      select key from jsonb_each(new.data) union select key from jsonb_each(old.data)) x
      where new.data->x.key is distinct from old.data->x.key and x.key <> all (allowed) limit 1;
    if bad is not null then
      raise exception '% department cannot change %', r, bad using errcode = '42501';
    end if;
    if r = 'file' and (new.data->'qty' is distinct from old.data->'qty' or new.data->'bom' is distinct from old.data->'bom')
       and ((old.data->>'mp')::int > 0 or (old.data->>'md')::boolean or coalesce((old.data->>'ml')::boolean, false) or old.data->'wfh' <> '[]') then
      raise exception 'quantity and material list are fixed once Material has started' using errcode = '42501';
    end if;
  end if;
  if new.kind = 'order' and r = 'material' then
    if (new.data->>'ppp')::int < 1 or (new.data->>'mp')::int < (old.data->>'mp')::int
       or (new.data->>'mp')::int * (new.data->>'ppp')::int > (new.data->>'qty')::int then
      raise exception 'packets do not match the order quantity' using errcode = '22023';
    end if;
    if new.data->'ppp' is distinct from old.data->'ppp'
       and ((old.data->>'mp')::int > 0 or coalesce((old.data->>'ml')::boolean, false)) then
      raise exception 'packet size is fixed once packets are sent' using errcode = '42501';
    end if;
  end if;
  -- WFH may mark checked work as paid once. After that nobody but the admin can change it.
  if new.kind = 'order' then
    if exists (select 1 from jsonb_array_elements(old.data->'wfh') with ordinality o(v, i)
        where o.v ? 'paid' and (new.data->'wfh'->(o.i::int - 1)) - 'rs' is distinct from o.v - 'rs') then
      raise exception 'paid work cannot change' using errcode = '42501';
    end if;
    if exists (select 1 from jsonb_array_elements(new.data->'wfh') with ordinality n(v, i)
        where n.v ? 'paid' and not coalesce((old.data->'wfh'->(n.i::int - 1)) ? 'paid', false)
          and (r <> 'wfh' or n.v->>'st' is distinct from 'complete'
               or (old.data->'wfh'->(n.i::int - 1))->>'st' is distinct from 'complete')) then
      raise exception 'only checked work can be paid, by WFH or the admin' using errcode = '42501';
    end if;
  elsif new.kind = 'manual' then
    if old.data ? 'paid' and new.data is distinct from old.data then
      raise exception 'paid work cannot change' using errcode = '42501';
    end if;
    if new.data ? 'paid' and not old.data ? 'paid' and old.data->>'st' is distinct from 'complete' then
      raise exception 'only completed work can be paid' using errcode = '42501';
    end if;
  end if;
  if new.kind = 'task' and ((new.data - 's' - 'up') is distinct from (old.data - 's' - 'up')) then
    raise exception 'only the status and notes of a task can change' using errcode = '42501';
  end if;
  return new;
end $$;
