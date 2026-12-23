-- If creating the first admin fails after the code was used, the code becomes usable again.
create function public.release_setup_code(code text) returns void
language sql security definer set search_path = '' as $$
  update private.setup_code set used_at = null
  where hash = sha256(convert_to(code, 'UTF8')) and not exists (select 1 from public.profiles where role = 'admin')
$$;
revoke all on function public.release_setup_code(text) from public, anon, authenticated;
grant execute on function public.release_setup_code(text) to service_role;
