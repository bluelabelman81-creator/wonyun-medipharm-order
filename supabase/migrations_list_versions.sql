-- 목록 변경 표시 (2026-12): 화면을 비웠다 돌아왔을 때 목록 4개를 전부 다시 읽지 않고,
-- 이 작은 표(5줄)만 한 번 읽어 바뀐 목록만 다시 읽어요.
create table if not exists public.list_versions (
  name text primary key,
  v bigint not null default 0,
  at timestamptz not null default now()
);
comment on table public.list_versions is '목록별 변경 번호. 표가 바뀔 때마다 트리거가 1씩 올려요 (내용은 담지 않음)';
alter table public.list_versions enable row level security;
drop policy if exists list_versions_read on public.list_versions;
create policy list_versions_read on public.list_versions for select to authenticated using (true);
revoke all on public.list_versions from anon, authenticated;
grant select on public.list_versions to authenticated;
insert into public.list_versions (name) values ('orders'), ('shipments'), ('tax_invoices'), ('stock_requests'), ('products')
on conflict (name) do nothing;

create or replace function public._bump_list()
 returns trigger language plpgsql security definer set search_path to ''
as $function$
begin
  update public.list_versions set v = v + 1, at = now() where name = tg_argv[0];
  return null;
end $function$;
revoke execute on function public._bump_list() from public, anon, authenticated;

drop trigger if exists orders_bump on public.orders;
create trigger orders_bump after insert or update or delete on public.orders for each statement execute function public._bump_list('orders');
drop trigger if exists shipments_bump on public.shipments;
create trigger shipments_bump after insert or update or delete on public.shipments for each statement execute function public._bump_list('shipments');
drop trigger if exists tax_invoices_bump on public.tax_invoices;
create trigger tax_invoices_bump after insert or update or delete on public.tax_invoices for each statement execute function public._bump_list('tax_invoices');
drop trigger if exists stock_requests_bump on public.stock_requests;
create trigger stock_requests_bump after insert or update or delete on public.stock_requests for each statement execute function public._bump_list('stock_requests');
drop trigger if exists products_bump on public.products;
create trigger products_bump after insert or update or delete on public.products for each statement execute function public._bump_list('products');
