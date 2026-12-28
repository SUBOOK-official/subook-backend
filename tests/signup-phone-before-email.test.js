import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { makeIdentityDb, uid, migration } from './helpers/member-identity-db.js';

const hash = value => createHash('sha256').update(value).digest('hex');

test('휴대폰 번호를 이메일보다 먼저 인증하는 이메일 가입', async t => {
  const db = await makeIdentityDb();
  const rpc = async (sql, args = []) => (await db.query(`select ${sql} result`, args)).rows[0].result;
  const secret = n => String(n).padStart(64, 'a');
  const reserve = (n, email, phone) => rpc('reserve_signup_phone_challenge($1,$2,$3,$4,$5,$6)',
    [uid(n), email, phone, hash(secret(n)), hash('123456'), hash(`ip${n}`)]);
  const verify = n => rpc('verify_signup_phone_challenge($1,$2,$3)', [uid(n), hash(secret(n)), hash('123456')]);
  const proof = n => ({ signup_phone_id: uid(n), signup_phone_secret: secret(n) });
  const hook = (email, metadata) => rpc('before_member_user_created($1)', [{ user: { email, app_metadata: { provider: 'email' }, user_metadata: metadata } }]);
  const signUp = (n, email, metadata) => db.query(`insert into auth.users(id,email,raw_app_meta_data,raw_user_meta_data,email_confirmed_at)
    values($1,$2,'{"provider":"email"}',$3,now())`, [uid(n), email, JSON.stringify(metadata)]);
  const challenge = async n => (await db.query('select email,claimed_user_id from member_signup_phone_challenges where id=$1', [uid(n)])).rows[0];
  try {
    await db.exec('create role supabase_auth_admin');
    for (const name of ['20261001080300_restore_email_signup_phone_verification', '20261001091226_reject_duplicate_phone_signup',
      '20261001104338_align_phone_merge_eligibility', '20261001110924_verified_phone_account_hints',
      '20261004161015_remember_verified_account_login', '20261117180240_allow_apple_member_login',
      '20261229120000_signup_phone_before_email']) await db.exec(migration(name));

    await t.test('이메일 없이 인증한 번호는 처음 가입한 이메일에만 묶인다', async () => {
      assert.equal((await reserve(901, null, '01055559001')).success, true);
      assert.ok((await hook('first@example.invalid', proof(901))).error, '문자 확인 전에는 가입할 수 없다');
      assert.equal((await verify(901)).status, 'verified');
      assert.ok((await hook('first@example.invalid', { ...proof(901), signup_phone_secret: 'b'.repeat(64) })).error, '비밀값이 다르면 거절');
      assert.deepEqual(await hook('first@example.invalid', proof(901)), {});
      await signUp(911, 'First@example.invalid', proof(901));
      assert.deepEqual(await challenge(901), { email: 'first@example.invalid', claimed_user_id: uid(911) });
      assert.ok((await hook('second@example.invalid', proof(901))).error, '한 번 쓴 인증은 다른 이메일로 다시 쓸 수 없다');
      await assert.rejects(signUp(912, 'second@example.invalid', proof(901)), /휴대폰 인증/);
    });
    await t.test('이메일을 함께 보낸 이전 화면의 인증은 그 이메일로만 쓴다', async () => {
      await reserve(902, 'old@example.invalid', '01055559002'); await verify(902);
      assert.ok((await hook('other@example.invalid', proof(902))).error);
      assert.deepEqual(await hook('old@example.invalid', proof(902)), {});
    });
    await t.test('20분이 지난 인증과 이미 가입된 번호는 거절', async () => {
      await reserve(903, null, '01055559003'); await verify(903);
      await db.query("update member_signup_phone_challenges set expires_at=now()-interval '1 second' where id=$1", [uid(903)]);
      assert.ok((await hook('late@example.invalid', proof(903))).error);
      await db.query("delete from member_auth_sms_attempts");
      await reserve(904, null, '01055559001');
      assert.equal((await verify(904)).status, 'existing_account');
      assert.ok((await hook('again@example.invalid', proof(904))).error);
    });
    await t.test('형식이 틀린 이메일과 일반 사용자 호출은 막는다', async () => {
      await assert.rejects(reserve(905, 'not-an-email', '01055559005'), /입력 정보/);
      for (const role of ['anon', 'authenticated']) {
        await db.exec(`set role ${role}`);
        await assert.rejects(reserve(906, null, '01055559006'), /permission denied/);
        await assert.rejects(hook('x@example.invalid', proof(901)), /permission denied/);
        await db.exec('reset role');
      }
    });
  } finally { await db.close(); }
});
