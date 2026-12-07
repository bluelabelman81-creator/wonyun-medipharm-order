-- 발주 리스트(엑셀) 받기 (2026-12, 마이그레이션 purchase_list_export)
alter table public.orders add column if not exists po_at timestamptz;
comment on column public.orders.po_at is '관리자가 이 주문으로 발주 리스트(엑셀)를 받은 시각. 같은 주문을 두 번 발주하지 않게 표시용';
alter table public.settings add column if not exists po_to text not null default '';
comment on column public.settings.po_to is '발주 리스트(엑셀)의 기본 수신 매입처 이름';
