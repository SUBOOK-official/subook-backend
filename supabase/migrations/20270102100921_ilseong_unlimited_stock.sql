-- 일성월심 패키지: 일련번호 없이, 재고 제한 없이 판다 (2027-01-02 대표·운영진 결정)
--
-- 배경
--   일성월심 상품 만들기·재고 더하기가 일반 교재 등록 함수(admin_register_customer_inventory)를 거쳐
--   세트마다 일련번호가 붙었다. 재고 100세트가 6005~6104번을 차지해 중고 교재 등록이 6005번에서 막혔다.
--   패키지는 번호로 실물을 찾지 않고, 정해진 재고 수량도 없다.
--
-- 바꾸는 것
--   1) _ilseong_store_release_serials: 일성월심 세트의 일련번호를 비우고 자동 번호를 그 앞으로 되돌린다.
--   2) _ilseong_store_top_up: 구성(옵션)마다 팔 수 있는 세트를 모자라는 만큼 번호 없이 만든다.
--   3) _ilseong_app_assign_books: 주문 수량만큼 그 자리에서 채운 뒤 배정한다 → 품절이 없다.
--      (결제 세션의 금액 확인 호출에서도 세트는 만들어진다. 주문·결제 정보는 여전히 쓰지 않는다.)
--   4) ilseong_app_open_scheduled_sales(매분): 주문을 거치지 않고 줄어든 세트를 다시 채운다.
--   5) get_ilseong_package_offer: 남은 수량 대신 한 번에 살 수 있는 최대 수량(99)을 돌려준다.
--   6) admin_create_ilseong_store_product · admin_add_ilseong_store_stock: 수량을 받지 않고 번호를 쓰지 않는다.
--   7) 지금 있는 일성월심 세트의 번호를 비운다(6005~6104).
--
-- 세트 한 개는 지금처럼 books 한 줄이다. 주문·환불·반품·앱 교재 등록은 그대로 그 줄을 쓴다.

-- ── 1) 일련번호 돌려놓기 ─────────────────────────────────────────
create or replace function public._ilseong_store_release_serials(p_product_id bigint)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_serials integer[];
  v_min integer;
begin
  if not exists (select 1 from public.ilseong_app_products where product_id = p_product_id) then
    return 0;
  end if;

  select array_agg(b.serial_number order by b.serial_number), min(b.serial_number)
    into v_serials, v_min
  from public.books b
  where b.product_id = p_product_id and b.serial_number is not null;
  if v_serials is null then
    return 0;
  end if;

  -- 구글시트 재고 기록은 일련번호가 키다. 이 번호로 남은 기록을 끝난 것으로 표시해야
  -- 같은 번호를 받은 중고 교재가 다시 기록된다(아직 보내지 않은 것은 이 표시로 보내지 않게 된다)
  update public.gsheet_sync_outbox o
  set resolved_at = now(),
      resolution_note = '일성월심 세트의 일련번호를 비움'
  where o.kind = 'inventory'
    and o.resolved_at is null
    and o.dedupe_key = any (select s::text from unnest(v_serials) as s);

  update public.books
  set serial_number = null
  where product_id = p_product_id and serial_number is not null;

  -- 자동 번호는 비운 번호부터 다시 쓰이게 되돌린다. 그 뒤로 번호를 받은 다른 교재가 있으면 그대로 둔다
  -- (되돌려도 _next_book_serial이 쓰인 번호를 건너뛰므로 번호가 겹치지는 않는다)
  if v_min > 1
     and (select last_value from public.books_serial_number_seq) >= v_min
     and not exists (select 1 from public.books where serial_number >= v_min) then
    perform setval('public.books_serial_number_seq', v_min - 1);
  end if;

  return array_length(v_serials, 1);
end;
$$;

revoke all on function public._ilseong_store_release_serials(bigint) from public, anon, authenticated;
comment on function public._ilseong_store_release_serials(bigint) is
  '일성월심 상품의 세트에 붙은 일련번호를 비우고 자동 번호를 되돌린다. 일성월심 세트는 번호 없이 판다';

-- ── 2) 세트 채우기 ───────────────────────────────────────────────
create or replace function public._ilseong_store_top_up(
  p_product_id bigint,
  p_option text,
  p_wanted integer default 0,
  p_revive boolean default false
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  -- 주문이 없을 때도 구성마다 남겨 두는 세트 수. 전용 페이지와 주문서가 살 수 있는 세트 하나를 가리켜야 해서 0으로 두지 않는다
  c_spare constant integer := 10;
  -- 한 번에 살 수 있는 최대 수량(전용 페이지와 같다). 그보다 많이 달라는 호출로 세트가 끝없이 생기지 않게 한다
  c_max_order constant integer := 99;
  v_option text := coalesce(btrim(p_option), '');
  v_listed boolean;
  v_model public.books%rowtype;
  v_have integer;
  v_need integer;
  v_ids bigint[];
begin
  select p.is_listed into v_listed
  from public.products p
  join public.ilseong_app_products ap on ap.product_id = p.id
  where p.id = p_product_id;
  if not found then
    return 0;
  end if;

  -- 주문 배정(_ilseong_app_assign_books)과 같은 잠금. 같은 트랜잭션에서 다시 잡으면 기다리지 않는다
  perform pg_advisory_xact_lock(hashtext('ilseong_app_stock'));

  -- 본으로 삼는 세트: 지금 가장 먼저 팔릴 세트(전용 페이지가 가격을 읽는 세트와 같다)
  select b.* into v_model
  from public.books b
  where b.product_id = p_product_id
    and coalesce(b.option, '') = v_option
    and b.status = 'on_sale'
    and b.price is not null
    and (b.is_public or not v_listed)
    and not exists (
      select 1
      from public.order_items oi
      join public.orders o on o.id = oi.order_id
      where oi.book_id = b.id
        and oi.refunded_at is null
        and o.status not in ('cancelled', 'refunded')
    )
  order by b.id
  limit 1;

  if not found then
    -- 팔 수 있는 세트가 하나도 없는 구성은 스스로 되살리지 않는다(구성을 내린 것일 수 있다).
    -- 관리자가 다시 채우라고 했을 때만 가장 최근 세트를 본으로 삼는다
    if not p_revive then
      return 0;
    end if;
    select b.* into v_model
    from public.books b
    where b.product_id = p_product_id
      and coalesce(b.option, '') = v_option
      and b.status <> 'discarded'
      and b.price is not null
    order by b.id desc
    limit 1;
    if not found then
      return 0;
    end if;
  end if;

  select count(*)::integer into v_have
  from public.books b
  where b.product_id = p_product_id
    and coalesce(b.option, '') = v_option
    and b.status = 'on_sale'
    and b.price = v_model.price
    and (b.is_public or not v_listed)
    and not exists (
      select 1
      from public.order_items oi
      join public.orders o on o.id = oi.order_id
      where oi.book_id = b.id
        and oi.refunded_at is null
        and o.status not in ('cancelled', 'refunded')
    );

  v_need := c_spare + least(greatest(coalesce(p_wanted, 0), 0), c_max_order) - v_have;
  if v_need <= 0 then
    return 0;
  end if;

  -- 일련번호와 창고 위치는 비워 둔다(번호 없는 줄은 구글시트 재고 기록에도 들어가지 않는다)
  with made as (
    insert into public.books (
      shipment_id, product_id, title, option, subject, subject_detail, brand, book_type,
      published_year, instructor_name, original_price, price, discount_type, discount_value,
      condition_grade, cover_image_url, inspection_image_urls, status, is_public, inspected_at
    )
    select
      v_model.shipment_id, v_model.product_id, v_model.title, v_model.option, v_model.subject,
      v_model.subject_detail, v_model.brand, v_model.book_type, v_model.published_year,
      v_model.instructor_name, v_model.original_price, v_model.price, v_model.discount_type,
      v_model.discount_value, v_model.condition_grade, v_model.cover_image_url,
      v_model.inspection_image_urls, 'on_sale', v_listed, now()
    from generate_series(1, v_need)
    returning id
  )
  select array_agg(id) into v_ids from made;

  -- 주문 중에 만들어지면 구매자가 등록자로 남는다. 사람이 등록한 교재가 아니므로 등록자 기록은 두지 않는다
  delete from public.book_registration_log where book_id = any (v_ids);

  return v_need;
end;
$$;

revoke all on function public._ilseong_store_top_up(bigint, text, integer, boolean) from public, anon, authenticated;
comment on function public._ilseong_store_top_up(bigint, text, integer, boolean) is
  '일성월심 상품의 한 구성(옵션)에 팔 수 있는 세트가 (여유 10 + 주문 수량)보다 적으면 모자라는 만큼 번호 없이 만든다. 만든 수를 돌려준다';

create or replace function public._ilseong_store_keep_stock()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row record;
  v_made integer := 0;
begin
  for v_row in
    select distinct b.product_id, coalesce(b.option, '') as option_label
    from public.books b
    join public.ilseong_app_products ap on ap.product_id = b.product_id
    where b.status = 'on_sale' and b.price is not null
    order by 1, 2
  loop
    v_made := v_made + public._ilseong_store_top_up(v_row.product_id, v_row.option_label);
  end loop;
  return v_made;
end;
$$;

revoke all on function public._ilseong_store_keep_stock() from public, anon, authenticated;
comment on function public._ilseong_store_keep_stock() is
  '모든 일성월심 상품의 구성마다 여유 세트를 채운다. 매분 작업(ilseong_app_open_scheduled_sales)과 상품 만들기가 부른다';

-- ── 3) 주문 배정: 모자라면 그 자리에서 만든다 ────────────────────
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
    -- 재고 제한 없이 판다(2027-01-02): 주문 수량만큼 모자라면 그 자리에서 세트를 만든다.
    -- 만들지 못해도 남은 세트로 주문은 이어 가고 운영 채널에 알린다
    begin
      perform public._ilseong_store_top_up(v_group.product_id, v_group.option_label, v_group.wanted);
    exception when others then
      perform public.notify_ops_slack(format(
        ':rotating_light: 일성월심 세트를 자동으로 채우지 못했어요 (상품 %s): %s%s남은 세트가 다 팔리면 품절로 보입니다.',
        v_group.product_id, left(sqlerrm, 300), E'\n'));
    end;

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
  '일성월심 주문의 책 번호를 같은 상품·옵션·가격의 세트로 다시 배정한다. 모자라면 만들어서 배정한다(재고 제한 없음). 일성월심이 없으면 null. create_order_core 전용';

-- ── 4) 매분 작업: 예약 판매 열기 + 여유 세트 채우기 ──────────────
create or replace function public.ilseong_app_open_scheduled_sales()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row record;
  v_title text;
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

      update public.ilseong_app_products set sale_opens_at = null where product_id = v_row.product_id;
      v_opened := v_opened + 1;
      perform public.notify_ops_slack(format('일성월심 판매를 시작했어요 — %s', coalesce(v_title, v_row.product_id::text)));
    exception when others then
      -- 예약을 남겨 두고 다음 분에 다시 시도한다. 알림은 첫 실패에만 보낸다
      if now() < v_row.sale_opens_at + interval '1 minute' then
        perform public.notify_ops_slack(format(
          ':rotating_light: 예약한 일성월심 판매를 시작하지 못했어요 (상품 %s): %s%s어드민 > 일성월심 앱에서 확인해 주세요. 매분 다시 시도합니다.',
          v_row.product_id, left(sqlerrm, 300), E'\n'));
      end if;
    end;
  end loop;

  -- 재고 제한 없이 판다(2027-01-02): 주문은 배정할 때 스스로 채우고, 여기서는 주문을 거치지 않고
  -- 줄어든 세트(취소 주문 복원 등)를 다시 채운다. 실패해도 예약 판매는 막지 않는다(주문 쪽이 실패를 알린다)
  begin
    perform public._ilseong_store_keep_stock();
  exception when others then
    null;
  end;

  return v_opened;
end;
$$;

-- ── 5) 판매 정보: 남은 수량 대신 한 번에 살 수 있는 최대 수량 ────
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
  -- 옵션마다 가장 먼저 팔릴 세트의 가격을 대표로 삼는다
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
           -- 재고 제한 없이 판다(2027-01-02): 남은 수량이 아니라 한 번에 살 수 있는 최대 수량이다.
           -- 주문할 때 모자라는 세트는 서버가 만든다(_ilseong_store_top_up)
           'stock', 99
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

-- ── 6) 상품 만들기 · 재고 더하기 ─────────────────────────────────
-- 수량(quantity)은 예전 화면이 보내도 쓰지 않는다. 구성마다 한 세트만 등록 함수로 만들고
-- 나머지는 번호 없이 채운다. 등록 함수가 붙인 번호는 곧바로 돌려놓는다.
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
  v_listed boolean := coalesce((p_payload->>'listed')::boolean, false);
  v_shipment bigint;
  v_last bigint;
  v_product_id bigint;
  v_base jsonb;
  v_items jsonb;
  v_registered jsonb;
  v_is_listed boolean;
  -- 추가 구성(도착편처럼 세트에 교재를 더한 옵션): { label, price_add }
  v_extra jsonb := case when jsonb_typeof(p_payload->'extra_option') = 'object' then p_payload->'extra_option' end;
  v_extra_label text;
  v_extra_add integer := 0;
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
  if coalesce(p_payload->>'original_price', '') !~ '^\s*[0-9]{1,9}\s*$' then
    raise exception '정가는 숫자로 넣어 주세요.';
  end if;
  v_original := btrim(p_payload->>'original_price')::integer;
  if v_original < 1 then
    raise exception '정가를 넣어 주세요.';
  end if;

  if v_extra is not null then
    v_extra_label := nullif(btrim(coalesce(v_extra->>'label', '')), '');
    if v_extra_label is null or length(v_extra_label) > 60 or position(',' in v_extra_label) > 0 then
      raise exception '추가 구성의 이름을 쉼표 없이 60자 안으로 넣어 주세요.';
    end if;
    if coalesce(v_extra->>'price_add', '') !~ '^\s*[0-9]{1,8}\s*$' then
      raise exception '추가 구성의 금액은 숫자로 넣어 주세요.';
    end if;
    v_extra_add := btrim(v_extra->>'price_add')::integer;
    if v_extra_add < 1 then
      raise exception '추가 구성의 금액을 넣어 주세요.';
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
    'is_public', false,
    'quantity', 1
  );
  v_items := jsonb_build_array(v_base);
  -- 추가 구성은 같은 상품의 다른 옵션. 정가와 판매가에 추가 금액이 그대로 더해지도록 할인은 원 단위로 바꿔 넣는다
  if v_extra is not null then
    v_price := public._register_compute_price(v_original, v_base->>'discount_type', nullif(btrim(coalesce(v_base->>'discount_value', '')), '')::integer);
    v_items := v_items || jsonb_build_array(v_base || jsonb_build_object(
      'option', v_extra_label,
      'original_price', v_original + v_extra_add,
      'discount_type', case when v_price < v_original then 'amount' else 'none' end,
      'discount_value', case when v_price < v_original then (v_original - v_price)::text else '' end));
  end if;
  v_registered := public.admin_register_customer_inventory(v_shipment, jsonb_build_object('new_products', v_items));

  select id into v_product_id from public.products where id > v_last and title = v_title order by id limit 1;
  if v_product_id is null then
    -- 등록 함수가 새 상품을 만들지 않고 있던 상품에 재고를 붙였다. 예외로 그 재고까지 되돌린다
    raise exception '같은 이름의 상품이 이미 있어요. 이름을 바꾸거나, 있는 상품을 이 학습지에 이어 주세요.';
  end if;

  perform public.admin_set_ilseong_app_product(v_product_id, true, v_code);

  -- 일성월심은 번호 없이, 재고 제한 없이 판다: 등록 함수가 붙인 번호를 돌려놓고 여유 세트를 채운다
  perform public._ilseong_store_release_serials(v_product_id);
  perform public._ilseong_store_keep_stock();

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
  v_made integer;
begin
  if not public.is_admin_user() then
    raise exception 'Admin access required';
  end if;
  if not exists (select 1 from public.ilseong_app_products where product_id = p_product_id) then
    raise exception '일성월심 앱 패키지 상품이 아닙니다.';
  end if;
  if not exists (
    select 1 from public.books b
    where b.product_id = p_product_id and coalesce(b.option, '') = v_option
      and b.status <> 'discarded' and b.price is not null
  ) then
    raise exception '이 상품에 없는 구성입니다.';
  end if;

  -- 재고 제한 없이 판다(2027-01-02): 수량(p_quantity)은 예전 화면이 보내도 쓰지 않는다.
  -- 팔 수 있는 세트가 하나도 없게 된 구성을 다시 살릴 때 쓴다. 가격·표지는 그 구성의 가장 최근 세트를 따른다
  v_made := public._ilseong_store_top_up(p_product_id, v_option, 0, true);
  return jsonb_build_object('created_books', v_made);
end;
$$;

revoke all on function public.admin_add_ilseong_store_stock(bigint, text, integer) from public, anon;
grant execute on function public.admin_add_ilseong_store_stock(bigint, text, integer) to authenticated, service_role;
comment on function public.admin_add_ilseong_store_stock(bigint, text, integer) is
  '일성월심 상품의 한 구성(옵션)에 여유 세트를 다시 채운다(번호 없음). 수량 인자는 쓰지 않는다 — 재고 제한 없이 판다';

-- ── 7) 지금 있는 일성월심 세트의 번호 비우기 ─────────────────────
do $$
declare
  v_product_id bigint;
begin
  for v_product_id in select product_id from public.ilseong_app_products order by product_id loop
    perform public._ilseong_store_release_serials(v_product_id);
  end loop;
end;
$$;
