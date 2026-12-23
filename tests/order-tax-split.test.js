// 주문 과세·면세 구분(20261223025703_order_tax_split + 20261223032044_order_tax_split_exact_division):
// 대표가 준 금액 예시가 원 단위까지 나오는지,
// 주문·품목·환불에 구분이 남는지, 계산이 실패해도 주문이 만들어지는지를 PGlite PostgreSQL에서 실제로 실행해 확인한다.
// 운영 DB에는 접속하지 않는다.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PGlite } from '@electric-sql/pglite';

const readMigration = (name) => readFileSync(new URL(`../supabase/migrations/${name}.sql`, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
const migrations = [readMigration('20261223025703_order_tax_split'), readMigration('20261223032044_order_tax_split_exact_division')];

const db = new PGlite();
const member = '00000000-0000-0000-0000-0000000000aa';
const rows = async (sql, params = []) => (await db.query(sql, params)).rows;
const one = async (sql, params = []) => (await rows(sql, params))[0];
const result = async (sql, params = []) => (await one(sql, params)).result;

// 일성월심 세트 원가(대표 답변 2026-12-23)
const GOODS = 17498;
const BOOKS_BASE = 57657.6;
const BOOKS_WITH_ARRIVAL = 62604.3;

const split = (bookIds, { couponIds = [], coupon = 0, points = 0, fee = 0 } = {}) =>
  result('select public.compute_order_tax_split($1::bigint[],$2::bigint[],$3,$4,$5) as result', [bookIds, couponIds, coupon, points, fee]);
const amounts = (value) => ({ taxFree: value.tax_free_amount, supply: value.taxable_supply_amount, vat: value.vat_amount });
const core = (bookIds, { validateOnly = false, couponId = null, points = 0, method = 'card' } = {}) =>
  result(
    `select public.create_order_core($1::uuid,$2::bigint[],$3::integer[],'구매자','01012345678','06200','주소','','',
      $4,$5,null,null,null,null,$6,false,$7) as result`,
    [member, bookIds, bookIds.map(() => 1), method, couponId, validateOnly, points],
  );
const confirm = (orderNumber, amount, raw) =>
  result("select public.confirm_pg_payment($1,$2,$3,'nicepay',$4::jsonb) as result", [orderNumber, `tid-${orderNumber}`, amount, JSON.stringify(raw)]);
const refund = (orderId, itemIds, amount = null, validateOnly = false) =>
  result('select subook_refund_internal.admin_refund_order_items($1,$2::bigint[],$3,$4,false,$5,true) as result', [orderId, itemIds, amount, '시험용 환불', validateOnly]);
const order = (id) => one('select * from public.orders where id=$1', [id]);
const items = (id) => rows('select id, book_id, total_price, tax_free_amount, taxable_amount from public.order_items where order_id=$1 order by id', [id]);
const resetBooks = () => db.exec("update public.books set status='on_sale', is_public=true");
const opsAlerts = async () => (await rows('select text from public.ops_slack_log order by id')).map((row) => row.text);
const clearOpsAlerts = () => db.exec('truncate public.ops_slack_log');

before(async () => {
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema auth;
    create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid',true),'')::uuid $$;
    create function public.is_admin_user() returns boolean language sql stable as $$ select coalesce(current_setting('test.admin',true),'true')::boolean $$;
    create schema subook_refund_internal;
    create function subook_refund_internal.assert_admin() returns void language plpgsql
      as $$ begin if not public.is_admin_user() then raise exception 'Admin access required'; end if; end $$;
    create function public.get_remote_area_surcharge(text) returns integer language sql as $$ select 0 $$;
    create function public.get_point_balance(uuid) returns integer language sql as $$ select 100000 $$;
    create function public.consume_points_for_order(uuid,bigint,integer) returns void language plpgsql as $$ begin end $$;
    create function public.point_policy() returns jsonb language sql
      as $$ select jsonb_build_object('min_balance_to_use',1000,'min_order_subtotal',15000,'max_use_ratio',0.2) $$;
    create table public.ops_slack_log(id bigserial primary key, text text);
    create function public.notify_ops_slack(p_text text) returns void language sql
      as $$ insert into public.ops_slack_log(text) values (p_text) $$;
    create sequence order_number_seq;
    create function public.generate_order_number() returns text language sql as $$ select 'TEST-' || nextval('order_number_seq') $$;
    create function public.generate_guest_order_number() returns text language sql as $$ select 'GUEST-' || nextval('order_number_seq') $$;
    create table public.member_profiles(user_id uuid, is_blocked boolean, phone text);
    create table public.products(id bigint primary key, cover_image_url text);
    create table public.books(id bigint primary key, product_id bigint references public.products(id), title text, option text,
      brand text, subject text, price integer, status text default 'on_sale', is_public boolean default true,
      condition_grade text, cover_image_url text);
    create table public.coupons(id bigint primary key, is_active boolean default true, scope_brand text, scope_subject text,
      min_order_amount integer default 0, usage_limit_per_user integer, discount_type text, discount_value integer, max_discount_amount integer);
    create table public.member_coupons(id bigint primary key, user_id uuid, coupon_id bigint, status text default 'available',
      expires_at timestamptz, used_at timestamptz, used_order_id bigint, updated_at timestamptz);
    create table public.orders(id bigserial primary key, user_id uuid, order_number text unique, status text,
      shipping_recipient_name text, shipping_recipient_phone text, shipping_postal_code text, shipping_address_line1 text,
      shipping_address_line2 text, shipping_memo text, payment_method text, payment_status text, subtotal integer,
      shipping_fee integer, discount_amount integer, total_amount integer, item_count integer, auto_confirm_at timestamptz,
      applied_member_coupon_id bigint, coupon_discount_amount integer, refund_bank_name text, refund_account_number text,
      refund_account_holder text, guest_terms_agreed_at timestamptz, points_used integer, payment_key text, pg_provider text,
      pg_approved_at timestamptz, pg_raw jsonb, refunded_amount integer, refunded_at timestamptz, refund_reason text,
      refund_requested_at timestamptz, refund_request_resolved_at timestamptz, updated_at timestamptz);
    create table public.order_items(id bigserial primary key, order_id bigint, book_id bigint, product_id bigint, title text,
      option_label text, condition_grade text, cover_image_url text, quantity integer, unit_price integer, total_price integer,
      refunded_at timestamptz, refund_amount integer, refund_reason text, restock_held_at timestamptz);
    create table public.cart_items(user_id uuid, book_id bigint);
    create table public.settlements(order_id bigint, book_id bigint, status text, cancelled_at timestamptz,
      recovery_required_at timestamptz, refund_reason text, updated_at timestamptz);

    -- 상품 1: 중고 교재(규칙 없음), 2: 기본 세트, 3: 도착편이 기본 구성에 든 세트, 4: 옵션별 규칙(도착편 별도 옵션)
    -- 상품 5: 과세 비율이 정확히 1/3(순환소수)인 상품 — 나눗셈 정밀도 확인용
    insert into public.products(id) values (1),(2),(3),(4),(5);
    insert into public.books(id, product_id, title, option, brand, subject, price) values
      (11, 1, '중고 교재 A', '', '시대인재', '수학', 20000),
      (12, 1, '중고 교재 B', '', 'EBS', '국어', 12000),
      (21, 2, '일성월심 기본 세트', '', '수북', '종합', 259000),
      (22, 2, '일성월심 기본 세트', '', '수북', '종합', 259000),
      (31, 3, '일성월심 세트(도착편 포함)', '', '수북', '종합', 259000),
      (41, 4, '일성월심', '기본 세트', '수북', '종합', 259000),
      (42, 4, '일성월심', '기본 세트 + 수학 도착편', '수북', '종합', 274000),
      (51, 5, '삼분의 일 과세 상품', '', '수북', '종합', 300000),
      (52, 5, '삼분의 일 과세 상품', '', '수북', '종합', 300000);
    insert into public.coupons(id, discount_type, discount_value, scope_brand) values
      (1, 'fixed', 2000, null), (2, 'fixed', 10000, null), (3, 'fixed', 5000, '시대인재'), (4, 'free_shipping', 0, null);
    select set_config('test.uid', '${member}', false), set_config('test.admin', 'true', false);
  `);
  for (const sql of migrations) await db.exec(sql);
  const rule = (productId, option, taxable, taxFree, extra = 0) =>
    db.query('select public.admin_set_product_tax_rule($1,$2,$3,$4,$5,$6)', [productId, option, taxable, taxFree, extra, '대표 답변 2026-12-23']);
  await rule(2, '', GOODS, BOOKS_BASE);
  await rule(3, '', GOODS, BOOKS_WITH_ARRIVAL);
  await rule(4, '', GOODS, BOOKS_BASE);
  await rule(4, '기본 세트 + 수학 도착편', GOODS, BOOKS_BASE, 15000);
  // 굿즈 10 × 1.1 = 11, 교재 22 → 과세 비율 11/33 = 1/3
  await rule(5, '', 10, 22);
});
after(async () => { await db.close(); });

test('대표 답변의 금액 예시가 원 단위까지 나온다', async (t) => {
  await t.test('중고 교재: 쿠폰 차감 후 배송비까지 전액 면세', async () => {
    const value = await split([11], { couponIds: [11], coupon: 2000, fee: 3000 });
    assert.equal(value.total_amount, 21000);
    assert.deepEqual(amounts(value), { taxFree: 21000, supply: 0, vat: 0 });
  });
  await t.test('기본 세트 259,000원', async () => {
    assert.deepEqual(amounts(await split([21])), { taxFree: 194178, supply: 58929, vat: 5893 });
  });
  await t.test('기본 세트 + 도착편 15,000원 별도 옵션 274,000원 — 옵션에 맞는 규칙이 우선', async () => {
    assert.deepEqual(amounts(await split([42])), { taxFree: 209178, supply: 58929, vat: 5893 });
    assert.deepEqual(amounts(await split([41])), { taxFree: 194178, supply: 58929, vat: 5893 });
  });
  await t.test('도착편이 기본 구성에 든 259,000원 세트', async () => {
    assert.deepEqual(amounts(await split([31])), { taxFree: 198096, supply: 55367, vat: 5537 });
  });
  await t.test('기본 세트에 10,000원 쿠폰', async () => {
    const value = await split([21], { couponIds: [21], coupon: 10000 });
    assert.equal(value.total_amount, 249000);
    assert.deepEqual(amounts(value), { taxFree: 186681, supply: 56654, vat: 5665 });
  });
  await t.test('기본 세트의 배송비 3,000원 = 면세 2,250 + 과세 750(공급가액 682 + 부가세 68)', async () => {
    const value = await split([21], { fee: 3000 });
    assert.equal(value.shipping_tax_free_amount, 2250);
    assert.equal(value.shipping_taxable_amount, 750);
    assert.equal(value.total_amount, 262000);
    // 상품 과세 64,822 + 배송비 과세 750 = 65,572 → 부가세 5,961(= 5,893 + 68)
    assert.deepEqual(amounts(value), { taxFree: 196428, supply: 59611, vat: 5961 });
  });
});

test('정확히 나누어떨어지는 금액에서 1원이 빠지지 않는다(비율이 순환소수여도)', async () => {
  // 300,000원 × 1/3 = 100,000원 — 소수 비율(0.3333…)을 곱하면 99,999.99…가 되어 99,999원이 된다
  const single = await split([51]);
  assert.equal(single.taxable_amount, 100000);
  assert.deepEqual(amounts(single), { taxFree: 200000, supply: 90909, vat: 9091 });
  // 배송비 3,000원도 1/3이 정확히 1,000원
  const withFee = await split([51], { fee: 3000 });
  assert.equal(withFee.shipping_taxable_amount, 1000);
  assert.equal(withFee.taxable_amount, 101000);
  // 쿠폰 30,000원을 같은 값 두 품목에 나누면 정확히 15,000원씩, 과세분은 285,000 × 1/3 = 95,000원씩
  const pair = await split([51, 52], { couponIds: [51, 52], coupon: 30000 });
  assert.deepEqual(pair.items.map((item) => [item.net_amount, item.taxable_amount]), [[285000, 95000], [285000, 95000]]);
  // 부가세 반올림: 과세분 11원 → 1원, 16원 → 1원(1.45), 17원 → 2원(1.55)
  for (const [amount, taxable, vat] of [[33, 11, 1], [48, 16, 1], [51, 17, 2]]) {
    const value = (await one(
      'select public.product_taxable_amount($1,$1,10,22,0) as taxable, div((2 * public.product_taxable_amount($1,$1,10,22,0) + 11)::numeric, 22::numeric)::integer as vat',
      [amount],
    ));
    assert.deepEqual([value.taxable, value.vat], [taxable, vat], `${amount}원`);
  }
});

test('쿠폰·포인트 배분 — 합계가 항상 결제 총액과 같다', async () => {
  // 세트 + 중고 교재 2권, 시대인재 전용 쿠폰 5,000원(교재 A에만), 포인트 7,777, 배송비 3,000
  const value = await split([21, 11, 12], { couponIds: [11], coupon: 5000, points: 7777, fee: 3000 });
  const [setItem, bookA, bookB] = value.items;
  assert.equal(value.total_amount, 259000 + 20000 + 12000 - 5000 - 7777 + 3000);
  assert.equal(value.tax_free_amount + value.taxable_supply_amount + value.vat_amount, value.total_amount);
  assert.equal(setItem.net_amount + bookA.net_amount + bookB.net_amount + 3000, value.total_amount);
  // 쿠폰은 교재 A에만, 포인트는 세 품목에 나뉜다
  assert.ok(bookA.net_amount < 15000 && bookA.net_amount > 14000);
  assert.ok(bookB.net_amount < 12000 && setItem.net_amount < 259000);
  // 교재는 전액 면세, 세트만 과세분이 있다
  assert.equal(bookA.taxable_amount, 0);
  assert.equal(bookB.taxable_amount, 0);
  assert.equal(setItem.tax_free_amount + setItem.taxable_amount, setItem.net_amount);
  assert.ok(setItem.taxable_amount > 0);
  // 주문 전체 쿠폰은 할인 전 금액 비율로 나뉜다(합은 정확히 쿠폰액)
  const wide = await split([21, 11, 12], { couponIds: [21, 11, 12], coupon: 10000 });
  assert.equal(wide.items.reduce((sum, item) => sum + (item.price - item.net_amount), 0), 10000);
  assert.equal(wide.items[0].price - wide.items[0].net_amount, Math.floor((10000 * 259000) / 291000));
});

test('주문 생성: 견적과 주문·품목에 같은 구분이 남는다', async (t) => {
  await t.test('중고 교재 카드 주문 — 전액 면세', async () => {
    await resetBooks();
    await db.query("insert into public.member_coupons(id,user_id,coupon_id) values (101,$1,1)", [member]);
    const quote = await core([11], { validateOnly: true, couponId: 101 });
    assert.equal(quote.total_amount, 21000);
    assert.deepEqual(amounts(quote), { taxFree: 21000, supply: 0, vat: 0 });
    assert.equal((await one('select count(*)::int n from public.orders')).n, 0);
    const created = await core([11], { couponId: 101 });
    const saved = await order(created.order_id);
    assert.deepEqual(
      [saved.total_amount, saved.tax_free_amount, saved.taxable_supply_amount, saved.vat_amount, saved.pg_tax_free_amount, saved.refunded_tax_free_amount],
      [21000, 21000, 0, 0, null, 0],
    );
    assert.deepEqual((await items(created.order_id)).map((item) => [item.tax_free_amount, item.taxable_amount]), [[18000, 0]]);
  });
  await t.test('세트 + 교재 — 세트만 과세분, 5만원 이상이라 배송비 0원', async () => {
    await resetBooks();
    await db.exec("truncate public.orders, public.order_items restart identity");
    const created = await core([21, 12], { method: 'bank_transfer' });
    const saved = await order(created.order_id);
    assert.equal(saved.total_amount, 271000);
    assert.deepEqual([saved.tax_free_amount, saved.taxable_supply_amount, saved.vat_amount], [194178 + 12000, 58929, 5893]);
    assert.deepEqual((await items(created.order_id)).map((item) => [item.tax_free_amount, item.taxable_amount]), [[194178, 64822], [12000, 0]]);
  });
  await t.test('브랜드 한정 쿠폰 — 할인은 대상 교재에만 붙고 세트의 과세분은 그대로', async () => {
    await resetBooks();
    await db.exec("truncate public.orders, public.order_items restart identity");
    await db.query("insert into public.member_coupons(id,user_id,coupon_id) values (103,$1,3)", [member]);
    // 교재 2권(시대인재 20,000 + EBS 12,000) + 배송비 3,000 − 시대인재 쿠폰 5,000 = 30,000원 전액 면세
    const books = await core([11, 12], { validateOnly: true, couponId: 103 });
    assert.equal(books.total_amount, 30000);
    assert.deepEqual(amounts(books), { taxFree: 30000, supply: 0, vat: 0 });
    // 세트 + 시대인재 교재: 쿠폰 5,000원은 교재에서만 빠진다 → 세트 과세분 64,822원 그대로
    const created = await core([21, 11], { couponId: 103 });
    const saved = await order(created.order_id);
    assert.equal(saved.total_amount, 274000);
    assert.deepEqual([saved.tax_free_amount, saved.taxable_supply_amount, saved.vat_amount], [194178 + 15000, 58929, 5893]);
    assert.deepEqual((await items(created.order_id)).map((item) => [item.tax_free_amount, item.taxable_amount]), [[194178, 64822], [15000, 0]]);
    assert.deepEqual(await opsAlerts(), []);
  });
  await t.test('무료배송 쿠폰 — 상품 할인 없이 배송비만 0원', async () => {
    await resetBooks();
    await db.exec("truncate public.orders, public.order_items restart identity");
    await db.query("insert into public.member_coupons(id,user_id,coupon_id) values (104,$1,4)", [member]);
    const quote = await core([12], { validateOnly: true, couponId: 104 });
    assert.equal(quote.total_amount, 12000);
    assert.deepEqual(amounts(quote), { taxFree: 12000, supply: 0, vat: 0 });
  });
  await t.test('구분 계산이 실패해도 주문은 만들어진다(구분 없이 null)', async () => {
    await resetBooks();
    await db.exec("truncate public.orders, public.order_items restart identity");
    await db.exec('alter function public.compute_order_tax_split(bigint[],bigint[],integer,integer,integer) rename to compute_order_tax_split_off');
    await clearOpsAlerts();
    try {
      const created = await core([12], { method: 'bank_transfer' });
      const saved = await order(created.order_id);
      assert.equal(saved.total_amount, 15000);
      assert.deepEqual([saved.tax_free_amount, saved.taxable_supply_amount, saved.vat_amount], [null, null, null]);
      assert.equal(created.tax_free_amount, null);
      // 운영 채널에 한 번 알린다(견적만 낼 때는 알리지 않는다)
      const alerts = await opsAlerts();
      assert.equal(alerts.length, 1);
      assert.match(alerts[0], new RegExp(`과세·면세 구분 없이 만들어진 주문: ${created.order_number}`));
      await resetBooks();
      await core([11], { validateOnly: true });
      assert.equal((await opsAlerts()).length, 1);
    } finally {
      await db.exec('alter function public.compute_order_tax_split_off(bigint[],bigint[],integer,integer,integer) rename to compute_order_tax_split');
    }
  });
});

test('결제 확정: 결제창에 보낸 면세 금액만 주문에 남긴다', async () => {
  await resetBooks();
  await db.exec("truncate public.orders, public.order_items restart identity");
  await clearOpsAlerts();
  const sent = await core([11]);
  await confirm(sent.order_number, 23000, { resultCode: '0000', mallReserved: 'subookTaxFree:23000' });
  assert.equal((await order(sent.order_id)).pg_tax_free_amount, 23000);

  const notSent = await core([12]);
  await confirm(notSent.order_number, 15000, { resultCode: '0000' });
  assert.equal((await order(notSent.order_id)).pg_tax_free_amount, null);

  await resetBooks();
  await db.exec("truncate public.orders, public.order_items restart identity");
  const malformed = await core([11]);
  await confirm(malformed.order_number, 23000, { resultCode: '0000', mallReserved: '{taxFree:23000}' });
  assert.equal((await order(malformed.order_id)).pg_tax_free_amount, null);
  // 여기까지는 주문에 계산해 둔 값과 같거나 보내지 않은 결제 — 알림 없음
  assert.deepEqual(await opsAlerts(), []);

  const tooLarge = await core([12]);
  await confirm(tooLarge.order_number, 15000, { resultCode: '0000', mallReserved: 'subookTaxFree:999999' });
  assert.equal((await order(tooLarge.order_id)).pg_tax_free_amount, 15000);
  // 결제창에 보낸 값이 주문 계산과 다르면 결제는 확정하고 운영 채널에 알린다
  const alerts = await opsAlerts();
  assert.equal(alerts.length, 1);
  assert.match(alerts[0], /면세 금액 불일치/);
  assert.match(alerts[0], /999999원/);
  assert.equal((await order(tooLarge.order_id)).status, 'preparing');
});

test('환불: 품목의 결제 당시 비율로 면세 몫을 나누고 누계를 남긴다', async (t) => {
  const paid = async (bookIds, { sendTaxFree = true } = {}) => {
    await resetBooks();
    await db.exec("truncate public.orders, public.order_items restart identity");
    const created = await core(bookIds);
    const saved = await order(created.order_id);
    await confirm(created.order_number, saved.total_amount, sendTaxFree
      ? { mallReserved: `subookTaxFree:${saved.tax_free_amount}` }
      : {});
    return { id: created.order_id, items: await items(created.order_id), order: await order(created.order_id) };
  };
  const quote = (orderId, itemIds, amount) =>
    result('select public.admin_get_refund_tax_free($1,$2::bigint[],$3) as result', [orderId, itemIds, amount]);

  await t.test('전액 면세 주문의 부분 환불은 환불액 전부가 면세', async () => {
    const { id, items: [a, b] } = await paid([11, 12]);
    assert.deepEqual(await quote(id, [a.id], 20000), { pg_tax_free_amount: 35000, refund_tax_free_amount: 20000 });
    const validated = await refund(id, [a.id], null, true);
    assert.equal(validated.refund_tax_free_amount, 20000);
    assert.equal((await order(id)).refunded_tax_free_amount, 0);
    await refund(id, [a.id]);
    assert.deepEqual([(await order(id)).refunded_amount, (await order(id)).refunded_tax_free_amount], [20000, 20000]);
    // 남은 전액(배송비 포함) → 남은 면세액 전부
    const last = await refund(id, [b.id]);
    assert.equal(last.refund_tax_free_amount, 15000);
    const done = await order(id);
    assert.deepEqual([done.status, done.refunded_amount, done.refunded_tax_free_amount], ['refunded', 35000, 35000]);
  });

  await t.test('세트 + 교재: 교재만 환불하면 전액 면세, 세트는 결제 당시 비율', async () => {
    const { id, items: [setItem, book], order: saved } = await paid([21, 12]);
    assert.equal(saved.pg_tax_free_amount, 206178);
    assert.equal((await quote(id, [book.id], 12000)).refund_tax_free_amount, 12000);
    // 세트 일부 금액(100,000원) 환불 → 과세분 floor(100000 × 64822/259000) = 25,027
    assert.equal((await quote(id, [setItem.id], 100000)).refund_tax_free_amount, 100000 - 25027);
    await refund(id, [book.id]);
    const last = await refund(id, [setItem.id]);
    assert.equal(last.refund_tax_free_amount, 194178);
    const done = await order(id);
    assert.deepEqual([done.refunded_amount, done.refunded_tax_free_amount], [271000, 206178]);
  });

  await t.test('과세 비율 1/3 상품의 부분 환불 — 3원마다 과세 1원이 정확히', async () => {
    const { id, items: [a] } = await paid([51, 52]);
    assert.equal((await order(id)).pg_tax_free_amount, 400000);
    assert.equal((await quote(id, [a.id], 300000)).refund_tax_free_amount, 200000);
    assert.equal((await quote(id, [a.id], 3)).refund_tax_free_amount, 2);
    assert.equal((await quote(id, [a.id], 150000)).refund_tax_free_amount, 100000);
  });

  await t.test('남은 과세·면세 한도를 넘지 않는다', async () => {
    const { id, items: [setItem, book] } = await paid([21, 12]);
    // 세트 품목을 골라 놓고 270,000원(남은 271,000원 중)을 환불 — 과세분은 주문의 과세 총액 64,822원을 넘을 수 없다
    const value = await quote(id, [setItem.id], 270000);
    assert.ok(270000 - value.refund_tax_free_amount <= 64822);
    assert.ok(value.refund_tax_free_amount <= 206178);
    await refund(id, [setItem.id], 270000);
    const rest = await quote(id, [book.id], 1000);
    const mid = await order(id);
    assert.equal(rest.refund_tax_free_amount, 206178 - mid.refunded_tax_free_amount);
    assert.equal(1000 - rest.refund_tax_free_amount, 64822 - (270000 - mid.refunded_tax_free_amount));
  });

  await t.test('면세 금액을 보내지 않은 결제는 PG에 붙일 값이 없다(장부 누계는 주문 기록 기준)', async () => {
    const { id, items: [a] } = await paid([11, 12], { sendTaxFree: false });
    assert.deepEqual(await quote(id, [a.id], 20000), { pg_tax_free_amount: null, refund_tax_free_amount: null });
    await refund(id, [a.id]);
    assert.equal((await order(id)).refunded_tax_free_amount, 20000);
  });

  await t.test('구분 기록이 없는 예전 주문은 그대로(null, 누계 0)', async () => {
    const { id, items: [a] } = await paid([11, 12], { sendTaxFree: false });
    await db.query('update public.orders set tax_free_amount=null, taxable_supply_amount=null, vat_amount=null where id=$1', [id]);
    await db.query('update public.order_items set tax_free_amount=null, taxable_amount=null where order_id=$1', [id]);
    const value = await refund(id, [a.id]);
    assert.equal(value.refund_tax_free_amount, null);
    assert.equal(value.refund_amount, 20000);
    assert.equal((await order(id)).refunded_tax_free_amount, 0);
  });

  await t.test('주문 전체 환불(구버전 경로)은 면세 누계를 기준액으로 맞춘다', async () => {
    const { id } = await paid([21, 12]);
    await db.query('select subook_refund_internal.admin_refund_order($1,$2,false,true)', [id, '시험용 전체 환불']);
    const done = await order(id);
    assert.deepEqual([done.refunded_amount, done.refunded_tax_free_amount], [271000, 206178]);
  });
});

test('권한: 새 함수·테이블은 관리자와 서버만', async () => {
  const acl = await rows(`
    select p.proname, coalesce(p.proacl::text, '') as acl
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where (n.nspname = 'public' and p.proname in ('compute_order_tax_split','product_taxable_amount','admin_get_refund_tax_free','admin_set_product_tax_rule','admin_delete_product_tax_rule'))
        or (n.nspname = 'subook_refund_internal' and p.proname = 'refund_tax_free_portion')
     order by p.proname`);
  assert.equal(acl.length, 6);
  // 소수 비율 함수는 정리됐다
  assert.equal((await one("select count(*)::int n from pg_proc where proname = 'product_taxable_ratio'")).n, 0);
  for (const fn of acl) {
    assert.doesNotMatch(fn.acl, /(^|[{,])=X/, `${fn.proname}: public 실행 권한이 남아 있음`);
    assert.doesNotMatch(fn.acl, /anon=/, `${fn.proname}: anon 실행 권한이 남아 있음`);
    if (!fn.proname.startsWith('admin_')) assert.doesNotMatch(fn.acl, /authenticated=/, `${fn.proname}: authenticated 실행 권한이 남아 있음`);
  }
  assert.equal((await one("select relrowsecurity from pg_class where oid='public.product_tax_rules'::regclass")).relrowsecurity, true);

  await db.exec("select set_config('test.admin','false',false)");
  try {
    await assert.rejects(db.query('select public.admin_set_product_tax_rule(2,$1,1,1,0,null)', ['']), /Admin access required/);
    await assert.rejects(db.query('select public.admin_delete_product_tax_rule(2,$1)', ['']), /Admin access required/);
    await assert.rejects(db.query('select public.admin_get_refund_tax_free(1,$1::bigint[],1)', [[1]]), /Admin access required/);
  } finally {
    await db.exec("select set_config('test.admin','true',false)");
  }
  await assert.rejects(db.query('select public.admin_set_product_tax_rule(2,$1,0,0,0,null)', ['']), /0 이상/);
  await assert.rejects(db.query('select public.admin_set_product_tax_rule(999,$1,1,1,0,null)', ['']), /상품을 찾을 수 없습니다/);
  // 규칙을 지우면 다시 전액 면세
  assert.equal((await one('select public.admin_delete_product_tax_rule(3,$1) as deleted', [''])).deleted, true);
  assert.deepEqual(amounts(await split([31])), { taxFree: 259000, supply: 0, vat: 0 });
});
