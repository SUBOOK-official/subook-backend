// 일성월심 패키지 판매 규칙(20261227101500_ilseong_launch_sale_rules):
// 같은 책 번호를 들고 온 주문이 남은 세트로 배정되는지, 배송비·쿠폰·포인트 규칙과 과세·면세 구분,
// 예약한 시각의 자동 공개, 도착편 옵션·원가 등록을 PGlite PostgreSQL에서 실제로 실행해 확인한다.
// 운영 DB에는 접속하지 않는다.
import { after, before, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PGlite } from '@electric-sql/pglite';

const read = (name) => readFileSync(new URL('../supabase/migrations/' + name, import.meta.url), 'utf8').replaceAll('\r\n', '\n');
const functionSql = (file, name) => {
  const match = read(file).match(new RegExp('create or replace function public\\.' + name + '\\([\\s\\S]*?AS (\\$[a-z_]*\\$)[\\s\\S]*?\\1\\s*;', 'i'));
  assert.ok(match, name);
  return match[0];
};
const LISTING = '20260922180318_separate_product_listing_from_stock.sql';
const APP_PACKAGE = '20261109144159_ilseong_app_package_codes.sql';

const db = new PGlite();
const buyer = '00000000-0000-0000-0000-0000000000aa';
const other = '00000000-0000-0000-0000-0000000000bb';
const staff = '00000000-0000-0000-0000-0000000000cc';
const rows = async (sql, params = []) => (await db.query(sql, params)).rows;
const one = async (sql, params = []) => (await rows(sql, params))[0];
const result = async (sql, params = []) => (await one(sql, params)).result;
const actAs = (uid, admin = false) => db.query("select set_config('test.uid',$1,false), set_config('test.admin',$2,false)", [uid ?? '', String(admin)]);

const LABEL = '수학 도착편 워크북 포함';
const PAYLOAD = {
  title: '일성월심 8주 패키지', app_product_code: 'ILSEONG_2028_SET4',
  original_price: 784000, discount_type: 'amount', discount_value: 525000, quantity: 3,
  cover_image_url: 'https://img.test/cover.webp',
  extra_option: { label: LABEL, price_add: 15000, quantity: 2 },
  tax: { taxable_cost: 17498, tax_free_cost: 57657.6 },
};
const create = (payload = PAYLOAD) => result('select public.admin_create_ilseong_store_product($1::jsonb) as result', [JSON.stringify(payload)]);
const offer = () => result('select public.get_ilseong_package_offer() as result');
const core = (bookIds, { uid = buyer, validateOnly = false, couponId = null, points = 0, guest = false, zip = '06200', method = 'card' } = {}) =>
  result(
    `select public.create_order_core($1::uuid,$2::bigint[],$3::integer[],'구매자','01012345678',$8,'주소','','',
      $4,$5,null,null,null,null,$6,$9,$7) as result`,
    [guest ? null : uid, bookIds, bookIds.map(() => 1), method, couponId, validateOnly, points, zip, guest],
  );
const openNow = async (productId) => {
  await db.exec('update public.ilseong_app_settings set sales_enabled = true');
  await db.query('select public.admin_bulk_set_products_visibility($1::bigint[], true)', [[productId]]);
};
const slack = async () => (await rows('select text from public.ops_slack_log order by id')).map((row) => row.text);

before(async () => {
  await db.exec(`
    set check_function_bodies = off;
    create role anon; create role authenticated; create role service_role;
    create schema auth; create schema cron; create schema subook_refund_internal;
    create table cron.scheduled(name text primary key, schedule text, command text);
    create function cron.schedule(text, text, text) returns bigint language sql
      as $$ insert into cron.scheduled values ($1,$2,$3) on conflict (name) do update set schedule=$2, command=$3; select 1::bigint $$;
    create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid',true),'')::uuid $$;
    create function public.is_admin_user() returns boolean language sql stable as $$ select coalesce(current_setting('test.admin',true),'true')::boolean $$;
    create function subook_refund_internal.assert_admin() returns void language plpgsql as $$ begin end $$;
    create function public.get_remote_area_surcharge(p text) returns integer language sql as $$ select case when p like '63%' then 5000 else 0 end $$;
    create function public.get_point_balance(uuid) returns integer language sql as $$ select 100000 $$;
    create function public.consume_points_for_order(uuid,bigint,integer) returns void language plpgsql as $$ begin end $$;
    create function public.point_policy() returns jsonb language sql
      as $$ select jsonb_build_object('min_balance_to_use',1000,'min_order_subtotal',15000,'max_use_ratio',0.2) $$;
    create table public.ops_slack_log(id bigserial primary key, text text);
    create function public.notify_ops_slack(p_text text) returns void language sql as $$ insert into public.ops_slack_log(text) values (p_text) $$;
    create sequence order_number_seq;
    create function public.generate_order_number() returns text language sql as $$ select 'TEST-' || nextval('order_number_seq') $$;
    create function public.generate_guest_order_number() returns text language sql as $$ select 'GUEST-' || nextval('order_number_seq') $$;
    create function public.storefront_condition_grade_rank(text) returns integer language sql immutable as 'select 1';
    create function public.storefront_product_group_key(text,text,text,text,text,integer,text) returns text language sql immutable
      as $$ select $1 || '|' || coalesce($3,'') || '|' || coalesce($4,'') || '|' || coalesce($5,'') $$;
    create function public._register_infer_product_meta(text) returns table(subject text,brand text,book_type text,year integer,instructor text)
      language sql as $$ select '기타','기타','주간지',null::integer,null::text $$;
    create function public._register_resolve_book_type(jsonb) returns jsonb language sql
      as $$ select jsonb_build_object('book_type', coalesce(nullif($1->>'book_type',''),'주간지'), 'method', 'manual') $$;
    create sequence books_serial_number_seq start 5000;
    create function public._next_book_serial() returns integer language sql as $$ select nextval('books_serial_number_seq')::integer $$;
    create table public.admin_users(user_id uuid primary key, role text not null);
    insert into public.admin_users values ('${staff}', 'super');
    create table public.member_profiles(user_id uuid, is_blocked boolean, phone text, email text);
    insert into public.member_profiles(user_id, email) values ('${other}', 'Tester@example.com');
    create table public.shipments(id bigint primary key, is_direct_purchase boolean not null default false);
    insert into public.shipments values (7, false), (9, true);
    create table public.products(id bigint generated by default as identity(start with 100) primary key,group_key text unique,title text,
      option text,subject text,brand text,book_type text,published_year integer,instructor_name text,cover_image_url text,
      status text default 'selling',is_listed boolean not null default true,updated_at timestamptz default now());
    create table public.books(id bigint generated by default as identity(start with 1000) primary key,shipment_id bigint references public.shipments(id),
      product_id bigint references public.products(id),title text,option text,subject text,brand text,book_type text,
      published_year integer,instructor_name text,original_price integer,price integer,condition_grade text,
      cover_image_url text,inspection_image_urls text[],status text,is_public boolean,discount_type text,discount_value integer,
      inspected_at timestamptz,serial_number integer unique,location text,writing_percentage integer,has_damage boolean,created_at timestamptz default now());
    create table public.product_type_reviews(product_id bigint,title text,book_type text,method text,evidence jsonb);
    create table public.direct_sale_products(product_id bigint primary key references public.products(id) on delete cascade,
      created_at timestamptz not null default now(), created_by uuid default auth.uid());
    create table public.ilseong_app_settings(id smallint primary key default 1 check (id = 1), sales_enabled boolean not null default false,
      refund_policy text default 'revoke_access', app_download_url text, updated_at timestamptz default now(), updated_by uuid);
    insert into public.ilseong_app_settings(id) values (1);
    create table public.ilseong_app_products(product_id bigint primary key references public.products(id) on delete cascade,
      app_product_code text not null default 'ILSEONG_2028_SET4', created_at timestamptz not null default now(), created_by uuid default auth.uid());
    create table public.ilseong_app_jobs(id bigserial primary key, order_id bigint, status text default 'pending', attempts integer default 0,
      next_attempt_at timestamptz default now(), locked_until timestamptz, last_error text, done_at timestamptz, updated_at timestamptz default now());
    create table public.coupons(id bigint primary key, title text, description text, is_active boolean default true, scope_brand text, scope_subject text,
      min_order_amount integer default 0, usage_limit_per_user integer, discount_type text, discount_value integer, max_discount_amount integer);
    create table public.member_coupons(id bigint primary key, user_id uuid, coupon_id bigint, status text default 'available',
      issued_at timestamptz default now(), expires_at timestamptz, used_at timestamptz, used_order_id bigint, updated_at timestamptz);
    insert into public.coupons(id, title, discount_type, discount_value) values (1, '2천원', 'fixed', 2000);
    insert into public.member_coupons(id, user_id, coupon_id) values (101, '${buyer}', 1);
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
    -- 운영의 trg_reserve_book_on_order_item과 같은 일
    create function public.reserve_book() returns trigger language plpgsql
      as $$ begin update public.books set status='reserved' where id=new.book_id and status='on_sale'; return new; end $$;
    create trigger reserve_book after insert on public.order_items for each row execute function public.reserve_book();
    select set_config('test.admin', 'true', false);
  `);
  for (const name of ['refresh_storefront_product_status', 'products_enforce_derived_status', 'books_enforce_public_storefront_rules', 'products_apply_listing_visibility', 'admin_bulk_set_products_visibility']) {
    await db.exec(functionSql(LISTING, name));
  }
  await db.exec(functionSql('2026040709_z_add_products_storefront.sql', 'books_refresh_storefront_product_status'));
  await db.exec(functionSql('20260629120000_product_register_flow.sql', '_register_compute_price'));
  await db.exec(functionSql('20260930074813_book_type_classification_review.sql', 'admin_register_customer_inventory'));
  for (const name of ['ilseong_app_guard_product_listing', 'admin_get_ilseong_app_product', 'admin_set_ilseong_app_product', 'ilseong_app_get_settings']) {
    await db.exec(functionSql(APP_PACKAGE, name));
  }
  await db.exec(`
    create trigger books_guard before insert or update on public.books for each row execute function books_enforce_public_storefront_rules();
    create trigger books_refresh after insert or update or delete on public.books for each row execute function books_refresh_storefront_product_status();
    create trigger products_derive before insert or update of status,is_listed on public.products for each row execute function products_enforce_derived_status();
    create trigger products_hide after insert or update on public.products for each row when(not new.is_listed) execute function products_apply_listing_visibility();
    create trigger products_app_package_sales_gate_trigger before update of is_listed on public.products for each row
      when (new.is_listed is true and old.is_listed is not true) execute function ilseong_app_guard_product_listing();
  `);
  await db.exec(read('20261111093904_fix_register_product_visibility.sql'));
  await db.exec('create table public.order_return_cases(id bigserial primary key, shipping_deduction integer)');
  await db.exec(read('20261223025703_order_tax_split.sql'));
  await db.exec(read('20261223032044_order_tax_split_exact_division.sql'));
  await db.exec(read('20261227101500_ilseong_launch_sale_rules.sql'));
  // 보통 교재 두 권
  await db.exec(`
    insert into public.products(id, group_key, title, is_listed) values (1, 'used', '중고 교재', true);
    insert into public.books(id, shipment_id, product_id, title, price, status, is_public, condition_grade) values
      (11, 7, 1, '중고 교재 A', 60000, 'on_sale', true, 'A'), (12, 7, 1, '중고 교재 B', 12000, 'on_sale', true, 'A');
  `);
});
beforeEach(async () => {
  await actAs(staff, true);
  await db.exec(`
    truncate public.orders, public.order_items, public.ops_slack_log, public.ilseong_app_jobs restart identity;
    delete from public.books where id >= 1000; delete from public.product_tax_rules;
    delete from public.products where id >= 100;
    update public.books set status='on_sale'; update public.books set is_public=true;
    update public.ilseong_app_settings set sales_enabled=false;
  `);
});
after(async () => { await db.close(); });

test('상품 만들기: 기본 세트와 도착편 옵션, 원가를 한 번에 넣고 숨긴 채로 둔다', async () => {
  const made = await create();
  assert.equal(made.created_books, 5);
  assert.equal(made.is_listed, false);
  const books = await rows('select option, price, original_price, is_public, shipment_id, count(*)::int n from public.books where product_id=$1 group by 1,2,3,4,5 order by price', [made.product_id]);
  assert.deepEqual(books, [
    { option: null, price: 259000, original_price: 784000, is_public: false, shipment_id: 9, n: 3 },
    { option: LABEL, price: 274000, original_price: 799000, is_public: false, shipment_id: 9, n: 2 },
  ]);
  const rules = await rows('select option_label, taxable_cost::float a, tax_free_cost::float b, tax_free_extra c from public.product_tax_rules where product_id=$1 order by option_label', [made.product_id]);
  assert.deepEqual(rules, [
    { option_label: '', a: 17498, b: 57657.6, c: 0 },
    { option_label: LABEL, a: 17498, b: 57657.6, c: 15000 },
  ]);
  for (const [extra, message] of [
    [{ label: '', price_add: 1, quantity: 1 }, /이름/], [{ label: 'a,b', price_add: 1, quantity: 1 }, /쉼표/],
    [{ label: '편', price_add: 0, quantity: 1 }, /금액/], [{ label: '편', price_add: 1, quantity: 0 }, /수량/],
  ]) {
    await assert.rejects(create({ ...PAYLOAD, title: '다른 상품', extra_option: extra }), message);
  }
  assert.equal((await one("select count(*)::int n from public.products where title='다른 상품'")).n, 0);
});

test('구성별 재고: 다 팔린 구성도 남고, 공개 전에는 보이는 재고가 0이다', async () => {
  const { product_id: id } = await create();
  const stock = async () => (await result('select public.admin_get_ilseong_store_stock($1::bigint[]) as result', [[id]]))[id];
  assert.deepEqual(await stock(), { cover: PAYLOAD.cover_image_url, options: [
    { label: '', price: 259000, original_price: 784000, on_sale: 3, visible: 0 },
    { label: LABEL, price: 274000, original_price: 799000, on_sale: 2, visible: 0 },
  ] });
  await openNow(id);
  const extra = (await offer()).options[1];
  await core([extra.book_id, extra.book_id]);
  assert.deepEqual((await stock()).options.map((option) => [option.on_sale, option.visible]), [[3, 3], [0, 0]]);
});

test('비율 할인이어도 도착편은 기본 세트 판매가에 추가 금액만 더한 값이다', async () => {
  const made = await create({ ...PAYLOAD, discount_type: 'rate', discount_value: 67 });
  const prices = (await rows('select distinct price from public.books where product_id=$1 order by 1', [made.product_id])).map((row) => row.price);
  assert.deepEqual(prices, [258720, 273720]);
});

test('재고 더하기: 그 구성의 가격 그대로, 상품이 공개돼 있으면 바로 팔 수 있다', async () => {
  const { product_id: id } = await create();
  await db.query('select public.admin_add_ilseong_store_stock($1,$2,2)', [id, LABEL]);
  assert.deepEqual(await rows('select price, is_public, count(*)::int n from public.books where product_id=$1 and option=$2 group by 1,2', [id, LABEL]), [{ price: 274000, is_public: false, n: 4 }]);
  await openNow(id);
  await db.query("select public.admin_add_ilseong_store_stock($1,'',1)", [id]);
  assert.deepEqual((await offer()).options.map((option) => [option.option, option.price, option.stock]), [['', 259000, 4], [LABEL, 274000, 4]]);
  await assert.rejects(db.query("select public.admin_add_ilseong_store_stock($1,'없는 구성',1)", [id]), /없는 구성/);
  await assert.rejects(db.query("select public.admin_add_ilseong_store_stock(1,'',1)"), /앱 패키지 상품이 아닙니다/);
  await actAs(buyer);
  await assert.rejects(db.query("select public.admin_add_ilseong_store_stock($1,'',1)", [id]), /Admin access required/);
});

test('같은 책 번호를 들고 온 주문도 남은 세트로 나눠 배정하고, 다 팔리면 품절을 알린다', async () => {
  const { product_id: id } = await create();
  await openNow(id);
  await actAs(buyer);
  const base = (await offer()).options[0];
  assert.equal(base.stock, 3);
  const first = await core([base.book_id]);
  // 화면에 남아 있던 같은 번호로 다른 사람이 두 세트를 산다
  const second = await core([base.book_id, base.book_id], { uid: other });
  const sold = await rows('select order_id, book_id from public.order_items order by id');
  assert.equal(new Set(sold.map((row) => row.book_id)).size, 3);
  assert.deepEqual(sold.map((row) => row.order_id), [first.order_id, second.order_id, second.order_id]);
  assert.equal(second.subtotal, 518000);
  await assert.rejects(core([base.book_id], { uid: other }), /품절/);
  const now = await offer();
  assert.equal(now.state, 'on_sale');
  assert.deepEqual(now.options.map((option) => option.option), [LABEL]);
  const extra = now.options[0];
  await assert.rejects(core([extra.book_id, extra.book_id, extra.book_id]), /남은 수량이 2세트/);
  await core([extra.book_id, extra.book_id]);
  assert.equal((await offer()).state, 'sold_out');
});

test('견적은 재고를 잡지 않고, 승인 직전 다시 배정한다', async () => {
  const { product_id: id } = await create({ ...PAYLOAD, quantity: 2, extra_option: undefined });
  await openNow(id);
  await actAs(buyer);
  const { book_id: rep } = (await offer()).options[0];
  const quoteA = await core([rep], { validateOnly: true });
  const quoteB = await core([rep], { uid: other, validateOnly: true });
  assert.equal(quoteA.total_amount, quoteB.total_amount);
  assert.equal((await one('select count(*)::int n from public.order_items')).n, 0);
  // 결제창에서 돌아온 순서와 상관없이 둘 다 주문이 된다(finalize가 세션의 같은 번호로 다시 부른다)
  await core([rep], { uid: other });
  await core([rep]);
  await assert.rejects(core([rep]), /품절/);
});

test('배송비는 수량과 상관없이 주문당 3,500원, 도서산간 추가비는 그대로, 과세·면세 합계가 맞는다', async () => {
  const { product_id: id } = await create();
  await openNow(id);
  await actAs(buyer);
  const [base, extra] = (await offer()).options;
  const single = await core([base.book_id], { validateOnly: true });
  assert.deepEqual([single.subtotal, single.shipping_fee, single.total_amount], [259000, 3500, 262500]);
  assert.equal(single.tax_free_amount + single.taxable_supply_amount + single.vat_amount, 262500);
  // 배송비 과세 몫 = ⌊3,500 × 64,822 ÷ 259,000⌋ = 875
  assert.equal(single.tax_free_amount, 194178 + 3500 - 875);
  const pair = await core([base.book_id, base.book_id], { validateOnly: true });
  assert.deepEqual([pair.shipping_fee, pair.total_amount], [3500, 521500]);
  const jeju = await core([base.book_id], { validateOnly: true, zip: '63000' });
  assert.deepEqual([jeju.shipping_fee, jeju.remote_area_surcharge, jeju.total_amount], [8500, 5000, 267500]);
  const withExtra = await core([extra.book_id]);
  const item = await one('select unit_price, option_label, tax_free_amount, taxable_amount from public.order_items where order_id=$1', [withExtra.order_id]);
  assert.deepEqual(item, { unit_price: 274000, option_label: LABEL, tax_free_amount: 209178, taxable_amount: 64822 });
  assert.deepEqual(await slack(), []);
  // 보통 교재의 배송비 규칙은 그대로다
  assert.equal((await core([11], { validateOnly: true })).shipping_fee, 0);
  assert.equal((await core([12], { validateOnly: true })).shipping_fee, 3000);
});

test('쿠폰·포인트·비회원·다른 교재와 섞은 주문은 거절하고 쿠폰 목록도 비운다', async () => {
  const { product_id: id } = await create();
  await openNow(id);
  await actAs(buyer);
  const { book_id: rep } = (await offer()).options[0];
  await assert.rejects(core([rep], { couponId: 101 }), /쿠폰을 사용할 수 없어요/);
  await assert.rejects(core([rep], { points: 1000 }), /포인트를 사용할 수 없어요/);
  await assert.rejects(core([rep], { guest: true }), /로그인/);
  await assert.rejects(core([rep, 12]), /따로 주문/);
  const coupons = (ids, subtotal) => result('select public.get_applicable_coupons($1,$2::bigint[]) as result', [subtotal, ids]);
  assert.deepEqual(await coupons([rep], 259000), []);
  assert.equal((await coupons([12], 12000)).length, 1);
  assert.equal((await core([12], { validateOnly: true, couponId: 101 })).total_amount, 13000);
  assert.equal((await core([12], { validateOnly: true, guest: true })).total_amount, 15000);
  assert.equal((await one('select count(*)::int n from public.orders')).n, 0);
});

test('공개 전에는 관리자와 시험 구매 회원만 살 수 있고, 구매자에게는 예약 시각만 보인다', async () => {
  const { product_id: id } = await create();
  await db.exec('update public.ilseong_app_settings set sales_enabled = true');
  const opensAt = '2099-01-01T01:00:00+00:00';
  await db.query('select public.admin_schedule_ilseong_sale($1::bigint[],$2)', [[id], opensAt]);
  const preview = await offer();
  assert.equal(preview.state, 'preview');
  assert.equal(preview.options.length, 2);
  const rep = preview.options[0].book_id;

  await actAs(buyer);
  const seen = await offer();
  assert.deepEqual([seen.state, new Date(seen.opens_at).toISOString(), seen.options], ['scheduled', new Date(opensAt).toISOString(), []]);
  await assert.rejects(core([rep]), /지금은 판매하지 않는/);
  await actAs(null);
  assert.equal((await offer()).state, 'scheduled');

  const trial = await core([rep], { uid: staff });
  assert.equal(trial.total_amount, 262500);

  // 시험 구매 회원으로 정한 한 명만 공개 전에 살 수 있다
  const setBuyer = (email) => result('select public.admin_set_ilseong_test_buyer($1) as result', [email]);
  await actAs(buyer, false);
  await assert.rejects(setBuyer('tester@example.com'), /Admin access required/);
  await actAs(staff, true);
  await assert.rejects(setBuyer('none@example.com'), /가입한 회원이 없어요/);
  assert.deepEqual(await setBuyer(' tester@example.com '), { test_buyer_email: 'tester@example.com' });
  await actAs(other);
  assert.equal((await offer()).state, 'preview');
  assert.equal((await core([rep], { uid: other })).total_amount, 262500);
  await assert.rejects(core([rep], { uid: buyer }), /지금은 판매하지 않는/);
  await actAs(staff, true);
  await setBuyer('');
  await actAs(other);
  assert.equal((await offer()).state, 'scheduled');
  assert.equal((await one('select status from public.books where id=(select book_id from public.order_items limit 1)')).status, 'reserved');
});

test('예약: 조건이 모자라면 받지 않고, 시각이 되면 공개하고 예약을 비운다', async () => {
  const schedule = (id, at) => db.query('select public.admin_schedule_ilseong_sale($1::bigint[],$2)', [[id], at]);
  const open = () => result('select public.ilseong_app_open_scheduled_sales() as result');
  const { product_id: id } = await create();
  await assert.rejects(schedule(id, '2099-01-01'), /판매가 꺼져/);
  await db.exec('update public.ilseong_app_settings set sales_enabled = true');
  await assert.rejects(schedule(id, '2020-01-01'), /지금보다 뒤/);
  await assert.rejects(schedule(1, null), /앱 패키지 상품이 아닙니다/);
  await db.query("delete from public.product_tax_rules where product_id=$1 and option_label=''", [id]);
  await assert.rejects(schedule(id, '2099-01-01'), /원가/);
  await db.query("select public.admin_set_product_tax_rule($1,'',17498,57657.6)", [id]);
  await schedule(id, '2099-01-01');
  assert.equal(await open(), 0);

  await db.query("update public.ilseong_app_products set sale_opens_at = now() - interval '1 second' where product_id=$1", [id]);
  assert.equal(await open(), 1);
  await actAs(null);
  const opened = await offer();
  assert.deepEqual([opened.state, opened.opens_at, opened.options.map((option) => option.stock)], ['on_sale', null, [3, 2]]);
  assert.match((await slack())[0], /판매를 시작했어요 — 일성월심 8주 패키지, 재고 5세트/);
  assert.equal(await open(), 0);
  assert.deepEqual(await rows("select name, schedule from cron.scheduled"), [{ name: 'subook-ilseong-sale-open', schedule: '* * * * *' }]);
});

test('예약한 시각에 열지 못하면 한 번 알리고 다음 분에 다시 시도한다. 판매를 끄면 예약도 풀린다', async () => {
  const { product_id: id } = await create();
  const open = () => result('select public.ilseong_app_open_scheduled_sales() as result');
  const setAt = (interval) => db.query(`update public.ilseong_app_products set sale_opens_at = now() - interval '${interval}' where product_id=$1`, [id]);
  await setAt('1 second');
  assert.equal(await open(), 0);
  await setAt('2 minutes');
  assert.equal(await open(), 0);
  assert.equal((await slack()).length, 1);
  assert.match((await slack())[0], /시작하지 못했어요/);
  await db.exec('update public.ilseong_app_settings set sales_enabled = true');
  assert.equal(await open(), 1);

  await db.query('select public.admin_bulk_set_products_visibility($1::bigint[], false)', [[id]]);
  await db.query('select public.admin_schedule_ilseong_sale($1::bigint[],$2)', [[id], '2099-01-01']);
  await db.query("select public.ilseong_app_save_settings(false, null, null, null)");
  assert.equal((await one('select sale_opens_at from public.ilseong_app_products where product_id=$1', [id])).sale_opens_at, null);
  assert.equal((await offer()).state, 'preview');
  await actAs(buyer);
  assert.equal((await offer()).state, 'closed');
});

test('원가가 없으면 공개할 수 없고, 먼저 공개하면 남은 예약이 풀린다', async () => {
  const bare = await create({ ...PAYLOAD, tax: undefined });
  await assert.rejects(openNow(bare.product_id), /과세·면세 원가가 없어/);
  await db.query("select public.admin_set_product_tax_rule($1,'',17498,57657.6)", [bare.product_id]);
  await db.query('select public.admin_schedule_ilseong_sale($1::bigint[],$2)', [[bare.product_id], '2099-01-01']);
  await openNow(bare.product_id);
  assert.equal((await one('select sale_opens_at from public.ilseong_app_products where product_id=$1', [bare.product_id])).sale_opens_at, null);
});

test('앱 등록이 늦어지면 네 번째 실패에, 다시 해도 같은 오류면 첫 실패에 한 번 알린다', async () => {
  await db.query("insert into public.orders(id, order_number, status) values (900,'TEST-900','preparing')");
  await db.exec("insert into public.ilseong_app_jobs(id, order_id, attempts) values (1, 900, 1), (2, 900, 1)");
  const fail = (id, attempts, error) => db.query('with a as (update public.ilseong_app_jobs set attempts=$2 where id=$1) select 1', [id, attempts])
    .then(() => result('select public.ilseong_app_finish_job($1,$2) as result', [id, error]));
  for (const attempts of [1, 2, 3]) await fail(1, attempts, '앱 서버 연결 실패');
  assert.deepEqual(await slack(), []);
  assert.equal((await fail(1, 4, '앱 서버 연결 실패')).status, 'pending');
  assert.equal((await slack()).length, 1);
  await fail(1, 5, '앱 서버 연결 실패');
  await fail(2, 1, '[확인 필요] 앱 서버 오류 404');
  assert.equal((await slack()).length, 2);
  assert.equal((await fail(2, 12, '앱 서버 오류')).status, 'failed');
  assert.equal((await slack()).length, 3);
});

test('권한: 구매자에게 열린 것은 판매 정보뿐이다', async () => {
  const can = async (role, fn) => (await one('select has_function_privilege($1,$2,$3) as ok', [role, fn, 'execute'])).ok;
  assert.equal(await can('anon', 'public.get_ilseong_package_offer(text)'), true);
  for (const fn of ['public._ilseong_app_assign_books(bigint[],uuid)', 'public.ilseong_app_open_scheduled_sales()']) {
    assert.deepEqual([await can('anon', fn), await can('authenticated', fn)], [false, false], fn);
  }
  for (const fn of ['public.admin_schedule_ilseong_sale(bigint[],timestamptz)', 'public.admin_add_ilseong_store_stock(bigint,text,integer)', 'public.admin_create_ilseong_store_product(jsonb)', 'public.admin_get_ilseong_store_stock(bigint[])']) {
    assert.deepEqual([await can('anon', fn), await can('authenticated', fn)], [false, true], fn);
  }
  await actAs(buyer);
  await assert.rejects(db.query("select public.admin_schedule_ilseong_sale(array[1]::bigint[], null)"), /Admin access required/);
});
