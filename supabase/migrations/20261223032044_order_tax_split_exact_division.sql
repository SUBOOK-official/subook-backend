-- 과세·면세 구분: 나눗셈을 정수 몫으로 (2026-12-23)
--
-- 20261223025703은 과세 비율을 소수(numeric)로 먼저 구한 뒤 금액에 곱하고 버렸다.
-- 비율이 순환소수(예: 1/3)이면 곱한 값이 99,999.999…가 되어, 정확히 나누어떨어지는 금액에서
-- 과세분이 1원 적게 나올 수 있다. 곱셈을 먼저 하고 정수 몫(div)으로 나눠 그 가능성을 없앤다.
-- 계산 기준과 결과 형식은 그대로다(대표 확인 예시 금액 동일).
--
-- 비파괴: 함수 재정의와, 이 마이그레이션으로 쓰는 곳이 없어지는 보조 함수 1개 정리뿐.
-- (product_tax_rules에 규칙이 아직 없어 지금까지 만들어진 주문의 구분 값에는 영향이 없다)

begin;

-- 금액 p_amount 중 과세분(부가세 포함, 원 단위 버림).
--   과세분 = ⌊ 금액 × (판매가 − 별도 면세 금액) × 굿즈 원가×1.1 ÷ ( 판매가 × (교재 원가 + 굿즈 원가×1.1) ) ⌋
--   ×1.1 대신 분자·분모에 10을 곱해(굿즈×11, 교재×10) 정확한 수로만 계산한다.
create or replace function public.product_taxable_amount(
  p_amount integer,
  p_price integer,
  p_taxable_cost numeric,
  p_tax_free_cost numeric,
  p_tax_free_extra integer default 0
) returns integer
language sql
immutable
set search_path = ''
as $$
  select case
    when coalesce(p_amount, 0) <= 0 or coalesce(p_price, 0) <= 0 or coalesce(p_taxable_cost, 0) <= 0 then 0
    else div(
      p_amount::numeric * greatest(p_price - coalesce(p_tax_free_extra, 0), 0) * (p_taxable_cost * 11),
      p_price::numeric * (coalesce(p_tax_free_cost, 0) * 10 + p_taxable_cost * 11)
    )::integer
  end
$$;

create or replace function public.compute_order_tax_split(
  p_book_ids bigint[],
  p_coupon_book_ids bigint[],
  p_coupon_discount integer,
  p_points integer,
  p_shipping_fee integer
) returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_count integer := coalesce(array_length(p_book_ids, 1), 0);
  v_coupon integer := greatest(coalesce(p_coupon_discount, 0), 0);
  v_points integer := greatest(coalesce(p_points, 0), 0);
  v_fee integer := greatest(coalesce(p_shipping_fee, 0), 0);
  v_idx integer;
  v_book record;
  v_rule record;
  v_prices integer[] := '{}'::integer[];
  -- 품목별 규칙(없으면 과세 원가 0 = 전액 면세)
  v_taxable_costs numeric[] := '{}'::numeric[];
  v_tax_free_costs numeric[] := '{}'::numeric[];
  v_extras integer[] := '{}'::integer[];
  v_in_scope boolean[] := '{}'::boolean[];
  v_scope_total bigint := 0;
  v_scope_cum bigint := 0;
  v_net1 integer[] := '{}'::integer[];
  v_net1_total bigint := 0;
  v_net1_cum bigint := 0;
  v_alloc integer;
  v_net integer;
  v_taxable integer;
  v_items jsonb := '[]'::jsonb;
  v_goods_net bigint := 0;
  v_goods_taxable bigint := 0;
  v_list_total bigint := 0;
  v_list_taxable bigint := 0;
  v_ship_taxable integer := 0;
  v_total bigint;
  v_taxable_total bigint;
  v_vat integer;
begin
  if v_count = 0 then
    return null;
  end if;

  for v_idx in 1..v_count loop
    select coalesce(b.price, 0) as price, b.product_id, coalesce(b.option, '') as option_label
      into v_book
      from public.books b
     where b.id = p_book_ids[v_idx];
    if not found then
      raise exception 'Book % not found', p_book_ids[v_idx];
    end if;

    -- 옵션에 딱 맞는 규칙이 우선, 없으면 상품 공통 규칙('')
    select r.taxable_cost, r.tax_free_cost, r.tax_free_extra
      into v_rule
      from public.product_tax_rules r
     where r.product_id = v_book.product_id
       and r.option_label in (v_book.option_label, '')
     order by (r.option_label = v_book.option_label) desc
     limit 1;

    v_prices := v_prices || v_book.price;
    if found then
      v_taxable_costs := v_taxable_costs || v_rule.taxable_cost;
      v_tax_free_costs := v_tax_free_costs || v_rule.tax_free_cost;
      v_extras := v_extras || v_rule.tax_free_extra;
    else
      v_taxable_costs := v_taxable_costs || 0::numeric;
      v_tax_free_costs := v_tax_free_costs || 0::numeric;
      v_extras := v_extras || 0;
    end if;
    v_in_scope := v_in_scope || (p_book_ids[v_idx] = any(coalesce(p_coupon_book_ids, '{}'::bigint[])));
    if v_in_scope[v_idx] then
      v_scope_total := v_scope_total + v_book.price;
    end if;
  end loop;

  -- 쿠폰: 할인 대상 교재의 할인 전 금액 비율로 나눈다(누적 방식 — 합이 정확히 쿠폰액)
  v_coupon := least(v_coupon, v_scope_total)::integer;
  for v_idx in 1..v_count loop
    v_alloc := 0;
    if v_in_scope[v_idx] and v_coupon > 0 and v_scope_total > 0 then
      v_alloc := (div(v_coupon::numeric * (v_scope_cum + v_prices[v_idx]), v_scope_total::numeric)
                - div(v_coupon::numeric * v_scope_cum, v_scope_total::numeric))::integer;
      v_scope_cum := v_scope_cum + v_prices[v_idx];
    end if;
    v_net1 := v_net1 || (v_prices[v_idx] - v_alloc);
    v_net1_total := v_net1_total + (v_prices[v_idx] - v_alloc);
  end loop;

  -- 포인트: 쿠폰 차감 후 금액 비율로 전 품목에 나눈다
  v_points := least(v_points, v_net1_total)::integer;
  for v_idx in 1..v_count loop
    v_alloc := 0;
    if v_points > 0 and v_net1_total > 0 then
      v_alloc := (div(v_points::numeric * (v_net1_cum + v_net1[v_idx]), v_net1_total::numeric)
                - div(v_points::numeric * v_net1_cum, v_net1_total::numeric))::integer;
      v_net1_cum := v_net1_cum + v_net1[v_idx];
    end if;
    v_net := v_net1[v_idx] - v_alloc;
    -- 과세분(부가세 포함)은 원 단위에서 버린다
    v_taxable := public.product_taxable_amount(
      v_net, v_prices[v_idx], v_taxable_costs[v_idx], v_tax_free_costs[v_idx], v_extras[v_idx]);
    v_goods_net := v_goods_net + v_net;
    v_goods_taxable := v_goods_taxable + v_taxable;
    v_list_total := v_list_total + v_prices[v_idx];
    v_list_taxable := v_list_taxable + public.product_taxable_amount(
      v_prices[v_idx], v_prices[v_idx], v_taxable_costs[v_idx], v_tax_free_costs[v_idx], v_extras[v_idx]);
    v_items := v_items || jsonb_build_object(
      'book_id', p_book_ids[v_idx],
      'price', v_prices[v_idx],
      'net_amount', v_net,
      'taxable_amount', v_taxable,
      'tax_free_amount', v_net - v_taxable
    );
  end loop;

  -- 배송비: 할인 후 상품의 과세·면세 비율로 나눈다. 상품 결제액이 0원이면 할인 전 비율.
  if v_fee > 0 then
    if v_goods_net > 0 then
      v_ship_taxable := div(v_fee::numeric * v_goods_taxable, v_goods_net::numeric)::integer;
    elsif v_list_total > 0 then
      v_ship_taxable := div(v_fee::numeric * v_list_taxable, v_list_total::numeric)::integer;
    end if;
  end if;

  v_total := v_goods_net + v_fee;
  v_taxable_total := v_goods_taxable + v_ship_taxable;
  -- 부가세 = 과세분 ÷ 11 반올림 (= ⌊(2×과세분 + 11) ÷ 22⌋)
  v_vat := div((2 * v_taxable_total + 11)::numeric, 22::numeric)::integer;

  return jsonb_build_object(
    'total_amount', v_total,
    'tax_free_amount', v_total - v_taxable_total,
    'taxable_amount', v_taxable_total,
    'taxable_supply_amount', v_taxable_total - v_vat,
    'vat_amount', v_vat,
    'shipping_fee', v_fee,
    'shipping_taxable_amount', v_ship_taxable,
    'shipping_tax_free_amount', v_fee - v_ship_taxable,
    'items', v_items
  );
end;
$$;

create or replace function subook_refund_internal.refund_tax_free_portion(
  p_order_id bigint,
  p_item_ids bigint[],
  p_amount integer
) returns integer
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_order record;
  v_base integer;
  v_remaining integer;
  v_remaining_tax_free integer;
  v_remaining_taxable integer;
  v_net bigint;
  v_taxable bigint;
  v_tax_free integer;
begin
  select o.total_amount, coalesce(o.refunded_amount, 0) as refunded_amount,
         o.tax_free_amount, o.pg_tax_free_amount,
         coalesce(o.refunded_tax_free_amount, 0) as refunded_tax_free_amount
    into v_order
    from public.orders o
   where o.id = p_order_id;
  if not found then
    return null;
  end if;

  v_base := coalesce(v_order.pg_tax_free_amount, v_order.tax_free_amount);
  if v_base is null or p_amount is null or p_amount <= 0 then
    return null;
  end if;

  v_remaining := coalesce(v_order.total_amount, 0) - v_order.refunded_amount;
  v_remaining_tax_free := greatest(least(v_base - v_order.refunded_tax_free_amount, v_remaining), 0);
  v_remaining_taxable := greatest(v_remaining - v_remaining_tax_free, 0);

  if p_amount >= v_remaining then
    return v_remaining_tax_free;
  end if;

  select coalesce(sum(oi.tax_free_amount + oi.taxable_amount), 0), coalesce(sum(oi.taxable_amount), 0)
    into v_net, v_taxable
    from public.order_items oi
   where oi.order_id = p_order_id
     and oi.id = any(coalesce(p_item_ids, '{}'::bigint[]))
     and oi.tax_free_amount is not null
     and oi.taxable_amount is not null;

  if v_net > 0 then
    v_tax_free := p_amount - div(p_amount::numeric * v_taxable, v_net::numeric)::integer;
  elsif coalesce(v_order.total_amount, 0) > 0 then
    v_tax_free := p_amount
      - div(p_amount::numeric * greatest(v_order.total_amount - v_base, 0), v_order.total_amount::numeric)::integer;
  else
    v_tax_free := p_amount;
  end if;

  v_tax_free := least(v_tax_free, v_remaining_tax_free, p_amount);
  v_tax_free := greatest(v_tax_free, p_amount - v_remaining_taxable, 0);
  return v_tax_free;
end;
$$;

-- 소수 비율 함수는 위 재정의로 쓰는 곳이 없어졌다(같은 날 20261223025703에서 만든 보조 함수)
drop function if exists public.product_taxable_ratio(integer, numeric, numeric, integer);

revoke all on function public.product_taxable_amount(integer, integer, numeric, numeric, integer) from public, anon, authenticated;
grant execute on function public.product_taxable_amount(integer, integer, numeric, numeric, integer) to service_role;

commit;
