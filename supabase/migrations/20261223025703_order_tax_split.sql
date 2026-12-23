-- 주문 과세·면세 구분 (2026-12-23)
--
-- 배경: 2026-12-11 일반과세자로 재등록. 자체 학습지 세트(일성월심)는 면세(교재)와 과세(굿즈)가
--   한 가격에 섞여 있어, 결제·환불마다 면세 금액을 정확히 남기고 PG(나이스페이 taxFreeAmt)에 전달해야 한다.
--
-- 기준(대표 확인 2026-12-23):
--   · 중고 교재 주문: 쿠폰 차감 후 배송비까지 더한 실결제액 전부 면세.
--   · 세트: 과세 비율 = 굿즈 원가×1.1 ÷ (교재 원가 + 굿즈 원가×1.1). 결제액 × 비율을 원 단위에서 버린 값이
--     과세분(부가세 포함), 나머지가 면세. 별도 옵션으로 붙는 면세 금액(수학 도착편 15,000원 등)은 먼저 뺀다.
--     예) 기본 세트 259,000원(굿즈 17,498 / 교재 57,657.6) → 면세 194,178 + 과세 58,929 + 부가세 5,893
--   · 배송비: 할인 후 상품의 과세·면세 비율로 나눈다(세무사 최종 확인 전 — 바뀌면 이 함수만 고친다).
--   · 쿠폰: 할인 대상 교재의 할인 전 금액 비율로 나눈다. 포인트: 쿠폰 차감 후 금액 비율로 전 품목에 나눈다.
--
-- 비파괴: 새 테이블·새 컬럼·함수 재정의뿐. 기존 주문의 새 컬럼은 null(구분 기록 없음)로 남는다.
-- 재정의 함수는 운영 정의에 구분 처리만 덧붙였다(권한은 CREATE OR REPLACE로 승계).

begin;

-- ── 1) 상품별 과세·면세 원가 ─────────────────────────────────────────────
-- 규칙이 없는 상품은 전액 면세(교재). option_label ''는 그 상품의 모든 옵션에 적용.
create table if not exists public.product_tax_rules (
  product_id bigint not null references public.products(id) on delete cascade,
  option_label text not null default '',
  taxable_cost numeric(12,2) not null check (taxable_cost >= 0),
  tax_free_cost numeric(12,2) not null check (tax_free_cost >= 0),
  tax_free_extra integer not null default 0 check (tax_free_extra >= 0),
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid,
  primary key (product_id, option_label),
  constraint product_tax_rules_cost_positive check (taxable_cost + tax_free_cost > 0)
);

comment on table public.product_tax_rules is '상품별 과세·면세 원가. 없으면 전액 면세';
comment on column public.product_tax_rules.taxable_cost is '과세 구성품(굿즈) 원가 — 부가세 제외';
comment on column public.product_tax_rules.tax_free_cost is '면세 구성품(교재) 원가';
comment on column public.product_tax_rules.tax_free_extra is '판매가 중 통째로 면세인 금액(별도 옵션가 등). 비율은 이 금액을 뺀 나머지에 적용';

alter table public.product_tax_rules enable row level security;
revoke all on table public.product_tax_rules from public, anon, authenticated;
grant select on table public.product_tax_rules to authenticated;

drop policy if exists product_tax_rules_admin_select on public.product_tax_rules;
create policy product_tax_rules_admin_select on public.product_tax_rules
  for select to authenticated using (public.is_admin_user());

-- ── 2) 주문·품목에 결제 당시 구분을 남기는 칸 ─────────────────────────────────
alter table public.orders
  add column if not exists tax_free_amount integer,
  add column if not exists taxable_supply_amount integer,
  add column if not exists vat_amount integer,
  add column if not exists pg_tax_free_amount integer,
  add column if not exists refunded_tax_free_amount integer not null default 0;

comment on column public.orders.tax_free_amount is '결제 총액 중 면세 금액(배송비 몫 포함). null=구분 기록 없음(2026-12-23 이전 주문)';
comment on column public.orders.taxable_supply_amount is '결제 총액 중 과세 공급가액';
comment on column public.orders.vat_amount is '결제 총액 중 부가세. 면세+공급가액+부가세=total_amount';
comment on column public.orders.pg_tax_free_amount is 'PG 결제창에 보낸 면세 금액(taxFreeAmt). null=보내지 않은 결제';
comment on column public.orders.refunded_tax_free_amount is '환불 누계(refunded_amount) 중 면세 금액';

alter table public.order_items
  add column if not exists tax_free_amount integer,
  add column if not exists taxable_amount integer;

comment on column public.order_items.tax_free_amount is '이 품목 실결제액(쿠폰·포인트 차감 후) 중 면세 금액';
comment on column public.order_items.taxable_amount is '이 품목 실결제액 중 과세 금액(부가세 포함)';

-- ── 3) 계산 함수 ────────────────────────────────────────────────────
-- 판매가 중 과세(부가세 포함) 비율
create or replace function public.product_taxable_ratio(
  p_price integer,
  p_taxable_cost numeric,
  p_tax_free_cost numeric,
  p_tax_free_extra integer default 0
) returns numeric
language sql
immutable
set search_path = ''
as $$
  select case
    when coalesce(p_price, 0) <= 0 or coalesce(p_taxable_cost, 0) <= 0 then 0::numeric
    else greatest(p_price - coalesce(p_tax_free_extra, 0), 0)::numeric / p_price
         * (p_taxable_cost * 1.1) / (coalesce(p_tax_free_cost, 0) + p_taxable_cost * 1.1)
  end
$$;

-- 주문 한 건의 구분. 책 순서대로 품목별 금액과 합계를 돌려준다(쓰기 없음).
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
  v_ratios numeric[] := '{}'::numeric[];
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
  v_list_taxable numeric := 0;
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
      v_ratios := v_ratios || public.product_taxable_ratio(
        v_book.price, v_rule.taxable_cost, v_rule.tax_free_cost, v_rule.tax_free_extra);
    else
      v_ratios := v_ratios || 0::numeric;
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
      v_alloc := (floor(v_coupon::numeric * (v_scope_cum + v_prices[v_idx]) / v_scope_total)
                - floor(v_coupon::numeric * v_scope_cum / v_scope_total))::integer;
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
      v_alloc := (floor(v_points::numeric * (v_net1_cum + v_net1[v_idx]) / v_net1_total)
                - floor(v_points::numeric * v_net1_cum / v_net1_total))::integer;
      v_net1_cum := v_net1_cum + v_net1[v_idx];
    end if;
    v_net := v_net1[v_idx] - v_alloc;
    -- 과세분(부가세 포함)은 원 단위에서 버린다
    v_taxable := floor(v_net::numeric * v_ratios[v_idx])::integer;
    v_goods_net := v_goods_net + v_net;
    v_goods_taxable := v_goods_taxable + v_taxable;
    v_list_total := v_list_total + v_prices[v_idx];
    v_list_taxable := v_list_taxable + v_prices[v_idx] * v_ratios[v_idx];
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
      v_ship_taxable := floor(v_fee::numeric * v_goods_taxable / v_goods_net)::integer;
    elsif v_list_total > 0 then
      v_ship_taxable := floor(v_fee::numeric * v_list_taxable / v_list_total)::integer;
    end if;
  end if;

  v_total := v_goods_net + v_fee;
  v_taxable_total := v_goods_taxable + v_ship_taxable;
  v_vat := round(v_taxable_total / 11.0)::integer;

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

-- 환불액 중 면세 몫. 기준 면세액 = PG에 보낸 값(없으면 주문 기록). 구분 기록이 없으면 null.
--   · 남은 전액 환불이면 남은 면세액 전부
--   · 아니면 선택 품목의 결제 당시 과세 비율로 나누고, 남은 면세·과세 한도 안으로 맞춘다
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
    v_tax_free := p_amount - floor(p_amount::numeric * v_taxable / v_net)::integer;
  elsif coalesce(v_order.total_amount, 0) > 0 then
    v_tax_free := p_amount - floor(p_amount::numeric * (v_order.total_amount - v_base) / v_order.total_amount)::integer;
  else
    v_tax_free := p_amount;
  end if;

  v_tax_free := least(v_tax_free, v_remaining_tax_free, p_amount);
  v_tax_free := greatest(v_tax_free, p_amount - v_remaining_taxable, 0);
  return v_tax_free;
end;
$$;

-- ── 4) 주문 생성: 견적·주문·품목에 구분을 남긴다 (운영 정의에 구분만 추가) ─────────────
CREATE OR REPLACE FUNCTION public.create_order_core(p_user_id uuid, p_book_ids bigint[], p_quantities integer[], p_shipping_recipient_name text, p_shipping_recipient_phone text, p_shipping_postal_code text, p_shipping_address_line1 text, p_shipping_address_line2 text, p_shipping_memo text, p_payment_method text DEFAULT 'bank_transfer'::text, p_member_coupon_id bigint DEFAULT NULL::bigint, p_refund_bank text DEFAULT NULL::text, p_refund_account_number text DEFAULT NULL::text, p_refund_account_holder text DEFAULT NULL::text, p_order_number text DEFAULT NULL::text, p_validate_only boolean DEFAULT false, p_is_guest boolean DEFAULT false, p_points_amount integer DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_user_id uuid;
  v_blocked boolean;
  v_phone_digits text;
  v_order_id bigint;
  v_order_number text;
  v_subtotal integer := 0;
  v_shipping_fee integer := 3000;
  v_discount integer := 0;
  v_scope_subtotal integer := 0;
  v_scope_count integer := 0;
  v_total_amount integer;
  v_item_count integer;
  v_idx integer;
  v_book record;
  v_product_cover text;
  v_member_coupon record;
  v_coupon record;
  v_used_count integer;
  v_free_shipping_threshold integer := 50000;
  v_active_count integer;
  v_is_free_shipping_coupon boolean := false;
  v_remote_surcharge integer := 0;
  v_points integer := greatest(coalesce(p_points_amount, 0), 0);
  v_policy jsonb := public.point_policy();
  v_balance integer := 0;
  v_points_cap integer := 0;
  v_coupon_book_ids bigint[] := '{}'::bigint[];
  v_tax jsonb;
begin
  v_user_id := p_user_id;

  if p_is_guest then
    -- 게스트 경로: user_id 없이 진행. 호출자는 게스트 전용 RPC뿐.
    if v_user_id is not null then
      raise exception 'Guest order must not carry a user id';
    end if;
    if p_member_coupon_id is not null then
      raise exception '비회원 주문에는 쿠폰을 사용할 수 없습니다.';
    end if;
    if v_points > 0 then
      raise exception '비회원 주문에는 포인트를 사용할 수 없습니다.';
    end if;
    if nullif(btrim(coalesce(p_shipping_recipient_name, '')), '') is null then
      raise exception '주문자 이름을 입력해 주세요.';
    end if;
    v_phone_digits := regexp_replace(coalesce(p_shipping_recipient_phone, ''), '\D', '', 'g');
    if length(v_phone_digits) < 9 or length(v_phone_digits) > 11 then
      raise exception '휴대폰 번호를 정확히 입력해 주세요.';
    end if;

    -- 차단 회원의 게스트 우회 방어 (전화번호 대조 — best effort).
    select exists (
      select 1
      from public.member_profiles mp
      where coalesce(mp.is_blocked, false)
        and nullif(regexp_replace(coalesce(mp.phone, ''), '\D', '', 'g'), '') = v_phone_digits
    ) into v_blocked;
    if coalesce(v_blocked, false) then
      raise exception '주문을 진행할 수 없습니다. 고객센터로 문의해 주세요.';
    end if;
  else
    -- 회원 경로 (재정의 시에도 유지 필수)
    if v_user_id is null then
      raise exception 'Authentication required';
    end if;

    -- 차단 회원 가드 — service_role(finalize) 경로에서도 동작하도록 user_id 명시 조회
    select coalesce(mp.is_blocked, false) into v_blocked
    from public.member_profiles mp
    where mp.user_id = v_user_id;
    if coalesce(v_blocked, false) then
      raise exception '계정이 차단되어 해당 작업을 수행할 수 없습니다.';
    end if;
  end if;

  v_item_count := array_length(p_book_ids, 1);
  if v_item_count is null or v_item_count = 0 then
    raise exception 'At least one item is required';
  end if;
  if array_length(p_quantities, 1) <> v_item_count then
    raise exception 'book_ids and quantities must have same length';
  end if;

  for v_idx in 1..v_item_count loop
    if coalesce(p_quantities[v_idx], 0) <> 1 then
      raise exception '교재 한 권만 주문할 수 있습니다. (book_id=%, quantity=%)',
        p_book_ids[v_idx], p_quantities[v_idx];
    end if;

    select * into v_book from public.books
    where id = p_book_ids[v_idx] and status = 'on_sale' and is_public = true
    for update;
    if v_book is null then
      raise exception 'Book % is not available', p_book_ids[v_idx];
    end if;

    select count(*) into v_active_count
    from public.order_items oi
    inner join public.orders o on o.id = oi.order_id
    where oi.book_id = v_book.id
      and oi.refunded_at is null
      and o.status not in ('cancelled', 'refunded');
    if v_active_count > 0 then
      raise exception 'Book % is already reserved by another order', v_book.id;
    end if;

    v_subtotal := v_subtotal + coalesce(v_book.price, 0);
  end loop;

  if v_subtotal >= v_free_shipping_threshold then
    v_shipping_fee := 0;
  end if;

  if p_member_coupon_id is not null then
    select * into v_member_coupon
    from public.member_coupons
    where id = p_member_coupon_id and user_id = v_user_id
    for update;
    if not found then
      raise exception '선택한 쿠폰을 찾을 수 없습니다.';
    end if;
    if v_member_coupon.status <> 'available' then
      raise exception '사용 가능한 쿠폰이 아닙니다.';
    end if;
    if v_member_coupon.expires_at is not null and v_member_coupon.expires_at < now() then
      raise exception '만료된 쿠폰입니다.';
    end if;

    select * into v_coupon from public.coupons where id = v_member_coupon.coupon_id;
    if not v_coupon.is_active then
      raise exception '비활성된 쿠폰입니다.';
    end if;
    v_scope_subtotal := v_subtotal;
    v_coupon_book_ids := p_book_ids;
    if v_coupon.scope_brand is not null or v_coupon.scope_subject is not null then
      select coalesce(sum(b.price), 0), count(*), coalesce(array_agg(b.id), '{}'::bigint[])
        into v_scope_subtotal, v_scope_count, v_coupon_book_ids
      from public.books b
      where b.id = any(p_book_ids)
        and (v_coupon.scope_brand is null or b.brand = v_coupon.scope_brand)
        and (v_coupon.scope_subject is null or b.subject = v_coupon.scope_subject);
      if v_scope_count = 0 then
        raise exception '이 쿠폰은 % 교재에만 사용할 수 있습니다.',
          concat_ws(' · ', v_coupon.scope_brand, v_coupon.scope_subject);
      end if;
    end if;
    if v_coupon.min_order_amount > v_scope_subtotal then
      raise exception '쿠폰 적용 대상 교재의 최소 주문 금액(%원)을 만족하지 않습니다.', v_coupon.min_order_amount;
    end if;

    if v_coupon.usage_limit_per_user is not null then
      select count(*) into v_used_count from public.member_coupons mc2
      where mc2.user_id = v_user_id
        and mc2.coupon_id = v_coupon.id
        and mc2.status = 'used';
      if v_used_count >= v_coupon.usage_limit_per_user then
        raise exception '쿠폰 사용 한도를 초과했습니다.';
      end if;
    end if;

    if v_coupon.discount_type = 'fixed' then
      v_discount := least(v_coupon.discount_value, v_scope_subtotal);
    elsif v_coupon.discount_type = 'percentage' then
      v_discount := (v_scope_subtotal * v_coupon.discount_value) / 100;
      if v_coupon.max_discount_amount is not null then
        v_discount := least(v_discount, v_coupon.max_discount_amount);
      end if;
    elsif v_coupon.discount_type = 'free_shipping' then
      if v_subtotal >= v_free_shipping_threshold then
        raise exception '이 쿠폰은 무료배송 조건을 이미 충족한 주문엔 사용할 수 없습니다.';
      end if;
      v_discount := v_shipping_fee;
      v_shipping_fee := 0;
      v_is_free_shipping_coupon := true;
    end if;
  end if;

  -- 포인트 사용 검증 (회원 전용) — 정책: 1,000P 이상 보유 · 상품금액 15,000원 이상 · 상품금액 20%까지
  if v_points > 0 then
    v_balance := public.get_point_balance(v_user_id);
    if v_balance < (v_policy->>'min_balance_to_use')::integer then
      raise exception '포인트는 %P 이상 보유 시 사용할 수 있어요.', (v_policy->>'min_balance_to_use')::integer;
    end if;
    if v_points > v_balance then
      raise exception '보유 포인트(%P)보다 많이 사용할 수 없어요.', v_balance;
    end if;
    if v_subtotal < (v_policy->>'min_order_subtotal')::integer then
      raise exception '포인트는 상품금액 %원 이상 주문에서 사용할 수 있어요.', (v_policy->>'min_order_subtotal')::integer;
    end if;
    v_points_cap := floor(v_subtotal * (v_policy->>'max_use_ratio')::numeric)::integer;
    if v_is_free_shipping_coupon then
      v_points_cap := least(v_points_cap, v_subtotal);
    else
      v_points_cap := least(v_points_cap, greatest(v_subtotal - v_discount, 0));
    end if;
    if v_points > v_points_cap then
      raise exception '포인트는 이 주문에서 최대 %P까지 사용할 수 있어요.', v_points_cap;
    end if;
  end if;

  -- 제주·도서산간 추가비 — 무료배송(임계·쿠폰) 처리 "이후" 가산
  v_remote_surcharge := public.get_remote_area_surcharge(p_shipping_postal_code);
  v_shipping_fee := v_shipping_fee + v_remote_surcharge;

  if v_is_free_shipping_coupon then
    v_total_amount := v_subtotal + v_shipping_fee - v_points;
  else
    v_total_amount := v_subtotal + v_shipping_fee - v_discount - v_points;
  end if;
  if v_total_amount < 0 then v_total_amount := 0; end if;

  -- 과세·면세 구분 (2026-12-23). 쿠폰은 할인 대상 교재에, 포인트는 전 품목에 나눠 뺀 뒤 계산한다.
  -- 계산이 실패하거나 합계가 주문 금액과 다르면 구분 없이(null) 진행한다 — 주문·결제를 막지 않는다.
  begin
    v_tax := public.compute_order_tax_split(
      p_book_ids,
      v_coupon_book_ids,
      case when v_is_free_shipping_coupon then 0 else coalesce(v_discount, 0) end,
      v_points,
      v_shipping_fee
    );
    if v_tax is null or (v_tax->>'total_amount')::bigint <> v_total_amount then
      v_tax := null;
    end if;
  exception when others then
    v_tax := null;
  end;

  -- 검증 전용 모드: 어떤 쓰기도 없이 금액 견적만 반환 (결제 세션 생성용)
  if p_validate_only then
    return jsonb_build_object(
      'order_id', null,
      'order_number', null,
      'total_amount', v_total_amount,
      'subtotal', v_subtotal,
      'shipping_fee', v_shipping_fee,
      'remote_area_surcharge', v_remote_surcharge,
      'discount_amount', coalesce(v_discount, 0),
      'coupon_discount_amount', coalesce(v_discount, 0),
      'points_used', v_points,
      'tax_free_amount', (v_tax->>'tax_free_amount')::integer,
      'taxable_supply_amount', (v_tax->>'taxable_supply_amount')::integer,
      'vat_amount', (v_tax->>'vat_amount')::integer
    );
  end if;

  v_order_number := coalesce(
    nullif(btrim(coalesce(p_order_number, '')), ''),
    case when p_is_guest
      then public.generate_guest_order_number()
      else public.generate_order_number()
    end
  );

  insert into public.orders (
    user_id, order_number, status,
    shipping_recipient_name, shipping_recipient_phone,
    shipping_postal_code, shipping_address_line1, shipping_address_line2, shipping_memo,
    payment_method, payment_status,
    subtotal, shipping_fee, discount_amount, total_amount, item_count,
    auto_confirm_at,
    applied_member_coupon_id, coupon_discount_amount,
    refund_bank_name, refund_account_number, refund_account_holder,
    guest_terms_agreed_at,
    points_used,
    tax_free_amount, taxable_supply_amount, vat_amount
  ) values (
    v_user_id, v_order_number, 'pending',
    p_shipping_recipient_name, p_shipping_recipient_phone,
    p_shipping_postal_code, p_shipping_address_line1, p_shipping_address_line2, p_shipping_memo,
    p_payment_method, 'pending',
    v_subtotal, v_shipping_fee, coalesce(v_discount, 0), v_total_amount, v_item_count,
    null,
    p_member_coupon_id,
    coalesce(v_discount, 0),
    nullif(btrim(coalesce(p_refund_bank, '')), ''),
    nullif(regexp_replace(coalesce(p_refund_account_number, ''), '[^0-9]', '', 'g'), ''),
    nullif(btrim(coalesce(p_refund_account_holder, '')), ''),
    case when p_is_guest then now() else null end,
    v_points,
    (v_tax->>'tax_free_amount')::integer,
    (v_tax->>'taxable_supply_amount')::integer,
    (v_tax->>'vat_amount')::integer
  ) returning id into v_order_id;

  -- 구분을 남기지 못한 주문은 운영 채널에 알린다(알림 실패는 무시)
  if v_tax is null then
    begin
      perform public.notify_ops_slack(
        format('과세·면세 구분 없이 만들어진 주문: %s (%s원) — 계산 확인 필요', v_order_number, v_total_amount)
      );
    exception when others then
      null;
    end;
  end if;

  for v_idx in 1..v_item_count loop
    select * into v_book from public.books where id = p_book_ids[v_idx];

    -- cover_image_url fallback — 식스샵 import 책은 products.cover_image_url에만 cover가 있음
    select p.cover_image_url into v_product_cover
    from public.products p
    where p.id = v_book.product_id;

    insert into public.order_items (
      order_id, book_id, product_id,
      title, option_label, condition_grade, cover_image_url,
      quantity, unit_price, total_price,
      tax_free_amount, taxable_amount
    ) values (
      v_order_id, v_book.id, v_book.product_id,
      v_book.title, v_book.option, v_book.condition_grade,
      coalesce(
        nullif(btrim(v_book.cover_image_url), ''),
        nullif(btrim(v_product_cover), '')
      ),
      1, coalesce(v_book.price, 0),
      coalesce(v_book.price, 0),
      (v_tax->'items'->(v_idx - 1)->>'tax_free_amount')::integer,
      (v_tax->'items'->(v_idx - 1)->>'taxable_amount')::integer
    );
  end loop;

  if p_member_coupon_id is not null then
    update public.member_coupons
    set used_at = now(), used_order_id = v_order_id
    where id = p_member_coupon_id;
  end if;

  -- 포인트 소진 (lot FIFO) — 잔액 경합 시 여기서 예외 → 주문 전체 롤백
  if v_points > 0 then
    perform public.consume_points_for_order(v_user_id, v_order_id, v_points);
  end if;

  -- 서버 카트 정리는 회원 전용
  if not p_is_guest then
    delete from public.cart_items
    where user_id = v_user_id and book_id = any(p_book_ids);
  end if;

  return jsonb_build_object(
    'order_id', v_order_id,
    'order_number', v_order_number,
    'total_amount', v_total_amount,
    'subtotal', v_subtotal,
    'shipping_fee', v_shipping_fee,
    'remote_area_surcharge', v_remote_surcharge,
    'discount_amount', coalesce(v_discount, 0),
    'coupon_discount_amount', coalesce(v_discount, 0),
    'points_used', v_points,
    'tax_free_amount', (v_tax->>'tax_free_amount')::integer,
    'taxable_supply_amount', (v_tax->>'taxable_supply_amount')::integer,
    'vat_amount', (v_tax->>'vat_amount')::integer
  );
end;
$function$;

-- ── 5) PG 결제 확정: 결제창에 보낸 면세 금액을 주문에 남긴다 ───────────────────────
CREATE OR REPLACE FUNCTION public.confirm_pg_payment(p_order_number text, p_payment_key text, p_amount integer, p_provider text DEFAULT 'toss'::text, p_raw jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_order record;
  v_conflict_count integer;
  v_conflict_orders bigint[];
  v_pg_tax_free integer;
  v_pg_tax_free_sent integer;
begin
  if p_payment_key is null or btrim(p_payment_key) = '' then
    raise exception 'payment_key required';
  end if;
  if p_order_number is null or btrim(p_order_number) = '' then
    raise exception 'order_number required';
  end if;

  select * into v_order from public.orders
  where order_number = p_order_number
  for update;
  if not found then
    raise exception 'Order not found: %', p_order_number;
  end if;

  -- 멱등성: 이미 이 paymentKey로 결제 처리된 주문 → 재호출(중복 리다이렉트/재시도)은
  --   에러 대신 동일 성공 반환. (paymentKey가 다르면 아래 분기로 떨어져 거부)
  if v_order.payment_status = 'paid' and v_order.payment_key = p_payment_key then
    return jsonb_build_object(
      'success', true,
      'idempotent', true,
      'order_id', v_order.id,
      'order_number', v_order.order_number,
      'new_status', v_order.status,
      'verified_amount', v_order.total_amount
    );
  end if;

  -- pending이 아니면(이미 다른 결제로 확정 / 취소 / 환불 / 만료) 거부.
  if v_order.status <> 'pending' then
    raise exception 'Cannot confirm payment from status: % (pending만 허용)', v_order.status;
  end if;

  -- 금액 검증: 토스 승인 금액 == 주문 총액. (위변조/금액조작 방어)
  if p_amount is null or p_amount <> v_order.total_amount then
    raise exception '결제 금액(%원)이 주문 금액(%원)과 일치하지 않습니다.',
      p_amount, v_order.total_amount;
  end if;

  -- 동일 책에 이미 확정된 active order가 있으면 reject.
  select array_agg(distinct o2.id), count(distinct o2.id)
    into v_conflict_orders, v_conflict_count
  from public.order_items oi
  inner join public.order_items oi2 on oi2.book_id = oi.book_id and oi2.order_id <> oi.order_id
  inner join public.orders o2 on o2.id = oi2.order_id
  where oi.order_id = v_order.id
    and oi2.refunded_at is null
    and o2.status not in ('pending', 'cancelled', 'refunded');

  if coalesce(v_conflict_count, 0) > 0 then
    raise exception '이미 다른 주문이 결제 확정된 책이 포함되어 있습니다. (충돌 주문: %)', v_conflict_orders;
  end if;

  -- 결제창에 면세 금액(taxFreeAmt)을 보낸 결제는 그 값이 상점 예비필드(mallReserved)로 되돌아온다.
  -- 없으면 null(면세 금액을 보내지 않은 결제) — 환불 때 면세 금액을 붙이지 않는다.
  if coalesce(p_provider, 'toss') = 'nicepay'
     and coalesce(p_raw->>'mallReserved', '') ~ '^subookTaxFree:[0-9]{1,9}$' then
    v_pg_tax_free_sent := split_part(p_raw->>'mallReserved', ':', 2)::integer;
    v_pg_tax_free := least(v_pg_tax_free_sent, v_order.total_amount);
  end if;

  -- ⚠ 변경: PG 결제 승인 = 곧바로 준비중. payment_status=paid + PG 메타 기록.
  update public.orders
  set
    status = 'preparing',
    payment_status = 'paid',
    payment_key = p_payment_key,
    pg_provider = coalesce(p_provider, 'toss'),
    pg_approved_at = now(),
    pg_raw = coalesce(p_raw, pg_raw),
    pg_tax_free_amount = v_pg_tax_free,
    updated_at = now()
  where id = v_order.id;

  -- 결제완료된 books를 reserved로 → storefront 즉시 비노출.
  update public.books
  set status = 'reserved'
  where id in (
    select oi.book_id from public.order_items oi where oi.order_id = v_order.id
  )
  and status = 'on_sale';

  -- 결제창에 보낸 면세 금액이 주문에 계산해 둔 값과 다르면 운영 채널에 알린다(결제는 그대로 확정, 알림 실패는 무시)
  if v_pg_tax_free_sent is not null and v_order.tax_free_amount is not null
     and v_pg_tax_free_sent <> v_order.tax_free_amount then
    begin
      perform public.notify_ops_slack(
        format('면세 금액 불일치: 주문 %s — 결제창에 보낸 값 %s원 / 주문 계산 %s원 (결제액 %s원)',
               v_order.order_number, v_pg_tax_free_sent, v_order.tax_free_amount, v_order.total_amount)
      );
    exception when others then
      null;
    end;
  end if;

  return jsonb_build_object(
    'success', true,
    'idempotent', false,
    'order_id', v_order.id,
    'order_number', v_order.order_number,
    'new_status', 'preparing',
    'verified_amount', v_order.total_amount
  );
end;
$function$;

-- ── 6) 환불: 이번 환불액 중 면세 몫을 계산·누적한다 ────────────────────────────
CREATE OR REPLACE FUNCTION subook_refund_internal.admin_refund_order_items(p_order_id bigint, p_order_item_ids bigint[], p_refund_amount integer DEFAULT NULL::integer, p_reason text DEFAULT NULL::text, p_acknowledge_recovery boolean DEFAULT false, p_validate_only boolean DEFAULT false, p_restock boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_order record;
  v_now timestamptz := now();
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_item_ids bigint[];
  v_selected_count integer;
  v_already_refunded integer;
  v_items_total bigint;
  v_remaining integer;
  v_unrefunded_left integer;
  v_is_final boolean;
  v_amount integer;
  v_item record;
  v_alloc integer;
  v_allocated integer := 0;
  v_idx integer := 0;
  v_cancelled_settlements integer := 0;
  v_recovery_settlements integer := 0;
  v_restored_books integer := 0;
  v_held_books integer := 0;
  v_tax_free integer;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;

  -- 입력 정리 (중복 제거)
  select coalesce(array_agg(distinct t.x), '{}'::bigint[])
    into v_item_ids
    from unnest(coalesce(p_order_item_ids, '{}'::bigint[])) as t(x);
  if coalesce(array_length(v_item_ids, 1), 0) = 0 then
    raise exception '환불할 품목을 1개 이상 선택해주세요.';
  end if;

  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception '주문을 찾을 수 없습니다.';
  end if;

  if v_order.status in ('cancelled', 'refunded') then
    raise exception '이미 취소/환불된 주문입니다. (현재: %)', v_order.status;
  end if;
  if v_order.status = 'pending' then
    raise exception '결제 확인 전(입금대기) 주문은 환불이 아니라 주문취소로 처리해주세요.';
  end if;

  -- 선택 품목 검증: 이 주문 소속 + 아직 미환불
  select count(*)::integer,
         count(*) filter (where oi.refunded_at is not null),
         coalesce(sum(oi.total_price) filter (where oi.refunded_at is null), 0)
    into v_selected_count, v_already_refunded, v_items_total
    from public.order_items oi
   where oi.order_id = p_order_id
     and oi.id = any(v_item_ids);

  if v_selected_count <> array_length(v_item_ids, 1) then
    raise exception '이 주문에 속하지 않는 품목이 포함되어 있습니다.';
  end if;
  if v_already_refunded > 0 then
    raise exception '이미 환불된 품목이 포함되어 있습니다. (%건)', v_already_refunded;
  end if;

  v_remaining := coalesce(v_order.total_amount, 0) - coalesce(v_order.refunded_amount, 0);

  -- 이번 선택 이후에도 미환불로 남는 품목 수 → 0이면 사실상 전액 환불
  select count(*)::integer into v_unrefunded_left
    from public.order_items oi
   where oi.order_id = p_order_id
     and oi.refunded_at is null
     and not (oi.id = any(v_item_ids));
  v_is_final := (v_unrefunded_left = 0);

  -- 환불 금액: 미지정 시 품목 합 (전부 선택이면 잔액 전액 = 배송비 포함), 잔액 한도 캡
  v_amount := coalesce(
    p_refund_amount,
    case when v_is_final then v_remaining else least(v_items_total::integer, v_remaining) end
  );
  if v_amount is null or v_amount <= 0 then
    raise exception '환불 금액이 올바르지 않습니다. (남은 환불 가능 금액: %원)', v_remaining;
  end if;
  if v_amount > v_remaining then
    raise exception '환불 금액이 남은 환불 가능 금액을 초과합니다. (요청 %원 / 가능 %원)', v_amount, v_remaining;
  end if;

  -- 이번 환불액 중 면세 몫 (구분 기록이 없는 주문은 null)
  v_tax_free := subook_refund_internal.refund_tax_free_portion(p_order_id, v_item_ids, v_amount);

  -- 송금 완료 정산 가드 — 선택 품목에 한해 검사 (전액 환불의 RECOVERY_REQUIRED_ACK와 동일 정책)
  if not coalesce(p_acknowledge_recovery, false) then
    if exists (
      select 1
        from public.settlements st
        join public.order_items oi
          on oi.order_id = st.order_id and oi.book_id = st.book_id
       where st.order_id = p_order_id
         and st.status = 'completed'
         and oi.id = any(v_item_ids)
    ) then
      raise exception 'RECOVERY_REQUIRED_ACK: 선택한 품목 중 셀러에게 정산금이 이미 송금 완료된 건이 있습니다. 환불 시 회수가 불가능하여 회사 손실로 처리됩니다.';
    end if;
  end if;

  -- 검증 전용 모드: PG 취소 전에 거부 사유를 전부 걸러내기 위한 호출. 어떤 변경도 하지 않는다.
  if p_validate_only then
    return jsonb_build_object(
      'success', true,
      'validated', true,
      'order_id', p_order_id,
      'refund_amount', v_amount,
      'items_total', v_items_total,
      'order_fully_refunded', v_is_final,
      'remaining_refundable', v_remaining,
      'refund_tax_free_amount', v_tax_free
    );
  end if;

  -- 품목별 환불액 배분: total_price 비례, 끝수는 마지막 품목이 흡수
  for v_item in
    select oi.id, oi.total_price
      from public.order_items oi
     where oi.order_id = p_order_id
       and oi.id = any(v_item_ids)
     order by oi.id
  loop
    v_idx := v_idx + 1;
    if v_idx = array_length(v_item_ids, 1) then
      v_alloc := v_amount - v_allocated;
    elsif v_items_total > 0 then
      v_alloc := floor(v_amount::numeric * v_item.total_price / v_items_total)::integer;
    else
      v_alloc := 0;
    end if;
    v_allocated := v_allocated + v_alloc;

    update public.order_items
       set refunded_at = v_now,
           refund_amount = v_alloc,
           refund_reason = v_reason
     where id = v_item.id;
  end loop;

  -- 정산 처리 — 선택 품목의 책 기준 (settlements는 (order_id, book_id) 유니크)
  update public.settlements st
     set status = 'cancelled',
         cancelled_at = v_now,
         refund_reason = v_reason,
         updated_at = v_now
   where st.order_id = p_order_id
     and st.status in ('pending', 'approved')
     and st.book_id in (
       select oi.book_id from public.order_items oi where oi.id = any(v_item_ids)
     );
  get diagnostics v_cancelled_settlements = row_count;

  update public.settlements st
     set status = 'recovery_required',
         recovery_required_at = v_now,
         refund_reason = v_reason,
         updated_at = v_now
   where st.order_id = p_order_id
     and st.status = 'completed'
     and st.book_id in (
       select oi.book_id from public.order_items oi where oi.id = any(v_item_ids)
     );
  get diagnostics v_recovery_settlements = row_count;

  if coalesce(p_restock, true) then
    -- 재고 복원: reserved → on_sale + is_public=true (settled 책 제외 — 전액 환불과 동일 정책)
    update public.books b
       set status = 'on_sale', is_public = true
     where b.id in (
         select oi.book_id from public.order_items oi where oi.id = any(v_item_ids)
       )
       and b.status = 'reserved';
    get diagnostics v_restored_books = row_count;
  else
    -- 재입고 보류 (반품 수거 대기): 실물 미회수 상태에서 재노출 방지.
    -- 이번에 환불되는 품목에만 스탬프 — 회수 후 admin_confirm_return_recovery가 복원/폐기.
    update public.order_items oi
       set restock_held_at = v_now
     where oi.id = any(v_item_ids)
       and exists (
         select 1 from public.books b where b.id = oi.book_id and b.status = 'reserved'
       );
    get diagnostics v_held_books = row_count;
  end if;

  -- 주문 반영: 누계 가산, 모든 품목 환불 완료 시 주문 자체를 refunded로 전이.
  -- 환불 처리 자체가 신청 해소 — 미해소 신청으로 남아 자동확정이 영구 보류되는 것을 방지.
  update public.orders
     set refunded_amount = coalesce(refunded_amount, 0) + v_amount,
         refunded_tax_free_amount = coalesce(refunded_tax_free_amount, 0) + coalesce(v_tax_free, 0),
         status = case when v_is_final then 'refunded' else status end,
         payment_status = case
           when v_is_final and payment_status = 'paid' then 'refunded'
           else payment_status
         end,
         refunded_at = case when v_is_final then v_now else refunded_at end,
         refund_reason = case when v_is_final then coalesce(v_reason, refund_reason) else refund_reason end,
         refund_request_resolved_at = case
           when refund_requested_at is not null then coalesce(refund_request_resolved_at, v_now)
           else refund_request_resolved_at
         end,
         updated_at = v_now
   where id = p_order_id;

  -- 전액 환불 도달 시에만 쿠폰 복구 (부분환불 중에는 쿠폰 혜택이 잔여 품목에 계속 적용된 상태)
  if v_is_final and v_order.applied_member_coupon_id is not null then
    update public.member_coupons
       set used_at = null,
           used_order_id = null,
           status = case
             when expires_at is not null and expires_at < now() then 'expired'
             else 'available'
           end,
           updated_at = now()
     where id = v_order.applied_member_coupon_id;
  end if;

  return jsonb_build_object(
    'success', true,
    'order_id', p_order_id,
    'refund_amount', v_amount,
    'refunded_item_count', array_length(v_item_ids, 1),
    'order_fully_refunded', v_is_final,
    'cancelled_settlements', v_cancelled_settlements,
    'recovery_required_settlements', v_recovery_settlements,
    'restored_books', v_restored_books,
    'held_books', v_held_books,
    'remaining_refundable', v_remaining - v_amount,
    'refunded_at', v_now,
    'refund_reason', v_reason,
    'refund_tax_free_amount', v_tax_free
  );
end;
$function$;

CREATE OR REPLACE FUNCTION subook_refund_internal.admin_refund_order(p_order_id bigint, p_reason text DEFAULT NULL::text, p_acknowledge_recovery boolean DEFAULT false, p_restock boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_order record;
  v_now timestamptz := now();
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_cancelled_settlements integer := 0;
  v_recovery_settlements integer := 0;
  v_restored_books integer := 0;
  v_held_books integer := 0;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;

  select * into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception '주문을 찾을 수 없습니다.';
  end if;

  if v_order.status in ('cancelled', 'refunded') then
    raise exception '이미 취소/환불된 주문입니다. (현재: %)', v_order.status;
  end if;

  -- ⚠ 이미 셀러에게 송금 완료(completed)된 정산이 있으면 환불 시 회수가 사실상 불가능 = 회사 손실.
  --    운영자가 명시적으로 손실을 감수(p_acknowledge_recovery=true)하지 않으면 차단한다.
  if not coalesce(p_acknowledge_recovery, false) then
    if exists (
      select 1 from public.settlements
      where order_id = p_order_id and status = 'completed'
    ) then
      raise exception 'RECOVERY_REQUIRED_ACK: 이미 셀러에게 정산금이 송금 완료된 주문입니다. 환불 시 회수가 불가능하여 회사 손실로 처리됩니다.';
    end if;
  end if;

  -- 품목 스탬프 (부분환불과 상태 일관성 유지 — refund_amount는 주문 단위 환불이라 null)
  update public.order_items
     set refunded_at = v_now,
         refund_reason = v_reason
   where order_id = p_order_id
     and refunded_at is null;

  update public.orders
  set
    status = 'refunded',
    payment_status = case when payment_status = 'paid' then 'refunded' else payment_status end,
    refunded_amount = total_amount,
    refunded_tax_free_amount = coalesce(pg_tax_free_amount, tax_free_amount, 0),
    refunded_at = v_now,
    refund_reason = v_reason,
    refund_request_resolved_at = case
      when refund_requested_at is not null then coalesce(refund_request_resolved_at, v_now)
      else refund_request_resolved_at
    end,
    updated_at = v_now
  where id = p_order_id;

  update public.settlements
  set
    status = 'cancelled',
    cancelled_at = v_now,
    refund_reason = v_reason,
    updated_at = v_now
  where order_id = p_order_id
    and status in ('pending', 'approved');
  get diagnostics v_cancelled_settlements = row_count;

  update public.settlements
  set
    status = 'recovery_required',
    recovery_required_at = v_now,
    refund_reason = v_reason,
    updated_at = v_now
  where order_id = p_order_id
    and status = 'completed';
  get diagnostics v_recovery_settlements = row_count;

  if v_order.applied_member_coupon_id is not null then
    update public.member_coupons
    set used_at = null,
        used_order_id = null,
        status = case
          when expires_at is not null and expires_at < now() then 'expired'
          else 'available'
        end,
        updated_at = now()
    where id = v_order.applied_member_coupon_id;
  end if;

  if coalesce(p_restock, true) then
    -- reserved 책을 on_sale + is_public=true로 같이 복원 (settled 책은 정산 처리됐으므로 제외)
    update public.books
    set status = 'on_sale', is_public = true
    where id in (
      select oi.book_id from public.order_items oi where oi.order_id = p_order_id
    )
    and status = 'reserved';
    get diagnostics v_restored_books = row_count;
  else
    -- 재입고 보류 (반품 수거 대기). 이번 호출로 환불된 품목(refunded_at = v_now)에만 스탬프 —
    -- 이전 부분환불에서 이미 복원된 책이 다른 주문에 reserved된 경우를 건드리지 않기 위함.
    update public.order_items oi
       set restock_held_at = v_now
     where oi.order_id = p_order_id
       and oi.refunded_at = v_now
       and exists (
         select 1 from public.books b where b.id = oi.book_id and b.status = 'reserved'
       );
    get diagnostics v_held_books = row_count;
  end if;

  return jsonb_build_object(
    'success', true,
    'order_id', p_order_id,
    'cancelled_settlements', v_cancelled_settlements,
    'recovery_required_settlements', v_recovery_settlements,
    'restored_books', v_restored_books,
    'held_books', v_held_books,
    'refunded_at', v_now,
    'refund_reason', v_reason
  );
end;
$function$;

-- ── 7) 어드민 RPC ───────────────────────────────────────────────────
-- 환불 서버리스가 PG 부분취소에 붙일 면세 금액을 묻는다. PG에 면세 금액을 보내지 않은 결제는 null.
create or replace function public.admin_get_refund_tax_free(
  p_order_id bigint,
  p_order_item_ids bigint[],
  p_refund_amount integer
) returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_pg_tax_free integer;
begin
  perform subook_refund_internal.assert_admin();
  select o.pg_tax_free_amount into v_pg_tax_free from public.orders o where o.id = p_order_id;
  if not found then
    raise exception '주문을 찾을 수 없습니다.';
  end if;
  return jsonb_build_object(
    'pg_tax_free_amount', v_pg_tax_free,
    'refund_tax_free_amount', case
      when v_pg_tax_free is null then null
      else subook_refund_internal.refund_tax_free_portion(p_order_id, p_order_item_ids, p_refund_amount)
    end
  );
end;
$$;

-- 상품의 과세·면세 원가를 넣거나 고친다
create or replace function public.admin_set_product_tax_rule(
  p_product_id bigint,
  p_option_label text,
  p_taxable_cost numeric,
  p_tax_free_cost numeric,
  p_tax_free_extra integer default 0,
  p_note text default null
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_option text := coalesce(btrim(p_option_label), '');
  v_row public.product_tax_rules;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  if not exists (select 1 from public.products p where p.id = p_product_id) then
    raise exception '상품을 찾을 수 없습니다.';
  end if;
  if p_taxable_cost is null or p_tax_free_cost is null
     or p_taxable_cost < 0 or p_tax_free_cost < 0
     or p_taxable_cost + p_tax_free_cost <= 0 then
    raise exception '과세 원가와 면세 원가를 0 이상으로 넣어 주세요. 둘 다 0일 수는 없습니다.';
  end if;
  if coalesce(p_tax_free_extra, 0) < 0 then
    raise exception '별도 면세 금액은 0 이상으로 넣어 주세요.';
  end if;

  insert into public.product_tax_rules as r
    (product_id, option_label, taxable_cost, tax_free_cost, tax_free_extra, note, updated_by)
  values
    (p_product_id, v_option, p_taxable_cost, p_tax_free_cost, coalesce(p_tax_free_extra, 0),
     nullif(btrim(coalesce(p_note, '')), ''), auth.uid())
  on conflict (product_id, option_label) do update
    set taxable_cost = excluded.taxable_cost,
        tax_free_cost = excluded.tax_free_cost,
        tax_free_extra = excluded.tax_free_extra,
        note = excluded.note,
        updated_at = now(),
        updated_by = excluded.updated_by
  returning r.* into v_row;

  return to_jsonb(v_row);
end;
$$;

-- 규칙을 지운다(그 상품은 다시 전액 면세로 계산된다)
create or replace function public.admin_delete_product_tax_rule(
  p_product_id bigint,
  p_option_label text
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  delete from public.product_tax_rules r
   where r.product_id = p_product_id
     and r.option_label = coalesce(btrim(p_option_label), '');
  get diagnostics v_count = row_count;
  return v_count > 0;
end;
$$;

-- ── 8) 권한: 새 함수는 세 역할 모두 회수 후 필요한 곳에만 ──────────────────────────
revoke all on function public.product_taxable_ratio(integer, numeric, numeric, integer) from public, anon, authenticated;
revoke all on function public.compute_order_tax_split(bigint[], bigint[], integer, integer, integer) from public, anon, authenticated;
revoke all on function subook_refund_internal.refund_tax_free_portion(bigint, bigint[], integer) from public, anon, authenticated, service_role;
revoke all on function public.admin_get_refund_tax_free(bigint, bigint[], integer) from public, anon, authenticated;
revoke all on function public.admin_set_product_tax_rule(bigint, text, numeric, numeric, integer, text) from public, anon, authenticated;
revoke all on function public.admin_delete_product_tax_rule(bigint, text) from public, anon, authenticated;

grant execute on function public.product_taxable_ratio(integer, numeric, numeric, integer) to service_role;
grant execute on function public.compute_order_tax_split(bigint[], bigint[], integer, integer, integer) to service_role;
grant execute on function public.admin_get_refund_tax_free(bigint, bigint[], integer) to authenticated, service_role;
grant execute on function public.admin_set_product_tax_rule(bigint, text, numeric, numeric, integer, text) to authenticated, service_role;
grant execute on function public.admin_delete_product_tax_rule(bigint, text) to authenticated, service_role;

commit;
