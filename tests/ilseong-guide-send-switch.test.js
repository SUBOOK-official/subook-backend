// 앱 이용 안내 알림톡을 모아 두는 스위치를 PGlite PostgreSQL에서 실제로 실행해 확인한다. 운영 DB에는 접속하지 않는다.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { after, before, test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

const read = (name) => readFileSync(new URL(`../supabase/migrations/${name}`, import.meta.url), 'utf8');
const db = new PGlite();
const rows = async (sql, params = []) => (await db.query(sql, params)).rows;
const result = async (sql, params = []) => (await rows(sql, params))[0].r;
const slack = async () => (await rows('select text from ops_alerts')).map((row) => row.text);
const outstanding = (orderId) => result('select _ilseong_app_order_outstanding($1) as r', [orderId]);
const setSending = (enabled) => result('select ilseong_app_set_guide_sending($1) as r', [enabled]);
const claim = () => result('select ilseong_app_claim_job() as r');
const finish = (jobId, error = null) => result('select ilseong_app_finish_job($1, $2) as r', [jobId, error]);
const waiting = async () => (await result('select ilseong_app_admin_overview() as r')).counts.guides_waiting;

// 결제 확인 → 등록(발급)까지. 안내 알림톡은 아직 보내지 않은 상태로 둔다.
async function paidAndIssued(orderId, itemId) {
  await db.query('insert into orders(id, order_number) values ($1, $2)', [orderId, `ORD-${orderId}`]);
  await db.query('insert into order_items(id, order_id, book_id, product_id) values ($1, $2, 11, 1)', [itemId, orderId]);
  await db.query("update orders set payment_status='paid', status='preparing' where id = $1", [orderId]);
  const job = await claim();
  assert.equal(job.order_id, orderId);
  await db.query('select ilseong_app_record_lines($1, $2::jsonb)', [orderId, JSON.stringify([{ lineRef: `${itemId}-1`, code: `CODE-${orderId}`, status: 'ISSUED' }])]);
  return job;
}

before(async () => {
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema auth;
    create function auth.uid() returns uuid language sql stable as $$select null::uuid$$;
    create function is_admin_user() returns boolean language sql stable as $$select true$$;
    create table ops_alerts(text text);
    create function notify_ops_slack(p_text text) returns void language sql as $$insert into ops_alerts values (p_text)$$;
    create table products(id bigint primary key, title text default '일성월심', option text, status text default 'selling', is_listed boolean not null default true);
    create function products_enforce_derived_status() returns trigger language plpgsql as $$ begin return new; end $$;
    create trigger products_enforce_derived_status_trigger before insert or update of status, is_listed on products
      for each row execute function products_enforce_derived_status();
    create table books(id bigint primary key, product_id bigint references products(id));
    create table orders(id bigint primary key, user_id uuid, order_number text, status text default 'pending', payment_status text default 'pending',
      shipping_recipient_name text default '홍길동', shipping_recipient_phone text default '010-1234-5678');
    create table order_items(id bigint primary key, order_id bigint references orders(id), book_id bigint references books(id),
      product_id bigint, title text default '일성월심 학습지', quantity integer default 1, refunded_at timestamptz);
    create table direct_sale_products(product_id bigint primary key references products(id));
    create table guest_order_lookup_attempts(id bigint generated always as identity, bucket_key text, attempted_at timestamptz default now());
    create table notification_logs(id bigint generated always as identity primary key, notification_type text not null,
      constraint notification_logs_notification_type_check check (notification_type in ('order_confirmed')));
    create table member_profiles(user_id uuid, email text);
    insert into products(id) values (1);
    insert into books(id, product_id) values (11, 1);
  `);
  await db.exec(read('20261109144159_ilseong_app_package_codes.sql'));
  await db.exec(read('20261118121612_ilseong_app_no_buyer_codes.sql'));
  // 20261227101500이 더한 칸 중 이 migration이 읽는 것
  await db.exec('alter table ilseong_app_settings add column test_buyer_id uuid; alter table ilseong_app_products add column sale_opens_at timestamptz;');
  await db.query('select admin_set_ilseong_app_product(1, true)');
  await db.exec(read('20261229150000_ilseong_guide_send_switch.sql'));
});
after(async () => { await db.close(); });

test('기본은 꺼짐: 등록이 끝나면 안내를 안 보냈어도 처리가 끝나고 경고가 나지 않는다', async () => {
  assert.equal((await result('select ilseong_app_get_settings() as r')).guide_send_enabled, false);
  const job = await paidAndIssued(100, 501);
  assert.equal(await outstanding(100), false);
  assert.equal((await finish(job.id)).status, 'done');
  const second = await paidAndIssued(200, 601);
  assert.equal((await finish(second.id)).status, 'done');
  assert.equal(await waiting(), 2);
  assert.equal(await claim(), null);
  assert.deepEqual(await slack(), []);
});

test('꺼져 있어도 등록과 환불 처리는 남은 일로 친다', async () => {
  await db.query('insert into orders(id, order_number) values (300, $1)', ['ORD-300']);
  await db.query('insert into order_items(id, order_id, book_id, product_id) values (701, 300, 11, 1)');
  await db.query("update orders set payment_status='paid', status='preparing' where id = 300");
  assert.equal(await outstanding(300), true, '등록 전');
  const job = await claim();
  await db.query('select ilseong_app_record_lines(300, $1::jsonb)', [JSON.stringify([{ lineRef: '701-1', code: 'CODE-300', status: 'ISSUED' }])]);
  await finish(job.id);
  await db.query('update order_items set refunded_at = now() where id = 701');
  assert.equal(await outstanding(300), true, '환불 처리 전');
  assert.equal(await waiting(), 2, '환불한 주문은 안내를 기다리지 않는다');
  const revoke = await claim();
  assert.equal(revoke.order_id, 300);
  await db.query("select ilseong_app_mark_revoke_processed(300, array['701-1'])");
  assert.equal((await finish(revoke.id)).status, 'done');
});

test('켜면 기다리던 주문만 한 번씩 대기열에 올라가고, 안내를 보내야 끝난다', async () => {
  const on = await setSending(true);
  assert.equal(on.settings.guide_send_enabled, true);
  assert.equal(on.queued, 2);
  assert.equal((await setSending(true)).queued, 2);
  assert.equal(await result("select count(*)::int as r from ilseong_app_jobs where status = 'pending'"), 2, '두 번 켜도 주문마다 하나');
  const jobs = [await claim(), await claim()];
  assert.deepEqual(jobs.map((job) => job.order_id).sort(), [100, 200]);
  assert.equal(await claim(), null);
  for (const job of jobs) {
    assert.equal(await outstanding(job.order_id), true);
    await db.query('select ilseong_app_mark_notified($1, (select array_agg(line_ref) from order_app_codes where order_id = $1))', [job.order_id]);
    assert.equal((await finish(job.id)).status, 'done');
  }
  assert.equal(await waiting(), 0);
  assert.equal((await setSending(true)).queued, 0, '이미 받은 주문에는 다시 가지 않는다');
});

test('켠 뒤의 새 주문은 안내까지 보내야 끝나고, 끄면 다시 모아 둔다', async () => {
  const job = await paidAndIssued(400, 801);
  assert.equal((await finish(job.id)).again, true);
  assert.equal((await setSending(false)).queued, 0);
  assert.equal((await finish((await claim()).id)).status, 'done');
  assert.equal(await waiting(), 1);
  await assert.rejects(setSending(null), /켤지 끌지/);
});

test('슬랙 경고: 안내 알림톡만 못 나간 것과 앱 등록이 막힌 것을 구분한다', async () => {
  const alertFor = async (error, attempts) => {
    await db.exec('truncate ops_alerts');
    const id = await result("insert into ilseong_app_jobs(order_id, status, attempts) values (100, 'pending', $1) returning id as r", [attempts]);
    await finish(id, error);
    await db.query('delete from ilseong_app_jobs where id = $1', [id]);
    return (await slack())[0];
  };
  assert.match(await alertFor('알림톡 발송 실패: 401', 4), /앱 이용 안내 알림톡이 나가지 않고 있어요\(앱 등록은 끝났어요\) — 주문 ORD-100/);
  assert.match(await alertFor('앱 서버 연결 실패', 4), /앱 등록이 늦어지고 있어요 — 주문 ORD-100/);
  assert.match(await alertFor('알림톡 발송 실패: 401', 12), /앱 등록은 끝났어요\) 12회 실패/);
  assert.match(await alertFor('앱 서버 연결 실패', 12), /일성월심 앱 등록 12회 실패/);
});

test('권한: 새 함수는 서버만 부른다', async () => {
  for (const fn of ['ilseong_app_set_guide_sending(boolean,uuid)', '_ilseong_app_guide_waiting_orders()', 'ilseong_app_finish_job(bigint,text)', 'ilseong_app_admin_overview()']) {
    for (const [role, expected] of [['anon', false], ['authenticated', false], ['service_role', true]]) {
      assert.equal(await result('select has_function_privilege($1, $2, $3) as r', [role, fn, 'execute']), expected, `${role} ${fn}`);
    }
  }
});
