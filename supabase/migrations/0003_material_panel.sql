-- Material: loose pieces, completion time and a log of what was sent; packet sanity checks.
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
         or new.data->'pack' is distinct from '0' or new.data ?| array['sent','ml','mat','mlog']) then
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
      when 'material' then array['mp','md','ml','why','ppp','mat','mlog']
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
       and ((old.data->>'mp')::int > 0 or (old.data->>'md')::boolean or coalesce((old.data->>'ml')::boolean, false) or old.data->'wfh' <> '[]') then
      raise exception 'quantity is fixed once Material has started' using errcode = '42501';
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
  if new.kind in ('order','manual') and
     jsonb_path_query_array(new.data, '$.**.paid') is distinct from jsonb_path_query_array(old.data, '$.**.paid') then
    raise exception 'only the admin records salary payments' using errcode = '42501';
  end if;
  if new.kind = 'task' and ((new.data - 's' - 'up') is distinct from (old.data - 's' - 'up')) then
    raise exception 'only the status and notes of a task can change' using errcode = '42501';
  end if;
  return new;
end $$;
