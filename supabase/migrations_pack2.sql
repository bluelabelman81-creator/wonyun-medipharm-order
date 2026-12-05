-- 포장 여러 개 주문 (2026-12)
-- 다른 의약품 주문 사이트처럼 한 품목에 포장을 여러 개 두고(예: 30정(병)·300정(병)) 거래처가 골라 주문해요.
-- packs : 파는 포장 목록 [{"q": 포장 하나에 든 판매단위 수량, "n": 포장 이름(병·PTP·상자·박스)}]
-- step·pack_unit 은 처음 보일(기본) 포장이에요. packs 가 비어 있고 step 이 2 이상이면 그 포장 하나만 팔아요.
-- 주문·출고·정산은 지금처럼 판매단위 수량(정·캡슐·mL)과 판매단위 단가로 저장해요.

alter table public.products add column if not exists packs jsonb not null default '[]'::jsonb;
comment on column public.products.packs is '파는 포장 목록 [{q: 포장 하나에 든 판매단위 수량, n: 포장 이름}]. step·pack_unit 은 기본 포장';

-- 주문 접수: 거래처가 고른 포장(pack)이 파는 포장인지 확인하고, 수량을 그 포장의 배수로 올림해요.
-- pack 을 보내지 않으면(예전 화면) 기본 포장으로 계산해요.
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
    if not public._orderable(p) then raise exception '품절된 품목이 있어요: %. 장바구니에서 빼고 다시 주문해 주세요.', p.name; end if;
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
