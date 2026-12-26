-- The Admin's own OpenAI key for Ask CRM. The key itself is encrypted in Supabase Vault. No login can read it, the Admin included:
-- only the "ask" server function (service role) can call these. The page only ever gets the last 4 letters.
create table private.integration (
  id text primary key,
  secret_id uuid not null,
  last4 text not null,
  model text not null,
  saved_at timestamptz not null default now(),
  saved_by uuid
);
alter table private.integration enable row level security;
revoke all on private.integration from public, anon, authenticated;

create function public.integration_save(new_key text, new_model text, by_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare s uuid;
begin
  if new_key is null or length(new_key) < 20 then raise exception 'invalid key' using errcode = '22023'; end if;
  select secret_id into s from private.integration where id = 'openai' for update;
  delete from private.integration where id = 'openai';
  if s is not null then delete from vault.secrets where id = s; end if;
  s := vault.create_secret(new_key, 'crm_openai_' || gen_random_uuid()::text, 'Ask CRM');
  insert into private.integration(id, secret_id, last4, model, saved_by) values ('openai', s, right(new_key, 4), new_model, by_user);
end $$;

create function public.integration_model(new_model text) returns void
language sql security definer set search_path = '' as $$
  update private.integration set model = new_model where id = 'openai';
$$;

create function public.integration_delete() returns void
language plpgsql security definer set search_path = '' as $$
declare s uuid;
begin
  delete from private.integration where id = 'openai' returning secret_id into s;
  if s is not null then delete from vault.secrets where id = s; end if;
end $$;

create function public.integration_status() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('last4', i.last4, 'model', i.model, 'at', i.saved_at, 'by', p.name)
  from private.integration i left join public.profiles p on p.id = i.saved_by where i.id = 'openai';
$$;

create function public.integration_key() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('key', v.decrypted_secret, 'model', i.model)
  from private.integration i join vault.decrypted_secrets v on v.id = i.secret_id where i.id = 'openai';
$$;

revoke all on function public.integration_save(text, text, uuid), public.integration_model(text), public.integration_delete(),
  public.integration_status(), public.integration_key() from public, anon, authenticated;
grant execute on function public.integration_save(text, text, uuid), public.integration_model(text), public.integration_delete(),
  public.integration_status(), public.integration_key() to service_role;
