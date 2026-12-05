-- 포장 단위 주문 (2026-12)
-- step      : 포장 하나에 든 판매단위 수량 (예: 300정/병이면 300). 2 이상이면 거래처는 포장 개수로 주문
-- pack_unit : 포장 이름 (병·상자·박스)
-- pack_info : 식약처 허가정보 포장단위 원문 (관리자 참고용)
-- 주문·출고·정산은 지금처럼 판매단위 수량(정·캡슐·mL)과 판매단위 단가로 저장해요.

alter table public.products add column if not exists pack_unit text not null default '';
alter table public.products add column if not exists pack_info text not null default '';
comment on column public.products.step is '포장 하나에 든 판매단위 수량. 2 이상이면 거래처는 포장 개수로 주문';
comment on column public.products.pack_unit is '포장 이름 (병·상자·박스)';
comment on column public.products.pack_info is '식약처 허가정보 포장단위 원문 (참고용)';

-- 주문 접수: 수량을 포장 수량의 배수로 올림하고, 주문 줄에 그때의 포장 정보(step·pack)를 남겨요
create or replace function public.place_order(p_items jsonb, p_want_date date default null::date, p_memo text default ''::text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  v_acc uuid := public.my_account();
  a public.accounts%rowtype;
  it jsonb; p public.products%rowtype; v_qty numeric; v_price numeric; v_sp numeric; v_step int;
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
    if not public._orderable(p) then raise exception '품절된 품목이 있어요: %. 장바구니에서 빼고 다시 주문해 주세요.', p.name; end if;
    v_step := greatest(coalesce(p.step, 1), 1);
    v_qty := ceil(v_qty / v_step) * v_step;
    v_sp := null;
    select price into v_sp from public.special_prices where account_id = v_acc and product_id = p.id;
    v_price := coalesce(v_sp, round(p.price * (1 - a.discount / 100)));
    v_lines := v_lines || jsonb_build_array(jsonb_build_object(
      'pid', p.id, 'code', p.code, 'std', p.std, 'name', p.name, 'spec', p.spec, 'unit', p.unit,
      'step', v_step, 'pack', case when v_step > 1 then coalesce(nullif(p.pack_unit, ''), '포장') else '' end,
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
