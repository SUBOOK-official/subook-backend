-- 일성월심 패키지 판매 규칙과 자동 오픈 (2026-12-27, 2026-12-28 10:00 출시용)
--
-- 배경: 전용 페이지(/ilseong-wolsim)에서 바로 살 수 있게 하려면 서버에 없는 것이 있었다.
--   · 재고는 한 세트가 books 한 줄이고 주문은 책 번호로 만든다. 같은 화면을 본 여러 사람이 같은 번호를
--     들고 오면 첫 사람 말고는 재고가 남아 있어도 "이미 예약된 교재"로 막혔다.
--   · 배송비 3,500원·반품 왕복 8,000원·쿠폰과 포인트 불가는 사이트 규칙과 다르다(대표 확인 2026-12-27).
--   · 정한 시각에 판매를 여는 장치가 없었다.
--
-- 변경:
--   1) ilseong_app_settings.shipping_fee(3,500)·return_shipping_fee(8,000), ilseong_app_products.sale_opens_at,
--      order_items(book_id) 색인
--   2) _ilseong_app_assign_books: 받은 책 번호를 "상품·옵션·가격 × 개수"로 보고 남은 세트로 다시 배정한다.
--      create_order_core가 부르므로 무통장·카드 견적·카드 승인 직전에 모두 적용된다. 다른 교재와 섞으면 거절.
--      시험 구매 회원(ilseong_app_settings.test_buyer_id)과 관리자(super)는 공개 전에도 살 수 있다 — 오픈 전 실제 결제 시험용.
--      관리자 계정으로는 subook.kr에 로그인할 수 없어, 어드민에서 회원 한 명을 정한다(admin_set_ilseong_test_buyer).
--   3) create_order_core: 일성월심이면 배송비 3,500원(주문당 한 번, 도서산간 추가비는 그대로)·쿠폰/포인트 거절
--   4) get_applicable_coupons: 일성월심이 있으면 빈 목록
--   5) admin_review_order_return: 일성월심의 단순 변심 반품 차감 8,000원. 두 세트 이상은 박스 수를 보고 직접 넣는다
--      order_return_cases의 차감액 CHECK(0~6,000원)는 0원 이상으로 바꾼다(보통 교재의 6,000원 상한은 함수가 그대로 지킨다)
--   6) get_ilseong_package_offer: 전용 페이지·주문서·홈 배너가 읽는 판매 정보(상태·옵션별 가격과 남은 수량·배송비)
--   7) admin_schedule_ilseong_sale + 크론 subook-ilseong-sale-open: 예약한 시각에 상품을 공개한다
--   8) ilseong_app_guard_product_listing: 과세·면세 원가가 없으면 공개를 막는다(없으면 결제액 전부가 면세로 처리된다)
--   9) admin_create_ilseong_store_product: 추가 구성 옵션(도착편)과 과세·면세 원가를 함께 받는다
--      admin_add_ilseong_store_stock: 있는 구성에 재고를 더한다. admin_get_ilseong_store_stock: 구성별 가격·재고 조회
--  10) ilseong_app_finish_job: 등록이 늦어지면 일찍 한 번 알린다 / ilseong_app_save_settings: 판매를 끄면 예약도 푼다
--
-- 롤백: 재정의한 함수는 바로 앞 migration의 정의로 되돌리고,
--       select cron.unschedule('subook-ilseong-sale-open'); 새 함수는 drop. 새 컬럼은 남겨도 아무 데도 쓰이지 않는다.

begin;

-- ── 1) 설정값·예약 시각·색인 ────────────────────────────────────
alter table public.ilseong_app_settings
  add column if not exists shipping_fee integer not null default 3500 check (shipping_fee >= 0),
  add column if not exists return_shipping_fee integer not null default 8000 check (return_shipping_fee >= 0),
  add column if not exists test_buyer_id uuid;
comment on column public.ilseong_app_settings.shipping_fee is '일성월심 주문 한 건의 배송비(원). 사이트의 5만원 이상 무료배송과 따로 적용';
comment on column public.ilseong_app_settings.return_shipping_fee is '일성월심 단순 변심 반품의 박스당 왕복 배송비(원)';
comment on column public.ilseong_app_settings.test_buyer_id is '사이트에 공개하기 전에 결제까지 시험할 수 있는 회원 한 명';

alter table public.ilseong_app_products add column if not exists sale_opens_at timestamptz;
comment on column public.ilseong_app_products.sale_opens_at is '판매 예약 시각. 크론이 이 시각에 상품을 공개하고 비운다';

create index if not exists idx_order_items_book_id on public.order_items (book_id);

-- 반품 배송비 차감 상한 6,000원은 사이트 규칙이다. 상품별 상한은 admin_review_order_return이 확인하므로 여기서는 음수만 막는다
alter table public.order_return_cases drop constraint if exists order_return_cases_shipping_deduction_check;
alter table public.order_return_cases add constraint order_return_cases_shipping_deduction_check check (shipping_deduction >= 0);

-- ── 2) 남은 세트 배정 ───────────────────────────────────────────
-- 공개 전 상품을 시험 구매할 수 있는 계정인지
create or replace function public._ilseong_app_can_preview(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select p_user_id is not null and (
    exists (select 1 from public.admin_users au where au.user_id = p_user_id and au.role <> 'intake')
    or exists (select 1 from public.ilseong_app_settings s where s.id = 1 and s.test_buyer_id = p_user_id)
  );
$$;
revoke all on function public._ilseong_app_can_preview(uuid) from public, anon, authenticated;

-- 이메일로 시험 구매 회원을 정한다. 빈 값이면 해제
create or replace function public.admin_set_ilseong_test_buyer(p_email text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(nullif(btrim(coalesce(p_email, '')), ''));
  v_user_id uuid;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  if v_email is not null then
    select m.user_id into v_user_id
    from public.member_profiles m
    where lower(m.email) = v_email and not coalesce(m.is_blocked, false)
    limit 1;
    if v_user_id is null then
      raise exception '그 이메일로 가입한 회원이 없어요.';
    end if;
  end if;
  update public.ilseong_app_settings set test_buyer_id = v_user_id where id = 1;
  return jsonb_build_object('test_buyer_email', v_email);
end;
$$;
revoke all on function public.admin_set_ilseong_test_buyer(text) from public, anon;
grant execute on function public.admin_set_ilseong_test_buyer(text) to authenticated, service_role;
comment on function public.admin_set_ilseong_test_buyer(text) is
  '일성월심 공개 전 시험 구매 회원을 이메일로 정하거나 해제한다. 한 명만 둔다';

create or replace function public._ilseong_app_assign_books(p_book_ids bigint[], p_user_id uuid)
returns bigint[]
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  v_ilseong integer;
  v_staff boolean;
  v_result bigint[] := p_book_ids;
  v_group record;
  v_ids bigint[];
  v_found integer;
  v_i integer;
begin
  select count(*) into v_ilseong
  from unnest(p_book_ids) as t(id)
  join public.books b on b.id = t.id
  join public.ilseong_app_products ap on ap.product_id = b.product_id;
  if v_ilseong = 0 then
    return null;
  end if;
  if v_ilseong <> array_length(p_book_ids, 1) then
    raise exception '일성월심 패키지는 다른 교재와 따로 주문해 주세요.';
  end if;

  -- 한 번에 한 주문씩 배정한다. 이 트랜잭션이 끝나야 다음 주문이 남은 재고를 본다.
  perform pg_advisory_xact_lock(hashtext('ilseong_app_stock'));

  v_staff := public._ilseong_app_can_preview(p_user_id);

  for v_group in
    select b.product_id, coalesce(b.option, '') as option_label, b.price,
           array_agg(t.ord order by t.ord) as ords, count(*)::integer as wanted
    from unnest(p_book_ids) with ordinality as t(id, ord)
    join public.books b on b.id = t.id
    group by b.product_id, coalesce(b.option, ''), b.price
    order by b.product_id, coalesce(b.option, ''), b.price
  loop
    select array_agg(x.id order by x.id) into v_ids
    from (
      select b.id
      from public.books b
      where b.product_id = v_group.product_id
        and coalesce(b.option, '') = v_group.option_label
        and b.price = v_group.price
        and b.status = 'on_sale'
        and (b.is_public or v_staff)
        and not exists (
          select 1
          from public.order_items oi
          join public.orders o on o.id = oi.order_id
          where oi.book_id = b.id
            and oi.refunded_at is null
            and o.status not in ('cancelled', 'refunded')
        )
      order by b.id
      limit v_group.wanted
    ) x;

    v_found := coalesce(array_length(v_ids, 1), 0);
    if v_found < v_group.wanted then
      if v_found > 0 then
        raise exception '남은 수량이 %세트예요. 수량을 줄여 다시 시도해 주세요.', v_found;
      end if;
      if exists (select 1 from public.products p where p.id = v_group.product_id and p.is_listed) then
        raise exception '일성월심 패키지가 품절되었어요.';
      end if;
      raise exception '지금은 판매하지 않는 상품이에요.';
    end if;

    for v_i in 1..v_group.wanted loop
      v_result[v_group.ords[v_i]] := v_ids[v_i];
    end loop;
  end loop;

  return v_result;
end;
$$;

revoke all on function public._ilseong_app_assign_books(bigint[], uuid) from public, anon, authenticated;
comment on function public._ilseong_app_assign_books(bigint[], uuid) is
  '일성월심 주문의 책 번호를 같은 상품·옵션·가격의 남은 세트로 다시 배정한다. 일성월심이 없으면 null. create_order_core 전용';

-- ── 3) 주문 생성 ────────────────────────────────────────────────
create or replace function public.create_order_core(p_user_id uuid, p_book_ids bigint[], p_quantities integer[], p_shipping_recipient_name text, p_shipping_recipient_phone text, p_shipping_postal_code text, p_shipping_address_line1 text, p_shipping_address_line2 text, p_shipping_memo text, p_payment_method text DEFAULT 'bank_transfer'::text, p_member_coupon_id bigint DEFAULT NULL::bigint, p_refund_bank text DEFAULT NULL::text, p_refund_account_number text DEFAULT NULL::text, p_refund_account_holder text DEFAULT NULL::text, p_order_number text DEFAULT NULL::text, p_validate_only boolean DEFAULT false, p_is_guest boolean DEFAULT false, p_points_amount integer DEFAULT 0)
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
  v_book_ids bigint[] := p_book_ids;
  v_ilseong_ids bigint[];
  v_is_ilseong boolean := false;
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

  -- 일성월심 패키지 (2026-12-27): 살 때마다 남은 세트로 다시 배정하고, 배송비·할인은 사이트 규칙과 따로 적용한다.
  -- (null이면 일성월심이 없는 보통 주문 — 아래는 예전과 같다)
  v_ilseong_ids := public._ilseong_app_assign_books(p_book_ids, v_user_id);
  if v_ilseong_ids is not null then
    if p_is_guest then
      raise exception '일성월심 패키지는 로그인한 뒤에 살 수 있어요.';
    end if;
    if p_member_coupon_id is not null then
      raise exception '일성월심 패키지에는 쿠폰을 사용할 수 없어요.';
    end if;
    if v_points > 0 then
      raise exception '일성월심 패키지에는 포인트를 사용할 수 없어요.';
    end if;
    v_is_ilseong := true;
    v_book_ids := v_ilseong_ids;
  end if;

  for v_idx in 1..v_item_count loop
    if coalesce(p_quantities[v_idx], 0) <> 1 then
      raise exception '교재 한 권만 주문할 수 있습니다. (book_id=%, quantity=%)',
        v_book_ids[v_idx], p_quantities[v_idx];
    end if;

    select * into v_book from public.books
    where id = v_book_ids[v_idx] and status = 'on_sale' and (is_public = true or v_is_ilseong)
    for update;
    if v_book is null then
      raise exception 'Book % is not available', v_book_ids[v_idx];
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

  if v_is_ilseong then
    -- 수량과 상관없이 주문 한 건에 한 번. 5만원 이상 무료배송은 적용하지 않는다.
    select s.shipping_fee into v_shipping_fee from public.ilseong_app_settings s where s.id = 1;
  elsif v_subtotal >= v_free_shipping_threshold then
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
    v_coupon_book_ids := v_book_ids;
    if v_coupon.scope_brand is not null or v_coupon.scope_subject is not null then
      select coalesce(sum(b.price), 0), count(*), coalesce(array_agg(b.id), '{}'::bigint[])
        into v_scope_subtotal, v_scope_count, v_coupon_book_ids
      from public.books b
      where b.id = any(v_book_ids)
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
      v_book_ids,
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
    select * into v_book from public.books where id = v_book_ids[v_idx];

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
-- ── 4) 쿠폰 목록 ────────────────────────────────────────────────
create or replace function public.get_applicable_coupons(p_subtotal integer DEFAULT 0, p_book_ids bigint[] DEFAULT NULL::bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_result jsonb;
  v_free_shipping_threshold integer := 50000;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;

  -- 일성월심 패키지에는 쿠폰을 쓸 수 없다 (2026-12-27)
  if exists (
    select 1 from public.books b
    join public.ilseong_app_products ap on ap.product_id = b.product_id
    where b.id = any(p_book_ids)
  ) then
    return '[]'::jsonb;
  end if;

  select coalesce(jsonb_agg(row_data order by row_data->>'issued_at' desc), '[]'::jsonb)
  into v_result
  from (
    select jsonb_build_object(
      'id', mc.id,
      'coupon_id', mc.coupon_id,
      'title', c.title,
      'description', c.description,
      'discount_type', c.discount_type,
      'discount_value', c.discount_value,
      'max_discount_amount', c.max_discount_amount,
      'min_order_amount', c.min_order_amount,
      'scope_brand', c.scope_brand,
      'scope_subject', c.scope_subject,
      'eligible_subtotal', case when c.scope_brand is null and c.scope_subject is null
        then p_subtotal else eligible.subtotal end,
      'expires_at', mc.expires_at,
      'issued_at', mc.issued_at
    ) as row_data
    from public.member_coupons mc
    join public.coupons c on c.id = mc.coupon_id
    cross join lateral (
      select coalesce(sum(b.price), 0) as subtotal, count(*) as item_count
      from public.books b
      where b.id = any(p_book_ids)
        and (c.scope_brand is null or b.brand = c.scope_brand)
        and (c.scope_subject is null or b.subject = c.scope_subject)
    ) eligible
    where mc.user_id = v_user_id
      and mc.status = 'available'
      and (mc.expires_at is null or mc.expires_at >= now())
      and c.is_active = true
      and case when c.scope_brand is null and c.scope_subject is null
        then c.min_order_amount <= p_subtotal
        else eligible.item_count > 0 and c.min_order_amount <= eligible.subtotal
      end
      and (c.discount_type <> 'free_shipping' or p_subtotal < v_free_shipping_threshold)
      and (c.usage_limit_per_user is null or (
        select count(*) from public.member_coupons mc2
        where mc2.user_id = v_user_id and mc2.coupon_id = c.id and mc2.status = 'used'
      ) < c.usage_limit_per_user)
  ) sub;
  return v_result;
end;
$function$;
-- ── 5) 반품 검수 ────────────────────────────────────────────────
create or replace function public.admin_review_order_return(p_return_id uuid, p_approve boolean, p_note text, p_restock boolean DEFAULT false, p_manual_amount integer DEFAULT NULL::integer, p_shipping_deduction integer DEFAULT NULL::integer, p_amount_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare v_case public.order_return_cases; v_order public.orders; v_ids bigint[]; v_all boolean; v_full boolean;
  v_remaining integer; v_base integer; v_deduction integer; v_amount integer; v_auto boolean;
  v_round_trip integer := 6000; v_ilseong_sets integer := 0;
begin
  perform subook_refund_internal.assert_admin();
  select * into v_case from public.order_return_cases where id=p_return_id;
  if not found then raise exception '반품을 찾을 수 없습니다.'; end if;
  select * into v_order from public.orders where id=v_case.order_id for update;
  select * into v_case from public.order_return_cases where id=p_return_id for update;
  if v_case.status not in ('requested','received','review_hold') then raise exception '검수 가능한 반품이 아닙니다.'; end if;
  if length(btrim(coalesce(p_note,''))) < 5 then raise exception '검수 결과를 5자 이상 기록해주세요.'; end if;
  if p_approve is not true then
    update public.order_return_cases set status='review_hold',inspection_note=btrim(p_note) where id=p_return_id;
    perform subook_refund_internal.log_event(p_return_id,'review_hold',jsonb_build_object('note',p_note));
    return jsonb_build_object('status','review_hold');
  end if;
  if v_case.requires_return and exists(select 1 from public.order_return_items where return_id=p_return_id and received_at is null) then
    raise exception '모든 반품 교재의 도착을 확인한 뒤 검수를 승인해주세요.';
  end if;
  select array_agg(order_item_id order by order_item_id) into v_ids from public.order_return_items where return_id=p_return_id;
  if exists(select 1 from public.order_items where id=any(v_ids) and refunded_at is not null) then raise exception '이미 환불된 품목이 있습니다.'; end if;
  v_remaining := coalesce(v_order.total_amount,0)-coalesce(v_order.refunded_amount,0);
  v_all := not exists(select 1 from public.order_items where order_id=v_order.id and refunded_at is null and not(id=any(v_ids)));
  v_full := v_all and coalesce(v_order.refunded_amount,0)=0 and not exists(
    select 1 from public.order_items where order_id=v_order.id and refunded_at is not null);
  -- 일성월심 패키지의 왕복 배송비는 사이트 반품비(6,000원)와 따로, 박스(세트)당 8,000원이다 (2026-12-27)
  select count(*) into v_ilseong_sets
    from public.order_items oi
    left join public.books b on b.id=oi.book_id
    join public.ilseong_app_products ap on ap.product_id=coalesce(oi.product_id,b.product_id)
   where oi.id=any(v_ids);
  if v_ilseong_sets>0 then
    select s.return_shipping_fee into v_round_trip from public.ilseong_app_settings s where s.id=1;
  end if;
  -- 미발송·배송 누락의 첫 전체 환불은 실제 결제잔액 전액을 자동 승인한다.
  v_auto := v_full and v_case.reason_code in ('buyer_remorse','seller_fault','not_delivered') and p_manual_amount is null
    and not (v_ilseong_sets>1 and v_case.requires_return and v_case.reason_code='buyer_remorse');
  if v_auto then
    v_base := v_remaining;
    v_deduction := case when v_case.requires_return and v_case.reason_code='buyer_remorse' then v_round_trip else 0 end;
    v_amount := v_base-v_deduction;
  else
    if p_manual_amount is null or p_shipping_deduction is null or length(btrim(coalesce(p_amount_note,'')))<5 then
      raise exception '일부 반품·기타 사유·금액 조정은 최종 환불액, 배송비 차감액, 계산 근거를 입력해주세요.';
    end if;
    v_amount := p_manual_amount; v_deduction := p_shipping_deduction; v_base := v_amount+v_deduction;
    if v_deduction not between 0 and v_round_trip*greatest(v_ilseong_sets,1) then
      raise exception '배송비 차감액은 0~%원이어야 합니다.',to_char(v_round_trip*greatest(v_ilseong_sets,1),'FM999,999,999');
    end if;
    if (v_case.reason_code in ('seller_fault','not_delivered') or not v_case.requires_return) and v_deduction<>0 then
      raise exception '하자·오배송 또는 회수 불필요 취소에는 반품 배송비를 차감할 수 없습니다.';
    end if;
  end if;
  if v_amount<=0 then raise exception '배송비 차감 후 환불액이 0원 이하입니다. 별도 수납·종결 방법을 확인해주세요.'; end if;
  if v_amount>v_remaining or v_base>v_remaining then raise exception '환불액과 배송비 차감액 합계가 남은 결제금액을 초과합니다.'; end if;
  update public.order_return_cases set status='approved',inspected_at=now(),inspected_by=auth.uid(),
    inspection_note=btrim(p_note),restock=coalesce(p_restock,false),amount_mode=case when v_auto then 'automatic' else 'manual' end,
    refund_base=v_base,shipping_deduction=v_deduction,refund_amount=v_amount,amount_note=nullif(btrim(p_amount_note),''),
    refunded_before=coalesce(v_order.refunded_amount,0),remaining_before=v_remaining where id=p_return_id;
  perform subook_refund_internal.log_event(p_return_id,'approved',jsonb_build_object('note',p_note,'restock',p_restock,
    'refund_base',v_base,'shipping_deduction',v_deduction,'refund_amount',v_amount,'amount_note',p_amount_note));
  return jsonb_build_object('status','approved','refund_amount',v_amount,'shipping_deduction',v_deduction);
end $function$;
-- ── 6) 판매 정보 ────────────────────────────────────────────────
create or replace function public.get_ilseong_package_offer(p_app_product_code text default 'ILSEONG_2028_SET4')
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_product record;
  v_staff boolean;
  v_preview boolean;
  v_options jsonb;
  v_stock integer;
  v_fee integer;
begin
  select s.shipping_fee into v_fee from public.ilseong_app_settings s where s.id = 1;

  select p.id, p.title, p.is_listed, ap.sale_opens_at into v_product
  from public.ilseong_app_products ap
  join public.products p on p.id = ap.product_id
  where ap.app_product_code = p_app_product_code
  order by p.is_listed desc, (ap.sale_opens_at is not null) desc, p.id desc
  limit 1;
  if not found then
    return jsonb_build_object('state', 'closed', 'shipping_fee', v_fee, 'options', '[]'::jsonb);
  end if;

  -- 공개 전에는 시험 구매 회원과 관리자만 결제까지 할 수 있다(_ilseong_app_assign_books와 같은 조건)
  v_staff := public._ilseong_app_can_preview(auth.uid());
  v_preview := v_staff and not v_product.is_listed;

  with sellable as (
    select b.id, coalesce(b.option, '') as option_label, b.price, b.original_price
    from public.books b
    where b.product_id = v_product.id
      and b.status = 'on_sale'
      and b.price is not null
      and ((v_product.is_listed and b.is_public) or v_preview)
  ),
  -- 옵션마다 가장 먼저 팔릴 세트의 가격을 대표로 삼고, 같은 가격의 남은 세트만 센다
  first_set as (
    select distinct on (option_label) option_label, id, price, original_price
    from sellable
    order by option_label, id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'option', f.option_label,
           'book_id', f.id,
           'price', f.price,
           'original_price', f.original_price,
           'stock', (select count(*) from sellable s where s.option_label = f.option_label and s.price = f.price)
         ) order by f.option_label), '[]'::jsonb),
         coalesce((select count(*) from sellable), 0)
    into v_options, v_stock
  from first_set f;

  return jsonb_build_object(
    'state', case
      when v_preview and v_stock > 0 then 'preview'
      when v_product.is_listed and v_stock > 0 then 'on_sale'
      when v_product.is_listed then 'sold_out'
      when v_product.sale_opens_at is not null then 'scheduled'
      else 'closed'
    end,
    'product_id', v_product.id,
    'title', v_product.title,
    'opens_at', case when v_product.is_listed then null else v_product.sale_opens_at end,
    'shipping_fee', v_fee,
    'options', v_options
  );
end;
$$;

revoke all on function public.get_ilseong_package_offer(text) from public;
grant execute on function public.get_ilseong_package_offer(text) to anon, authenticated, service_role;
comment on function public.get_ilseong_package_offer(text) is
  '일성월심 전용 페이지·주문서·홈 배너가 읽는 판매 정보. state: on_sale | sold_out | scheduled | closed | preview(시험 구매 회원의 공개 전 구매)';

-- ── 7) 판매 예약 ────────────────────────────────────────────────
create or replace function public.admin_schedule_ilseong_sale(p_product_ids bigint[], p_opens_at timestamptz)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_product record;
  v_count integer := 0;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  if coalesce(array_length(p_product_ids, 1), 0) = 0 then
    raise exception '예약할 상품을 골라 주세요.';
  end if;

  if p_opens_at is not null then
    if p_opens_at <= now() then
      raise exception '판매를 시작할 시각은 지금보다 뒤여야 합니다.';
    end if;
    if not coalesce((select sales_enabled from public.ilseong_app_settings where id = 1), false) then
      raise exception '일성월심 앱 패키지 판매가 꺼져 있어 예약할 수 없습니다.';
    end if;
    for v_product in
      select p.id, p.title, p.is_listed, p.cover_image_url
      from public.products p
      join public.ilseong_app_products ap on ap.product_id = p.id
      where p.id = any(p_product_ids)
    loop
      if v_product.is_listed then
        raise exception '「%」은(는) 이미 판매 중입니다.', v_product.title;
      end if;
      if nullif(btrim(coalesce(v_product.cover_image_url, '')), '') is null
         and not exists (select 1 from public.books b where b.product_id = v_product.id and nullif(btrim(coalesce(b.cover_image_url, '')), '') is not null) then
        raise exception '「%」에 표지 이미지가 없습니다.', v_product.title;
      end if;
      if not exists (select 1 from public.product_tax_rules r where r.product_id = v_product.id and r.option_label = '') then
        raise exception '「%」에 과세·면세 원가가 없습니다.', v_product.title;
      end if;
      if not exists (select 1 from public.books b where b.product_id = v_product.id and b.status = 'on_sale' and b.price is not null) then
        raise exception '「%」에 팔 수 있는 재고가 없습니다.', v_product.title;
      end if;
    end loop;
  end if;

  update public.ilseong_app_products set sale_opens_at = p_opens_at where product_id = any(p_product_ids);
  get diagnostics v_count = row_count;
  if v_count = 0 then
    raise exception '일성월심 앱 패키지 상품이 아닙니다.';
  end if;
  return jsonb_build_object('scheduled', v_count, 'opens_at', p_opens_at);
end;
$$;

revoke all on function public.admin_schedule_ilseong_sale(bigint[], timestamptz) from public, anon;
grant execute on function public.admin_schedule_ilseong_sale(bigint[], timestamptz) to authenticated, service_role;
comment on function public.admin_schedule_ilseong_sale(bigint[], timestamptz) is
  '일성월심 상품의 판매 시작 시각을 예약하거나(null이면) 예약을 푼다. 크론 subook-ilseong-sale-open이 그 시각에 공개한다';

create or replace function public.ilseong_app_open_scheduled_sales()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row record;
  v_title text;
  v_sets integer;
  v_opened integer := 0;
begin
  for v_row in
    select product_id, sale_opens_at from public.ilseong_app_products
    where sale_opens_at <= now()
    order by product_id
    for update skip locked
  loop
    begin
      -- 공개 관문(ilseong_app_guard_product_listing)이 판매 스위치와 원가를 다시 확인하고 예약 시각을 비운다
      update public.products set is_listed = true, updated_at = now()
      where id = v_row.product_id and not is_listed
      returning title into v_title;

      update public.books
      set is_public = true
      where product_id = v_row.product_id
        and status = 'on_sale'
        and not is_public
        and price is not null
        and nullif(btrim(coalesce(title, '')), '') is not null
        and nullif(btrim(coalesce(condition_grade, '')), '') is not null;
      get diagnostics v_sets = row_count;

      update public.ilseong_app_products set sale_opens_at = null where product_id = v_row.product_id;
      v_opened := v_opened + 1;
      perform public.notify_ops_slack(format('일성월심 판매를 시작했어요 — %s, 재고 %s세트', coalesce(v_title, v_row.product_id::text), v_sets));
    exception when others then
      -- 예약을 남겨 두고 다음 분에 다시 시도한다. 알림은 첫 실패에만 보낸다
      if now() < v_row.sale_opens_at + interval '1 minute' then
        perform public.notify_ops_slack(format(
          ':rotating_light: 예약한 일성월심 판매를 시작하지 못했어요 (상품 %s): %s%s어드민 > 일성월심 앱에서 확인해 주세요. 매분 다시 시도합니다.',
          v_row.product_id, left(sqlerrm, 300), E'\n'));
      end if;
    end;
  end loop;
  return v_opened;
end;
$$;

revoke all on function public.ilseong_app_open_scheduled_sales() from public, anon, authenticated;

select cron.schedule('subook-ilseong-sale-open', '* * * * *', 'select public.ilseong_app_open_scheduled_sales();');

create or replace function public.ops_cron_health_report()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_lines text[] := array[]::text[];
  v_warn integer := 0;
  v_last timestamptz;
  v_cnt bigint;
  v_name text;
  v_threshold integer;
  v_report text;
  -- 기대 pg_cron 잡과 "이 시간 안에 성공 실행이 없으면 경보" 임계(분).
  -- 주기 대비 넉넉히 잡아 일시 재시도·배포 공백은 무시한다.
  v_expected constant jsonb := jsonb_build_object(
    'subook-ga-purchase-sweep', 15,
    'subook-ilseong-sale-open', 15, -- 매분 (예약한 시각에 일성월심 판매 시작)
    'subook-expire-unpaid-orders',      120,  -- 15분 주기
    'subook-gsheet-sync-sweep',         60,   -- 5분 주기
    'subook-ai-summary-sweep',          360,  -- 30분 주기
    'subook-privacy-purge',             2880, -- 일 1회 (KST 03:17)
    'subook-settlement-due-reminder',   2880  -- 일 1회 (KST 10:00, 도래 건 없으면 침묵)
  );
begin
  -- 2-1) 기대 잡: 등록 여부 + 최근 성공 실행 여부
  for v_name, v_threshold in
    select key, value::integer from jsonb_each_text(v_expected)
  loop
    if not exists (select 1 from cron.job where jobname = v_name and active) then
      v_warn := v_warn + 1;
      v_lines := v_lines || format('· %s — 크론 미등록/비활성', v_name);
      continue;
    end if;

    select max(d.end_time) into v_last
    from cron.job_run_details d
    join cron.job j on j.jobid = d.jobid
    where j.jobname = v_name
      and d.status = 'succeeded';

    if v_last is null or v_last < now() - make_interval(mins => v_threshold) then
      v_warn := v_warn + 1;
      v_lines := v_lines || format(
        '· %s — 마지막 성공 %s',
        v_name,
        coalesce(to_char(v_last at time zone 'Asia/Seoul', 'MM-DD HH24:MI'), '기록 없음')
      );
    end if;
  end loop;

  -- 2-2) 최근 24시간 실패로 끝난 크론 실행
  select count(*) into v_cnt
  from cron.job_run_details
  where status = 'failed'
    and start_time > now() - interval '24 hours';
  if v_cnt > 0 then
    v_warn := v_warn + 1;
    v_lines := v_lines || format('· pg_cron 실패 실행 %s건 (24h)', v_cnt);
  end if;

  -- 2-3) 구글시트 아웃박스: 영구 실패 + 1시간 이상 pending 정체
  select count(*) into v_cnt from gsheet_sync_outbox where status = 'failed' and resolved_at is null;
  if v_cnt > 0 then
    v_warn := v_warn + 1;
    v_lines := v_lines || format('· 구글시트 미해결 실패 %s건 — kind·last_error 확인 후 시트 대조 필요 (일괄 재전송 금지)', v_cnt);
  end if;

  select count(*) into v_cnt
  from gsheet_sync_outbox
  where status in ('pending', 'sent') and resolved_at is null
    and created_at < now() - interval '1 hour';
  if v_cnt > 0 then
    v_warn := v_warn + 1;
    v_lines := v_lines || format('· 구글시트 전송 미확인 %s건 (1h+)', v_cnt);
  end if;

  -- 2-4) 알림톡 발송 실패 (최근 24시간)
  select count(*) into v_cnt
  from notification_logs
  where status = 'failed'
    and created_at > now() - interval '24 hours';
  if v_cnt > 0 then
    v_warn := v_warn + 1;
    v_lines := v_lines || format('· 알림톡 실패 %s건 (24h) — 어드민 알림 이력에서 재발송', v_cnt);
  end if;

  -- 2-5) 슬랙 발송 (정상일 때도 한 줄 — 리포트 부재 자체가 장애 신호)
  if v_warn = 0 then
    v_report := ':white_check_mark: 수북 자동화 정상 — 크론 7종·구글시트·알림톡 이상 없음';
  else
    v_report := format(E':rotating_light: 수북 자동화 점검 필요 %s건\n%s', v_warn, array_to_string(v_lines, E'\n'));
  end if;
  perform public.notify_ops_slack(v_report);

  return jsonb_build_object('warnings', v_warn, 'lines', to_jsonb(v_lines));
end;
$function$;
-- ── 8) 공개 관문 ────────────────────────────────────────────────
create or replace function public.ilseong_app_guard_product_listing()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.ilseong_app_products where product_id = new.id) then
    if not coalesce((select sales_enabled from public.ilseong_app_settings where id = 1), false) then
      raise exception '일성월심 앱 패키지 판매가 꺼져 있어 이 상품을 공개할 수 없습니다. 어드민 > 일성월심 앱에서 판매를 켠 뒤 공개해 주세요.';
    end if;
    -- 원가가 없으면 굿즈까지 전액 면세로 결제된다
    if not exists (select 1 from public.product_tax_rules r where r.product_id = new.id and r.option_label = '') then
      raise exception '과세·면세 원가가 없어 이 상품을 공개할 수 없습니다. 어드민 > 일성월심 앱의 3단계에서 원가를 넣어 주세요.';
    end if;
    -- 먼저 공개했으면 남은 예약은 푼다(그 뒤 판매를 멈춰도 예약 시각에 다시 열리지 않게)
    update public.ilseong_app_products set sale_opens_at = null
    where product_id = new.id and sale_opens_at is not null;
  end if;
  return new;
end;
$$;

-- ── 9) 상품 만들기(도착편·원가)와 재고 더하기 ───────────────────
create or replace function public.admin_create_ilseong_store_product(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
set statement_timeout = '120s'
as $$
declare
  v_title text := nullif(btrim(coalesce(p_payload->>'title', '')), '');
  v_code text := btrim(coalesce(p_payload->>'app_product_code', ''));
  v_original integer;
  v_quantity integer;
  v_listed boolean := coalesce((p_payload->>'listed')::boolean, false);
  v_shipment bigint;
  v_last bigint;
  v_product_id bigint;
  v_base jsonb;
  v_items jsonb := '[]'::jsonb;
  v_left integer;
  v_registered jsonb;
  v_is_listed boolean;
  -- 추가 구성(도착편처럼 세트에 교재를 더한 옵션): { label, price_add, quantity }
  v_extra jsonb := case when jsonb_typeof(p_payload->'extra_option') = 'object' then p_payload->'extra_option' end;
  v_extra_label text;
  v_extra_add integer := 0;
  v_extra_quantity integer := 0;
  v_price integer;
  -- 과세·면세 원가: { taxable_cost, tax_free_cost }
  v_tax jsonb := case when jsonb_typeof(p_payload->'tax') = 'object' then p_payload->'tax' end;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  if v_title is null then
    raise exception '상품 이름을 넣어 주세요.';
  end if;
  if v_code !~ '^[A-Za-z0-9_.:-]{1,64}$' then
    raise exception '어느 앱 상품을 여는 상품인지 골라 주세요.';
  end if;
  if coalesce(p_payload->>'original_price', '') !~ '^\s*[0-9]{1,9}\s*$' or coalesce(p_payload->>'quantity', '') !~ '^\s*[0-9]{1,5}\s*$' then
    raise exception '정가와 수량은 숫자로 넣어 주세요.';
  end if;
  v_original := btrim(p_payload->>'original_price')::integer;
  v_quantity := btrim(p_payload->>'quantity')::integer;
  if v_original < 1 then
    raise exception '정가를 넣어 주세요.';
  end if;
  if v_quantity < 1 or v_quantity > 5000 then
    raise exception '수량은 1–5000 사이로 넣어 주세요.';
  end if;

  if v_extra is not null then
    v_extra_label := nullif(btrim(coalesce(v_extra->>'label', '')), '');
    if v_extra_label is null or length(v_extra_label) > 60 or position(',' in v_extra_label) > 0 then
      raise exception '추가 구성의 이름을 쉼표 없이 60자 안으로 넣어 주세요.';
    end if;
    if coalesce(v_extra->>'price_add', '') !~ '^\s*[0-9]{1,8}\s*$' or coalesce(v_extra->>'quantity', '') !~ '^\s*[0-9]{1,5}\s*$' then
      raise exception '추가 구성의 금액과 수량은 숫자로 넣어 주세요.';
    end if;
    v_extra_add := btrim(v_extra->>'price_add')::integer;
    v_extra_quantity := btrim(v_extra->>'quantity')::integer;
    if v_extra_add < 1 then
      raise exception '추가 구성의 금액을 넣어 주세요.';
    end if;
    if v_extra_quantity < 1 or v_extra_quantity > 5000 then
      raise exception '추가 구성의 수량은 1–5000 사이로 넣어 주세요.';
    end if;
  end if;

  -- 수북이 직접 파는 재고는 "수북 자체 매입" 묶음에 둔다(판매자 없음 · 팔려도 정산을 만들지 않는다)
  select id into v_shipment from public.shipments where is_direct_purchase order by id limit 1;
  if v_shipment is null then
    raise exception '수북 자체 매입 묶음이 없어 상품을 만들 수 없습니다.';
  end if;

  select coalesce(max(id), 0) into v_last from public.products;

  -- 늘 숨긴 채로 만든다. 공개는 원가까지 넣은 뒤 아래에서 관문을 거쳐 한다
  v_base := jsonb_build_object(
    'title', v_title,
    'subject', p_payload->>'subject',
    'brand', p_payload->>'brand',
    'book_type', p_payload->>'book_type',
    'original_price', v_original,
    'discount_type', coalesce(nullif(p_payload->>'discount_type', ''), 'none'),
    'discount_value', p_payload->>'discount_value',
    'option', '',
    'cover_image_url', p_payload->>'cover_image_url',
    'inspection_image_urls', coalesce(p_payload->'inspection_image_urls', '[]'::jsonb),
    'is_public', false
  );
  -- 등록 함수는 한 줄에 999권까지 만든다. 넘는 수량은 같은 상품을 여러 줄로 나눠 보낸다(둘째 줄부터는 같은 상품에 재고가 붙는다)
  v_left := v_quantity;
  while v_left > 0 loop
    v_items := v_items || jsonb_build_array(v_base || jsonb_build_object('quantity', least(v_left, 999)));
    v_left := v_left - least(v_left, 999);
  end loop;
  -- 추가 구성은 같은 상품의 다른 옵션. 정가와 판매가에 추가 금액이 그대로 더해지도록 할인은 원 단위로 바꿔 넣는다
  if v_extra is not null then
    v_price := public._register_compute_price(v_original, v_base->>'discount_type', nullif(btrim(coalesce(v_base->>'discount_value', '')), '')::integer);
    v_left := v_extra_quantity;
    while v_left > 0 loop
      v_items := v_items || jsonb_build_array(v_base || jsonb_build_object(
        'option', v_extra_label,
        'original_price', v_original + v_extra_add,
        'discount_type', case when v_price < v_original then 'amount' else 'none' end,
        'discount_value', case when v_price < v_original then (v_original - v_price)::text else '' end,
        'quantity', least(v_left, 999)));
      v_left := v_left - least(v_left, 999);
    end loop;
  end if;
  v_registered := public.admin_register_customer_inventory(v_shipment, jsonb_build_object('new_products', v_items));

  select id into v_product_id from public.products where id > v_last and title = v_title order by id limit 1;
  if v_product_id is null then
    -- 등록 함수가 새 상품을 만들지 않고 있던 상품에 재고를 붙였다. 예외로 그 재고까지 되돌린다
    raise exception '같은 이름의 상품이 이미 있어요. 이름을 바꾸거나, 상품 재고에서 그 상품에 재고를 더해 주세요.';
  end if;

  perform public.admin_set_ilseong_app_product(v_product_id, true, v_code);

  if v_tax is not null then
    perform public.admin_set_product_tax_rule(v_product_id, '',
      (v_tax->>'taxable_cost')::numeric, (v_tax->>'tax_free_cost')::numeric, 0, null);
    if v_extra is not null then
      -- 추가 구성은 교재라 더한 금액 전부가 면세다
      perform public.admin_set_product_tax_rule(v_product_id, v_extra_label,
        (v_tax->>'taxable_cost')::numeric, (v_tax->>'tax_free_cost')::numeric, v_extra_add, null);
    end if;
  end if;

  if v_listed and coalesce((select sales_enabled from public.ilseong_app_settings where id = 1), false) then
    perform public.admin_bulk_set_products_visibility(array[v_product_id], true);
  end if;

  select is_listed into v_is_listed from public.products where id = v_product_id;
  return jsonb_build_object(
    'product_id', v_product_id,
    'title', v_title,
    'app_product_code', v_code,
    'created_books', coalesce((v_registered->>'created_books')::integer, 0),
    'is_listed', coalesce(v_is_listed, false)
  );
end;
$$;

revoke all on function public.admin_create_ilseong_store_product(jsonb) from public, anon;
grant execute on function public.admin_create_ilseong_store_product(jsonb) to authenticated, service_role;

create or replace function public.admin_add_ilseong_store_stock(p_product_id bigint, p_option_label text, p_quantity integer)
returns jsonb
language plpgsql
security definer
set search_path = public
set statement_timeout = '120s'
as $$
declare
  v_option text := coalesce(btrim(p_option_label), '');
  v_product record;
  v_model record;
  v_result jsonb;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  if p_quantity is null or p_quantity < 1 or p_quantity > 5000 then
    raise exception '수량은 1–5000 사이로 넣어 주세요.';
  end if;
  select p.id, p.is_listed into v_product
  from public.products p join public.ilseong_app_products ap on ap.product_id = p.id
  where p.id = p_product_id;
  if not found then
    raise exception '일성월심 앱 패키지 상품이 아닙니다.';
  end if;

  -- 가장 최근에 넣은 같은 구성의 가격·표지·묶음을 그대로 쓴다
  select b.shipment_id, b.price, b.original_price, b.discount_type, b.discount_value, b.cover_image_url into v_model
  from public.books b
  where b.product_id = p_product_id and coalesce(b.option, '') = v_option and b.price is not null
  order by b.id desc
  limit 1;
  if not found then
    raise exception '이 상품에 없는 구성입니다.';
  end if;

  v_result := public.admin_register_customer_inventory(v_model.shipment_id, jsonb_build_object(
    'existing_additions', jsonb_build_array(jsonb_build_object(
      'product_id', p_product_id,
      'cover_image_url', v_model.cover_image_url,
      'is_public', v_product.is_listed,
      'options', jsonb_build_array(jsonb_build_object(
        'option', v_option,
        'quantity', p_quantity,
        'price', v_model.price,
        'original_price', v_model.original_price,
        'discount_type', v_model.discount_type,
        'discount_value', v_model.discount_value
      ))
    ))
  ));
  return jsonb_build_object('created_books', coalesce((v_result->>'created_books')::integer, 0));
end;
$$;

revoke all on function public.admin_add_ilseong_store_stock(bigint, text, integer) from public, anon;
grant execute on function public.admin_add_ilseong_store_stock(bigint, text, integer) to authenticated, service_role;
comment on function public.admin_add_ilseong_store_stock(bigint, text, integer) is
  '일성월심 상품의 있는 구성(옵션)에 재고를 더한다. 가격·표지는 그 구성의 최근 재고를 따른다';

create or replace function public.admin_get_ilseong_store_stock(p_product_ids bigint[])
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  -- { 상품 번호: { cover, options: [{ label, price, original_price, on_sale, visible }] } }
  -- on_sale = 팔 수 있는 재고, visible = 그 가운데 사이트에 보이는 것. 다 팔린 구성도 남겨 둔다
  return coalesce((
    select jsonb_object_agg(p.id::text, jsonb_build_object(
      'cover', coalesce(
        nullif(btrim(coalesce(p.cover_image_url, '')), ''),
        (select b.cover_image_url from public.books b
          where b.product_id = p.id and nullif(btrim(coalesce(b.cover_image_url, '')), '') is not null
          order by b.id desc limit 1)),
      'options', coalesce((
        select jsonb_agg(to_jsonb(o) order by o.label)
        from (
          select coalesce(b.option, '') as label,
                 (array_agg(b.price order by b.id desc))[1] as price,
                 (array_agg(b.original_price order by b.id desc))[1] as original_price,
                 count(*) filter (where b.status = 'on_sale')::integer as on_sale,
                 count(*) filter (where b.status = 'on_sale' and b.is_public)::integer as visible
          from public.books b
          where b.product_id = p.id
          group by coalesce(b.option, '')
        ) o), '[]'::jsonb)))
    from public.products p
    where p.id = any(p_product_ids)
  ), '{}'::jsonb);
end;
$$;

revoke all on function public.admin_get_ilseong_store_stock(bigint[]) from public, anon;
grant execute on function public.admin_get_ilseong_store_stock(bigint[]) to authenticated, service_role;
comment on function public.admin_get_ilseong_store_stock(bigint[]) is
  '일성월심 앱 화면: 이어진 상품들의 표지와 구성(옵션)별 가격·재고';

-- ── 10) 등록 지연 알림 · 판매 끄기 · 관리 화면 정보 ─────────────
create or replace function public.ilseong_app_finish_job(p_job_id bigint, p_error text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_job public.ilseong_app_jobs%rowtype;
  v_order_number text;
  v_delay interval;
  c_max_attempts constant integer := 12;
begin
  select * into v_job from public.ilseong_app_jobs where id = p_job_id for update;
  if not found then
    return null;
  end if;

  if p_error is null then
    if public._ilseong_app_order_outstanding(v_job.order_id) then
      -- 처리 중 새 일이 생겼다(예: 환불). 곧 다시 처리한다.
      if v_job.attempts >= c_max_attempts then
        p_error := '처리 후에도 남은 작업이 계속 있습니다.';
      else
        update public.ilseong_app_jobs
        set next_attempt_at = now(), locked_until = null, last_error = null, updated_at = now()
        where id = p_job_id
        returning * into v_job;
        return jsonb_build_object('id', v_job.id, 'status', v_job.status, 'again', true);
      end if;
    else
      update public.ilseong_app_jobs
      set status = 'done', done_at = now(), locked_until = null, last_error = null, updated_at = now()
      where id = p_job_id
      returning * into v_job;
      return jsonb_build_object('id', v_job.id, 'status', v_job.status);
    end if;
  end if;

  if v_job.attempts >= c_max_attempts then
    update public.ilseong_app_jobs
    set status = 'failed', locked_until = null, last_error = left(p_error, 1000), updated_at = now()
    where id = p_job_id
    returning * into v_job;

    select order_number into v_order_number from public.orders where id = v_job.order_id;
    perform public.notify_ops_slack(format(
      ':rotating_light: 일성월심 앱 코드 처리 %s회 실패 — 주문 %s%s오류: %s%s어드민 > 일성월심 앱에서 다시 시도해 주세요.',
      v_job.attempts, coalesce(v_order_number, v_job.order_id::text), E'\n', left(p_error, 300), E'\n'));
  else
    v_delay := make_interval(mins => least(360, power(2, greatest(v_job.attempts, 1) - 1)::integer));
    update public.ilseong_app_jobs
    set next_attempt_at = now() + v_delay, locked_until = null, last_error = left(p_error, 1000), updated_at = now()
    where id = p_job_id
    returning * into v_job;

    -- 12회(약 20시간)를 다 쓰기 전에 먼저 알린다: 다시 해도 같은 오류면 첫 실패에, 그 밖에는 네 번째 실패(약 7분)에 한 번
    if v_job.attempts = 4 or (v_job.attempts = 1 and p_error like '[확인 필요]%') then
      select order_number into v_order_number from public.orders where id = v_job.order_id;
      perform public.notify_ops_slack(format(
        ':warning: 일성월심 앱 등록이 늦어지고 있어요 — 주문 %s%s오류: %s%s자동으로 계속 다시 시도합니다.',
        coalesce(v_order_number, v_job.order_id::text), E'\n', left(p_error, 300), E'\n'));
    end if;
  end if;

  return jsonb_build_object('id', v_job.id, 'status', v_job.status, 'next_attempt_at', v_job.next_attempt_at,
    'attempts', v_job.attempts);
end;
$function$;
create or replace function public.ilseong_app_save_settings(p_sales_enabled boolean, p_refund_policy text, p_app_download_url text, p_actor uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_url text := nullif(btrim(coalesce(p_app_download_url, '')), '');
begin
  if p_refund_policy is not null and p_refund_policy not in ('revoke_access', 'revoke_unredeemed', 'none') then
    raise exception '환불 처리 방식이 올바르지 않습니다.';
  end if;
  if v_url is not null and v_url !~ '^https://' then
    raise exception '앱 받는 곳 주소는 https://로 시작해야 합니다.';
  end if;

  update public.ilseong_app_settings
  set sales_enabled = coalesce(p_sales_enabled, sales_enabled),
      refund_policy = coalesce(p_refund_policy, refund_policy),
      app_download_url = v_url,
      updated_at = now(),
      updated_by = p_actor
  where id = 1;

  if p_sales_enabled is false then
    update public.products p set is_listed = false
    where p.is_listed and exists (select 1 from public.ilseong_app_products ap where ap.product_id = p.id);
    -- 판매 예약도 함께 푼다
    update public.ilseong_app_products set sale_opens_at = null where sale_opens_at is not null;
  end if;

  return public.ilseong_app_get_settings();
end;
$function$;
create or replace function public.ilseong_app_admin_overview()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'settings', public.ilseong_app_get_settings(),
    'test_buyer_email', (select m.email from public.ilseong_app_settings s
      join public.member_profiles m on m.user_id = s.test_buyer_id where s.id = 1),
    'counts', jsonb_build_object(
      'pending', (select count(*) from public.ilseong_app_jobs where status = 'pending'),
      'failed', (select count(*) from public.ilseong_app_jobs where status = 'failed'),
      'lines_pending', (select count(*) from public.order_app_codes where status = 'pending' and revoke_requested_at is null),
      'lines_issued', (select count(*) from public.order_app_codes where status = 'issued'),
      'lines_redeemed', (select count(*) from public.order_app_codes where status = 'redeemed'),
      'lines_revoked', (select count(*) from public.order_app_codes where status = 'revoked')
    ),
    'jobs', coalesce((
      select jsonb_agg(x order by x->>'status' desc, (x->>'next_attempt_at'))
      from (
        select jsonb_build_object(
          'id', j.id, 'order_id', j.order_id, 'order_number', o.order_number, 'status', j.status,
          'attempts', j.attempts, 'next_attempt_at', j.next_attempt_at, 'last_error', j.last_error,
          'updated_at', j.updated_at
        ) as x
        from public.ilseong_app_jobs j
        join public.orders o on o.id = j.order_id
        where j.status in ('pending', 'failed')
        order by j.updated_at desc
        limit 50
      ) t
    ), '[]'::jsonb),
    'products', coalesce((
      select jsonb_agg(jsonb_build_object(
        'product_id', p.id, 'title', p.title, 'option', p.option, 'status', p.status,
        'is_listed', p.is_listed, 'app_product_code', ap.app_product_code,
        'sale_opens_at', ap.sale_opens_at
      ) order by p.id)
      from public.ilseong_app_products ap
      join public.products p on p.id = ap.product_id
    ), '[]'::jsonb)
  );
$function$;
commit;
