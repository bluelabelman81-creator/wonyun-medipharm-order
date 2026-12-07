-- 재고는 관리자만 보고, 재고가 없어도 주문은 받기 (2026-12)
-- 1단계(추가만): 품절 문구, 재고 있음 여부(거래처용), 관리자 재고 읽기 함수, 주문 접수 시 재고 확인 제거, 알림 문구
-- 2단계(새 화면 배포 뒤): 거래처가 재고 수량·로트·안전재고 열을 못 읽게 열 권한 정리 — 맨 아래

-- 거래처 화면 품절 문구 (비우면 설정의 기본 문구)
alter table public.products add column if not exists out_label text not null default '';
comment on column public.products.out_label is '재고가 없을 때 거래처 화면에 보일 문구 (예: 품절·입고 예정). 비우면 settings.out_label';
-- 거래처는 재고 숫자 대신 이 값만 봐요. 일시 품절(soldout)이거나 재고 관리 품목의 재고가 0 이하면 false
alter table public.products add column if not exists in_stock boolean
  generated always as (not coalesce(soldout, false) and (not coalesce(track, false) or coalesce(stock, 0) > 0)) stored;
comment on column public.products.in_stock is '재고 있음 여부 (거래처 화면용). 재고 수량 자체는 관리자만 admin_stock()으로 읽어요';
comment on column public.products.soldout is '품절 표시. 재고와 상관없이 거래처 화면에 품절 문구를 보여요. 주문은 받아요';
alter table public.settings add column if not exists out_label text not null default '품절';
comment on column public.settings.out_label is '재고가 없을 때 거래처 화면에 보일 기본 문구';

-- _orderable 은 이제 '지금 재고가 있어 바로 출고할 수 있음'이라는 뜻 (재입고 요청 자동 완료·재고 요청에 씀). 주문 접수는 막지 않아요.
comment on function public._orderable(public.products) is '재고 있음(바로 출고 가능). 주문 접수 여부와는 별개';

-- 관리자만 재고 수량·로트·안전재고를 읽는 함수
create or replace function public.admin_stock()
 returns table(id text, stock numeric, lots jsonb, safety numeric)
 language sql
 stable
 security definer
 set search_path to ''
as $function$
  select p.id, p.stock, p.lots, p.safety from public.products p where public.is_admin();
$function$;
revoke execute on function public.admin_stock() from public, anon;
grant execute on function public.admin_stock() to authenticated;

-- 주문 접수: 재고가 없어도 받아요 (판매 중인 품목이면). 포장 확인은 그대로
create or replace function public.place_order(p_items jsonb, p_want_date date default null::date, p_memo text default ''::text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_acc uuid := public.my_account();
  a public.accounts%rowtype;
  it jsonb; p public.products%rowtype; v_qty numeric; v_price numeric; v_sp numeric; v_step int; v_pk int; v_pname text;
  v_lines jsonb := '[]'::jsonb; v_total numeric := 0; v_no text; v_id uuid; v_try int := 0;
begin
  if v_acc is null then raise exception '주문 권한이 없어요. 원윤메디팜에 문의해 주세요.'; end if;
  select * into a from public.accounts where id = v_acc;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception '담은 품목이 없어요'; end if;
  if jsonb_array_length(p_items) > 200 then raise exception '한 번에 200품목까지 주문할 수 있어요'; end if;
  for it in select x from jsonb_array_elements(p_items) x loop
    v_qty := floor(coalesce((it->>'qty')::numeric, 0));
    if v_qty <= 0 then continue; end if;
    select * into p from public.products where id = it->>'product_id' and active;
    if not found then raise exception '판매하지 않는 품목이 있어요. 장바구니를 확인해 주세요.'; end if;
    v_pk := case when coalesce(it->>'pack', '') ~ '^\d{1,9}$' then (it->>'pack')::int else null end;
    v_step := greatest(coalesce(p.step, 1), 1);
    if v_pk is not null and v_pk > 1 and v_pk <> v_step then
      if not exists (select 1 from jsonb_array_elements(coalesce(p.packs, '[]'::jsonb)) e
                      where jsonb_typeof(e) = 'object' and e->>'q' ~ '^\d{1,9}$' and (e->>'q')::int = v_pk) then
        raise exception '판매하지 않는 포장이 있어요: %. 장바구니를 확인해 주세요.', p.name;
      end if;
      v_step := v_pk;
    end if;
    v_qty := ceil(v_qty / v_step) * v_step;
    v_pname := '';
    if v_step > 1 then
      select nullif(trim(e->>'n'), '') into v_pname from jsonb_array_elements(coalesce(p.packs, '[]'::jsonb)) e
       where jsonb_typeof(e) = 'object' and e->>'q' ~ '^\d{1,9}$' and (e->>'q')::int = v_step limit 1;
      if v_pname is null and v_step = greatest(coalesce(p.step, 1), 1) then v_pname := nullif(trim(p.pack_unit), ''); end if;
      v_pname := coalesce(v_pname, '포장');
    end if;
    v_sp := null;
    select price into v_sp from public.special_prices where account_id = v_acc and product_id = p.id;
    v_price := coalesce(v_sp, round(p.price * (1 - a.discount / 100)));
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'pid', p.id, 'code', p.code, 'std', p.std, 'name', p.name, 'spec', p.spec, 'unit', p.unit,
      'step', v_step, 'pack', v_pname,
      'qty', v_qty, 'oqty', v_qty, 'price', v_price));
    v_total := v_total + v_qty * v_price;
  end loop;
  if jsonb_array_length(v_lines) = 0 then raise exception '주문 수량을 입력해 주세요'; end if;
  loop
    v_no := 'W' || to_char(now() at time zone 'Asia/Seoul', 'YYMMDD') || '-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 4));
    exit when not exists (select 1 from public.orders where no = v_no);
    v_try := v_try + 1; if v_try > 10 then raise exception '주문번호를 만들지 못했어요. 다시 시도해 주세요.'; end if;
  end loop;
  insert into public.orders (no, account_id, cust_name, created_by, want_date, memo, lines, total, status, log)
  values (v_no, v_acc, a.name, (select auth.uid()), p_want_date, left(coalesce(p_memo, ''), 500), v_lines, v_total, '접수',
          jsonb_build_array(jsonb_build_object('s', '접수', 'at', now())))
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'no', v_no, 'total', v_total);
end $function$;

-- 새 주문 알림: 재고가 모자란 품목 수와 요청사항을 함께 보여요
create or replace function public._orders_notify()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare n int := coalesce(jsonb_array_length(new.lines), 0); v_items text; v_short int := 0;
begin
  v_items := coalesce(new.lines -> 0 ->> 'name', '주문') || case when n > 1 then ' 외 ' || (n - 1) || '품목' else '' end;
  if tg_op = 'INSERT' then
    select count(*) into v_short from jsonb_array_elements(coalesce(new.lines, '[]'::jsonb)) l
      join public.products p on p.id = l->>'pid'
     where p.soldout or (p.track and p.stock < coalesce((l->>'qty')::numeric, 0));
    perform public._notify('order_new', 'admin', new.account_id, '새 주문 · ' || new.cust_name,
      v_items || ' · ' || public._won(new.total)
        || case when new.want_date is not null then ' · 희망 ' || to_char(new.want_date, 'MM/DD') else '' end
        || case when v_short > 0 then ' · 재고 부족 ' || v_short || '품목' else '' end
        || case when coalesce(trim(new.memo), '') <> '' then ' · 요청: ' || left(trim(new.memo), 60) else '' end,
      '#orders', 'order-' || new.id, new.id::text);
    return new;
  end if;
  if new.status is not distinct from old.status then return new; end if;
  if new.status = '확인' and old.status = '접수' then
    perform public._notify('order_confirmed', 'account', new.account_id, '주문을 확인했어요', v_items || ' · 주문번호 ' || new.no, '#history', 'order-' || new.id, new.id::text);
  elsif new.status = '출고' then
    perform public._notify('order_shipped', 'account', new.account_id, '주문이 출고됐어요', v_items || ' · 주문번호 ' || new.no, '#history', 'order-' || new.id, new.id::text);
  elsif new.status = '완료' then
    perform public._notify('order_delivered', 'account', new.account_id, '배송이 완료됐어요', v_items || ' · 주문번호 ' || new.no, '#history', 'order-' || new.id, new.id::text);
  elsif new.status = '취소' then
    if new.cancelled_by = '거래처' then
      perform public._notify('order_cust_cancel', 'admin', new.account_id, '주문 취소 · ' || new.cust_name, v_items || ' · ' || new.no, '#orders', 'order-' || new.id, new.id::text);
    else
      perform public._notify('order_canceled', 'account', new.account_id, '주문이 취소됐어요',
        v_items || ' · 주문번호 ' || new.no || case when coalesce(new.admin_memo, '') <> '' then ' · ' || new.admin_memo else '' end, '#history', 'order-' || new.id, new.id::text);
    end if;
  end if;
  return new;
end $function$;

-- 품절 알림 문구: 이제 주문은 막히지 않아요
create or replace function public._stock_notify()
 returns trigger
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  if not new.track or not new.active then return new; end if;
  if coalesce(old.stock, 0) > 0 and coalesce(new.stock, 0) <= 0 then
    perform public._notify('stock_low', 'admin', null, '품절 · ' || new.name, '재고가 0이 됐어요. 거래처 화면에 품절 문구가 보이고, 주문은 받아요.', '#stock', 'stock-' || new.id, new.id);
  elsif coalesce(new.safety, 0) > 0 and coalesce(old.stock, 0) >= new.safety and coalesce(new.stock, 0) < new.safety and coalesce(new.stock, 0) > 0 then
    perform public._notify('stock_low', 'admin', null, '재고 부족 · ' || new.name,
      '남은 재고 ' || to_char(new.stock, 'FM999,999,990') || coalesce(new.unit, '') || ' (안전재고 ' || to_char(new.safety, 'FM999,999,990') || ')', '#stock', 'stock-' || new.id, new.id);
  end if;
  return new;
end $function$;

-- ===== 2단계: 새 화면(app.js v16) 배포 뒤 적용 (마이그레이션 stock_private_backorder_b) =====
-- 상품 열을 새로 만들면 거래처가 읽어야 하는 열인지 보고 아래 grant 에 더해 주세요 (안 더하면 select('*') 대신 쓰는 PCOLS 에서도 빼야 해요)
revoke select on public.products from anon, authenticated;
grant select (id, kind, grp, code, std, name, spec, maker, unit, step, base_price, price, track, active, updated_at,
              soldout, pack_unit, pack_info, packs, out_label, in_stock) on public.products to anon, authenticated;
