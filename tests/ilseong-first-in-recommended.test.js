// 홈 추천순 맨 앞에 일성월심이 항상 오는지 list_public_store_products를 PGlite PostgreSQL에서 실제로 실행해 확인한다.
// 운영 DB에는 접속하지 않는다.
import { after, before, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { PGlite } from '@electric-sql/pglite';
import { pg_trgm } from '@electric-sql/pglite/contrib/pg_trgm';

const migration = readFileSync(new URL('../supabase/migrations/20261228165000_ilseong_first_in_recommended.sql', import.meta.url), 'utf8');
const db = new PGlite({ extensions: { pg_trgm } });
const list = async (sort, args = '') =>
  (await db.query(`select id::int, available_option_count from public.list_public_store_products(p_sort => $1${args})`, [sort])).rows;
const ids = async (sort, args) => (await list(sort, args)).map(({ id }) => id);

const ILSEONG = 9;

before(async () => {
  await db.exec(`
    create extension pg_trgm;
    create function public.extract_chosung(text) returns text language sql immutable as 'select $1';
    create function public.storefront_condition_grade_rank(text) returns integer language sql immutable as 'select 1';
    create table public.products(id bigint primary key, title text, option text, subject text, brand text, book_type text,
      published_year integer, instructor_name text, cover_image_url text, search_text text, search_chosung text, is_listed boolean default true);
    create table public.books(id bigint generated always as identity primary key, product_id bigint, option text, published_year integer,
      status text default 'on_sale', is_public boolean default true, condition_grade text default 'S', price integer, original_price integer,
      cover_image_url text, inspection_image_urls text[], writing_percentage integer, has_damage boolean, inspection_notes text,
      inspected_at timestamptz, created_at timestamptz default now());
    create table public.orders(id bigint primary key, payment_status text, status text, paid_at timestamptz, pg_approved_at timestamptz);
    create table public.order_items(order_id bigint, product_id bigint, quantity integer, refunded_at timestamptz);
    create table public.wishlist_items(product_id bigint);
    create table public.product_recommendations(product_id bigint primary key, sort_order integer, is_enabled boolean default true);
    create table public.ilseong_app_products(product_id bigint primary key);
    insert into public.products(id, title, subject, brand, book_type, search_text) values
      (1, '추천 1번 교재', '국어', '시대인재', 'N제', '추천 1번 교재'), (2, '추천 2번 교재', '수학', '강남대성', 'N제', '추천 2번 교재'),
      (3, '많이 팔린 교재', '영어', '시대인재', 'N제', '많이 팔린 교재'), (${ILSEONG}, '일성월심 8주 패키지', '기타', '기타', '주간지', '일성월심 8주 패키지');
    insert into public.product_recommendations values (1, 0), (2, 10);
    insert into public.ilseong_app_products values (${ILSEONG});
    insert into public.orders values (1, 'paid', 'preparing', now(), null);
    insert into public.order_items values (1, 3, 1, null);
  `);
  await db.exec(migration);
});
beforeEach(async () => {
  await db.exec(`
    truncate public.books;
    update public.products set is_listed = true;
    delete from public.product_recommendations where product_id = ${ILSEONG};
    insert into public.books(product_id, price) values (1, 30000), (2, 20000), (3, 10000), (${ILSEONG}, 259000), (${ILSEONG}, 259000);
  `);
});
after(async () => { await db.close(); });

test('추천순: 어드민 추천 1번보다 앞에 한 번만 나온다', async () => {
  assert.deepEqual(await ids('recommended'), [ILSEONG, 1, 2, 3]);
  assert.deepEqual(await ids('recommended', ', p_limit => 2'), [ILSEONG, 1]);
  assert.deepEqual(await ids('recommended', ', p_limit => 2, p_offset => 2'), [2, 3]);
});

test('추천순: 어드민 추천 목록에서 뒤에 넣거나 꺼도 맨 앞에 남는다', async () => {
  await db.exec(`insert into public.product_recommendations values (${ILSEONG}, 900, true)`);
  assert.equal((await ids('recommended'))[0], ILSEONG);
  await db.exec(`update public.product_recommendations set is_enabled = false where product_id = ${ILSEONG}`);
  assert.equal((await ids('recommended'))[0], ILSEONG);
});

test('다른 정렬과 과목 필터는 그대로다', async () => {
  assert.deepEqual(await ids('price_low'), [3, 2, 1, ILSEONG]);
  assert.equal((await ids('popular'))[0], 3);
  assert.deepEqual(await ids('recommended', ", p_subjects => array['국어']"), [1]);
});

test('다 팔리면 품절로 맨 앞에 남고, 보통 교재는 전처럼 빠진다', async () => {
  await db.exec(`update public.books set status = 'reserved' where product_id in (${ILSEONG}, 2)`);
  const rows = await list('recommended');
  assert.deepEqual(rows.map(({ id }) => id), [ILSEONG, 1, 3]);
  assert.equal(rows[0].available_option_count, 0);
});

test('비공개로 바꾸거나 숨긴 재고만 남으면 목록에서 빠진다', async () => {
  await db.exec(`update public.products set is_listed = false where id = ${ILSEONG}`);
  assert.deepEqual(await ids('recommended'), [1, 2, 3]);
  await db.exec(`update public.products set is_listed = true; update public.books set is_public = false where product_id = ${ILSEONG};
    update public.books set status = 'reserved' where id = (select max(id) from public.books where product_id = ${ILSEONG})`);
  assert.deepEqual(await ids('recommended'), [1, 2, 3]);
});
