import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { makeIdentityDb, uid, migration } from './helpers/member-identity-db.js';

// 2026-12-18 운영 발생: 휴대폰 로그인 계정을 다른 계정으로 통합했더니 마지막 "휴대폰 로그인 연결"이
// 번호 중복(users_phone_key)으로 계속 실패했고, 회원은 통합 화면에서 로그인을 되풀이했다.
test('통합된 원 계정이 Auth에 쥔 번호를 비워 대표 계정에 연결할 수 있다', async t => {
  const db = await makeIdentityDb();
  const rpc = async (sql, args = []) => (await db.query(`select ${sql} result`, args)).rows[0].result;
  const as = n => db.query("select set_config('test.uid',$1,false)", [n ? uid(n) : '']);
  const phone = n => `0106600${String(n).padStart(4, '0')}`;
  const authPhone = number => `82${number.slice(1)}`;
  const account = async (n, number) => {
    await db.query(`insert into auth.users(id,email,email_confirmed_at,raw_app_meta_data,created_at)
      values($1,$2,now(),'{"provider":"email"}',now()-interval '1 day')`, [uid(n), `auth${n}@example.invalid`]);
    await db.query('insert into auth.identities(user_id,provider) values($1,$2)', [uid(n), 'email']);
    await db.query('insert into member_profiles(user_id,email,phone,terms_agreed_at,privacy_agreed_at) values($1,$2,$3,now(),now())',
      [uid(n), `auth${n}@example.invalid`, number]);
    await db.query('insert into member_legacy_phone_accounts(user_id,phone) values($1,$2)', [uid(n), number]);
    await db.query('insert into orders(user_id,total_amount) values($1,10000)', [uid(n)]);
  };
  // 1번호 1계정 전환 전부터 휴대폰 로그인을 쓰던 계정: Auth에는 번호가 있고 번호 주인 기록은 없다.
  const legacyAuthPhone = async (n, number) => {
    await db.exec('alter table auth.users disable trigger zy_sync_confirmed_auth_phone');
    await db.query('update auth.users set phone=$2,phone_confirmed_at=now() where id=$1', [uid(n), number && authPhone(number)]);
    await db.exec('alter table auth.users enable trigger zy_sync_confirmed_auth_phone');
  };
  const otp = async (n, number) => {
    await as(n);
    await db.query(`insert into phone_verification_codes(user_id,phone,code_hash,expires_at)
      values($1,$2,$3,now()+interval '5 minutes')`, [uid(n), number, createHash('sha256').update('123456' + uid(n)).digest('hex')]);
    return rpc("verify_phone_otp('123456')");
  };
  const authUser = async n => (await db.query('select phone,phone_confirmed_at from auth.users where id=$1', [uid(n)])).rows[0];
  const release = n => rpc('release_merged_member_auth_phone($1)', [uid(n)]);
  const bind = n => rpc('get_member_phone_binding($1)', [uid(n)]);
  // Auth 관리 API가 대표 계정에 번호를 넣는 것과 같은 쓰기.
  const connect = (n, number) => db.query('update auth.users set phone=$2,phone_confirmed_at=now() where id=$1', [uid(n), authPhone(number)]);
  try {
    await db.exec('create role supabase_auth_admin');
    for (const name of ['20261001080300_restore_email_signup_phone_verification', '20261001091226_reject_duplicate_phone_signup',
      '20261001104338_align_phone_merge_eligibility', '20261001110924_verified_phone_account_hints',
      '20261004161015_remember_verified_account_login', '20261125152019_release_empty_legacy_phone_claims',
      '20261221155606_release_merged_member_auth_phone']) await db.exec(migration(name));

    // 운영 재현: 카카오 계정(1201)과 휴대폰 로그인 계정(1202)이 같은 번호, 둘 다 이용 이력 있음.
    await account(1201, phone(1201)); await account(1202, phone(1201));
    await legacyAuthPhone(1202, phone(1201));
    assert.equal((await otp(1201, phone(1201))).status, 'merge_required');
    const request = await rpc('start_member_account_merge()');
    await as(1202);
    await db.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({ amr: [{ method: 'password', timestamp: Math.floor(Date.now() / 1000) + 1 }] })]);
    await rpc('prove_member_account_merge($1,$2)', [request.id, request.secret]);
    await as(1201);
    await db.query("select set_config('request.jwt.claims',$1,false)", [JSON.stringify({ amr: [{ method: 'oauth', timestamp: Math.floor(Date.now() / 1000) + 2 }] })]);
    await rpc('prove_member_account_merge($1,$2)', [request.id, request.secret]);
    assert.equal((await rpc('complete_member_account_merge($1,$2,$3)', [request.id, request.secret, uid(1201)])).success, true);

    await t.test('비우기 전에는 대표 계정 연결이 번호 중복으로 실패한다(운영 오류 재현)', async () => {
      assert.equal((await bind(1201)).previous_user_id, uid(1202));
      await assert.rejects(connect(1201, phone(1201)), /unique|duplicate/i);
    });
    await t.test('통합된 원 계정이라도 다른 번호를 쥐고 있으면 건드리지 않는다', async () => {
      await legacyAuthPhone(1202, phone(1299));
      assert.deepEqual(await release(1201), { released: 0 });
      assert.equal((await authUser(1202)).phone, authPhone(phone(1299)));
      await legacyAuthPhone(1202, phone(1201));
    });
    await t.test('통합되지 않은 다른 회원의 번호는 건드리지 않는다', async () => {
      await account(1203, phone(1203));
      assert.equal((await otp(1203, phone(1203))).status, 'verified');
      await connect(1203, phone(1203));
      assert.deepEqual(await release(1203), { released: 0 });
      assert.deepEqual(await release(1201), { released: 1 });
      assert.equal((await authUser(1203)).phone, authPhone(phone(1203)));
    });
    await t.test('원 계정의 번호만 비우고, 번호 주인 기록과 통합 결과는 그대로 둔다', async () => {
      assert.deepEqual(await authUser(1202), { phone: null, phone_confirmed_at: null });
      assert.equal((await db.query('select user_id from member_phone_identities where phone=$1', [phone(1201)])).rows[0].user_id, uid(1201));
      assert.equal((await db.query('select target_user_id from member_account_merges where source_user_id=$1', [uid(1202)])).rows[0].target_user_id, uid(1201));
      assert.notEqual((await db.query('select withdrawal_requested_at from member_profiles where user_id=$1', [uid(1202)])).rows[0].withdrawal_requested_at, null);
    });
    await t.test('비운 뒤에는 대표 계정에 번호가 연결되고, 다시 불러도 결과가 같다', async () => {
      await connect(1201, phone(1201));
      assert.equal((await authUser(1201)).phone, authPhone(phone(1201)));
      assert.equal((await bind(1201)).previous_user_id, null);
      assert.deepEqual(await release(1201), { released: 0 });
      assert.equal((await authUser(1201)).phone, authPhone(phone(1201)));
      await as(1201);
      assert.equal((await rpc('get_my_member_identity()')).status, 'verified');
    });
    await t.test('번호 인증이 없는 계정·통합되어 사라진 계정으로는 부를 수 없다', async () => {
      await account(1204, phone(1204));
      await assert.rejects(release(1204), /휴대폰 인증이 필요/);
      await assert.rejects(release(1202), /휴대폰 인증이 필요/);
    });
    await t.test('서버(service_role)만 실행할 수 있다', async () => {
      const signature = 'public.release_merged_member_auth_phone(uuid)';
      for (const role of ['anon', 'authenticated']) {
        assert.equal(await rpc("has_function_privilege($1,$2,'EXECUTE')", [role, signature]), false);
      }
      assert.equal(await rpc("has_function_privilege('service_role',$1,'EXECUTE')", [signature]), true);
    });
  } finally { await db.close(); }
});
