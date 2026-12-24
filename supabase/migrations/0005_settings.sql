-- Admin-only settings, e.g. how many days each department has to finish its work.
-- can_read and can_write already refuse unknown kinds to everyone except the admin.
alter table public.records drop constraint records_kind_check;
alter table public.records add constraint records_kind_check
  check (kind in ('order','customer','worker','branch','vendor','manual','account','voucher','task','log','setting'));
