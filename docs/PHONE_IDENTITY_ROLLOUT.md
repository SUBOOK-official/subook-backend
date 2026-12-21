# 휴대폰 인증과 회원 선택 통합 — 2026-10-01

현재 정책: **2026-10-01 사용자 정정 — 이메일 필수, 기존 이메일/비밀번호·카카오/구글 가입 유지, 번호 인증 추가.** 전화번호 단독 가입은 오해한 구현이므로 폐지한다. 1번호1계정·기존 회원 강제 인증·대표 선택 통합·친구 초대 1회는 유지한다.

## 통합 뒤 휴대폰 로그인 연결 실패 (2026-12-22)

운영 발생(12/18): 카카오 계정과 휴대폰 로그인 계정(1번호 1계정 전환 전부터 Auth에 번호가 있던 계정)을 통합했다. DB 통합(`complete_member_account_merge`)은 끝났지만 마지막 단계인 대표 계정 번호 연결이 인증 서버에서 `users_phone_key` 중복(500)으로 계속 실패했다. 화면은 오류에 머물렀고 저장된 통합 요청이 남아, 회원은 통합 화면에서 계정별 로그인을 되풀이했다.

원인: `/api/auth/member-identity`가 원 계정의 번호를 비우려고 Auth 관리 API에 `{ phone: "" }`를 보냈는데, Auth는 빈 번호를 "변경 없음"으로 처리한다(200을 돌려주고 번호는 그대로). 관리 API로는 번호를 비울 수 없다. 근거: [supabase/auth `adminUserUpdate`](https://github.com/supabase/auth/blob/master/internal/api/admin.go) — `if params.Phone != ""`일 때만 번호를 다룬다. 그전 통합 4건은 원 계정이 Auth에 번호가 없어 이 분기를 타지 않았다.

`20261221155606_release_merged_member_auth_phone.sql` — `release_merged_member_auth_phone(대표 계정)`이 **그 대표 계정으로 통합이 끝난 원 계정**이 Auth에 쥔 **같은 번호**만 비운다(`auth.users.phone`, `phone_confirmed_at`). 다른 번호·통합되지 않은 회원·번호 주인 기록·프로필·자산은 건드리지 않고, 다시 불러도 결과가 같다. service_role 전용. API는 이 함수를 부른 다음 기존대로 대표 계정에 번호를 연결한다.

- 원 계정의 `auth.identities` phone 행은 그대로 둔다(로그인은 `auth.users.phone`으로 찾으므로 영향 없음, 원 계정은 30일 뒤 파기).
- 적용 시점 운영 집계: Auth에 번호가 있는 계정 253개 중 번호 주인이 아닌 계정은 위 1건뿐. 같은 상태의 다른 계정은 없다.
- 12/22 사용자 승인("복구 진행")으로 위 1건을 복구했다. 운영 API와 같은 순서(번호 연결 조회 → `release_merged_member_auth_phone` → 대표 계정에 관리 API로 번호 연결)를 서버 키로 실행했다. 결과: 원 계정 Auth 번호 없음, 대표 계정 번호 연결·확인 완료, 번호 주인이 아닌데 Auth에 번호를 쥔 계정 0개. 프로필·자산·통합 기록은 바꾸지 않았다.

검증: 신규 DB 테스트 8개(`tests/merged-auth-phone-release.test.js`, 운영 오류 재현 포함), 인증 관련 DB 테스트 68개, API 모의 테스트(원 계정에 관리 API를 부르지 않음·비우기 실패 시 연결 중단). 운영 스키마에서 12/18 건으로 비우기→연결→재호출을 실행하고 전체 롤백했다.

## 이력 없는 계정의 번호 기록은 인증을 막지 않음 (2026-11-26)

제보: 주문 이력이 있는 전환 전 계정(관리자 겸용)이 번호를 인증했는데, 같은 번호가 적힌 **이력 없는 빈 계정 2개로 로그인하라**는 안내가 나왔다. 관리자 겸용 계정은 통합 대상에서 빠지므로 통합 화면 대신 기존 계정 안내로 떨어진 것이다. 안내대로 빈 계정에서 인증·통합하면 빈 계정이 번호 주인이 되어 본 계정은 그 번호를 쓸 수 없게 되는 함정이었다.

`20261125152019_release_empty_legacy_phone_claims.sql` — 전환 전 번호 기록(`member_legacy_phone_accounts`)은 가입 때 적기만 한 미인증 값이고, 빈 계정에는 옮길 내역이 없으므로 걸림돌에서 뺀다.

- **인증하는 계정이 전환 전 회원(프로필 있음)** 이면, 같은 번호가 적힌 다른 전환 전 계정 중 이력 없는 계정은 충돌로 보지 않고 바로 인증한다.
- **이력** = 주문·결제 세션·수거 신청·검수 입고(shipments)·정산·포인트·후기·사용한 쿠폰 중 하나라도 있음(`_member_phone_record_holds`). 장바구니·찜·배송지·정산계좌·미사용 쿠폰·구사이트 고객 연결만 있으면 빈 계정이다.
- 통합 후보에서도 빈 계정을 뺀다. 이력 있는 계정이 둘 이상일 때만 대표 계정 선택 통합으로 간다.
- 기존 계정 안내는 이력 있는 계정이 있으면 그 계정만 보여준다.
- **그대로 둔 것**: 신규 가입·전환 뒤 계정·프로필 없는 과거 OAuth가 기존 번호와 겹치면 빈 계정이어도 기존 계정 안내(쿠폰 중복 방지). 관리자 겸용 계정의 번호 기록은 이력과 무관하게 계속 충돌. 인증된 번호 주인·1번호1계정·통합 시 계정별 로그인 증명. 회원·번호 기록·빈 계정 데이터는 수정·삭제하지 않는다.

적용 시점 운영 집계: 인증된 주인이 없는 중복 묶음 25개 중 전부 빈 계정 18개(누가 인증해도 바로 완료), 한 계정만 이력 6개(그 계정은 바로 완료), 둘 이상 이력 1개(기존 통합 유지). 빈 계정 상당수는 2026-07-24 구사이트 회원 사전 생성분이다.

검증: 신규 DB 테스트 14개(`tests/empty-legacy-phone-claims.test.js`, 제보 재현 포함), 기존 인증 테스트에 새 규칙을 얹은 회귀 27개 중 의도한 2건(빈 계정 둘 → 통합 대신 바로 인증)만 달라짐. 운영 스키마에서 migration 본문을 실행해 위 집계·제보 계정 상태·신규 가입 차단 유지·비공개 함수 권한을 확인한 뒤 트랜잭션 전체를 롤백하고, 흔적이 없음을 확인한 다음 적용했다. 실제 문자 발송과 고객 계정 통합·수정은 하지 않았다.

## 이메일 가입 복원

### 신규 중복 가입 처리 (사용자 후속 확정)

모든 회원은 이메일+인증 전화번호가 필수이며 로그인 수단은 이메일/카카오/구글이다. 신규 가입 시 이미 등록된 이메일 또는 인증 번호가 겹치면 **기존 계정으로 로그인 안내**한다. 새 계정을 만든 뒤 통합하지 않는다. 카카오는 서버가 인증된 번호를 받았으면 SMS 생략, 미제공은 SMS. 구글의 번호 미제공도 SMS 처리한다.

일반 회원의 번호 단독 로그인은 SMS hook에서도 차단한다. 앞선 오해로 이미 생긴 이메일 없는 Phone 계정 1개의 이메일 등록 복구만 한시적으로 허용하며, 이메일 등록 이후에는 그 경로도 종료된다.

`20261001091226_reject_duplicate_phone_signup.sql`은 SMS 검증 응답·Before User Created·번호 귀속 트리거에서 중복을 검사한다. SMS 확인 이후 다른 가입자가 먼저 번호를 등록하는 경쟁도 번호 잠금과 트리거로 거부한다. 신규 OAuth 인증 레코드에는 중복 번호로 회원 프로필/쿠폰을 만들지 않는다. `get_my_member_identity()`도 `existing_account`를 반환하므로 카카오 콜백/새로고침에서도 같은 안내가 유지된다. 전체 이메일·번호나 타 계정 자산을 응답하지 않는다.

기존 대표 선택 통합은 `auth.users.created_at < member_identity_policy.activated_at`인 전환 전 계정에만 허용한다. 신규 계정의 직접 통합 RPC 호출과 구버전 미완료 통합 요청도 차단한다. 고객 데이터 삭제나 실제 고객 통합은 수행하지 않는다.

검증: 신규 정책 DB 테스트(카카오 정상/동일 계정 재로그인/구글 중복 SMS/카카오 중복/이메일 사전 차단/경쟁/기존 통합/정상 가입/초대 보상), 모의 브라우저 이메일 중복·구글 SMS 중복·카카오 번호 제공/미제공/중복·모바일, 운영 스키마 롤백 검증.

운영 완료: Backend `6b07239`, Frontend `1f037d9`, production `dpl_41yLYP2sYnEhZQpG54KPV4SkzBFj` READY / production. 적용 migration 이력 확인, 설치된 함수로 중복 SMS/사전 가입 hook/직접 통합 차단을 실행 후 전체 롤백, 운영 Auth의 이메일/번호 없는 가입 거부 확인. 배포 번들 모의 브라우저 검증과 데스크톱/모바일 시각 확인 통과. 실제 카카오 계정 로그인 및 이번 정정 후 실제 SMS 재발송은 하지 않았다.

### 앞선 이메일 필수 전환 이력

2026-10-01 운영 적용 완료: Backend `54cf3a0`, Frontend `1e827cb`, production `dpl_J3Hxbf9ctyyehfVTcMVA2tYdx9uU` — READY / production. 신규 migration 적용 이력 및 Auth hook 설정을 다시 읽어 확인했다. 실제 Auth API에서 번호 증명 없는 이메일 가입과 이메일 없는 번호 가입이 모두 400으로 생성 전에 거부됐다. 검증 중 문자/이메일은 발송하지 않았고 새 테스트 계정도 남지 않았다.

- Migration `20261001080300_restore_email_signup_phone_verification.sql`: 가입 전 SMS 증명 전용 RLS 테이블, Before User Created SQL hook, 이메일 필수, OAuth 프로필 생성 지연, 인증된 카카오 번호 연결. 개인정보 삭제·고객 통합·금액 변경 없음.
- 이메일 가입: SMS 증명 → 기존 이메일 OTP → 비밀번호·이름·약관 완료. 증명은 이메일에 묶이고 1회만 사용한다. metadata에 전화번호를 쓰는 것으로 우회할 수 없다.
- OAuth: 내부 Auth 인증 레코드는 콜백에 필요하지만 회원 프로필은 번호 확인 뒤 생성한다. 이메일이 없는 OAuth도 신규 생성 hook에서 거부한다.
- 카카오: 서버에서 `GET /v1/oidc/userinfo`, JWT의 Kakao identity와 `sub` 일치, `phone_number_verified=true`, 국내 번호 형식을 모두 확인한 경우 추가 SMS 생략. 미제공/연결 실패 시 SMS. 기존 OAuth 동의 스코프를 임의 변경하지 않았다. 실제 카카오 계정의 이 경로는 아직 E2E 확인하지 않았으며 API 모의 테스트로 검증했다.
- Supabase 기본 Kakao provider는 현재 이메일/프로필 위주로 저장하며 전화번호를 매핑하지 않는다. 운영 Auth identities 650건 중 전화번호 필드가 있는 건은 0건이었다(2026-10-01 조사 시점).
- 번호만으로 만들어진 실제 계정 1개는 보존한다. 복구 로그인 후 실제 이메일·비밀번호 등록을 강제한다. Phone provider는 복구용으로 유지하고 새 번호 계정 생성은 hook으로 차단한다.
- Hook 설정: `hook_before_user_created_enabled=true`, `hook_before_user_created_uri=pg-functions://postgres/public/before_member_user_created`. 기존 SMS hook·OAuth·이메일 확인 설정 유지. DB `phone_signup_enabled=false`, `enabled/merge_enabled=true`.
- 검증: frontend 273개, 신규 DB 정책 7개 및 기존 회귀 10개, lint/public/admin build, 모의 브라우저 이메일가입·복구게이트·통합. 운영 스키마에서 증명/가입/카카오 연결/쿠폰/통합 실행 후 트랜잭션 전체 롤백 성공. 실제 문자 재발송과 실제 고객 계정 통합은 하지 않았다.
- 복구: hook 오류는 해당 hook만 해제하여 원인을 점검한다. 이메일 필수 화면과 고객 데이터/통합 원장은 보존한다. 전화번호 단독 가입 화면으로 되돌리지 않는다.

공식 근거: [가입 생성 전 hook](https://supabase.com/docs/guides/auth/auth-hooks/before-user-created-hook), [SQL hook 권한·URI](https://supabase.com/docs/guides/auth/auth-hooks), [카카오 UserInfo](https://developers.kakao.com/docs/ko/kakaologin/rest-api#oidc-user-info), [Supabase Kakao provider](https://github.com/supabase/auth/blob/master/internal/api/provider/kakao.go).

## 아래는 최초 운영 전환 이력 (이메일 관련 정책은 위 정정이 우선)

운영 검증: 실제 SMS 수신·OTP 인증 성공, 인증되지 않은 중복 계정의 Data API 403, 실서비스 대표 선택 화면/마스킹/모바일 표시를 확인했다. 임시 계정은 자산이 없음을 확인 후 삭제했고 기존 회원은 통합하지 않았다. 실제 DB 스키마와 트리거의 통합/가입/초대 발급은 트랜잭션에서 실행 후 전체 롤백했다.

배포: Frontend `e5b688d`, Backend `b2c340f`. Production `dpl_jm6j4PTfiDSqsCxY7XyrFdyEx1Vq` — READY. 현재 `enabled`, `phone_signup_enabled`, `merge_enabled` 모두 true.

## 확정 정책

- 초대 링크 첫 성공 때 초대자·친구 각 4,000원 동시 발급, 교재 30,000원 이상·발급 후 30일. 링크 재사용 보상 불가. 친구 본인의 초대 권리는 별도 1회.
- 신규 가입은 이메일 필수·기존 이메일/소셜 흐름에 국내 010 번호 인증을 추가한다. 번호 단독 가입 정책은 폐지했다.
- 기존 이메일·카카오·구글 로그인 유지. 미인증 회원은 휴대폰 인증을 완료해야 이용 가능.
- 인증된 번호는 한 활성 계정만 소유. 입력 phone과 실제 인증 소유권은 별도이며 전환 당시 기존 번호만 통합 후보로 보존한다.
- 같은 번호의 계정은 각각 로그인 확인 후 회원이 대표 계정 선택. 번호 일치만으로 타 계정의 주문·포인트를 보여주거나 옮기지 않는다.
- 확인된 계정 전체를 선택한 대표 계정으로 통합한다. 미확인 후보는 이동하지 않는다. 다른 사람의 계정/번호 재할당은 고객센터에서 확인한다.
- 원 계정은 이용 중지 후 기존 30일 개인정보 파기 절차에 편입. 기존 이메일·소셜 로그인 자격을 대표 계정에 임의로 연결하지 않는다. 대표 계정의 기존 로그인 방법과 휴대폰 로그인을 사용한다.

## 확인한 운영 현황

전환 직전 집계: 회원 1,238명 / 번호 없음 57 / 잘못된 번호 9 / 기존 OTP 인증 47 / 번호 중복 30그룹·63계정. 인증된 번호에도 1그룹·2계정 중복이 있어 단독 인증 45계정만 자동 승계했다. 중복 2계정은 인증 증거를 보존하고 재인증 후 회원 선택으로 통합한다. 조사 스크립트 `scripts/audit-phone-account-migration.mjs`는 개인정보/키를 출력하지 않는다.

## 데이터 및 접근 제어

- `member_phone_identities`: 인증 번호 유일성. 클라이언트 직접 접근 금지/RLS.
- `member_phone_proofs`: 20분 소유 증명. OTP 오입력 횟수는 실패 응답으로 커밋하여 5회 제한이 롤백되지 않는다.
- `member_merge_requests`: 난수 capability의 해시, 후보 스냅샷, 각 요청 JWT의 `amr` 재로그인 증거. 만료/권한/대표 선택을 DB에서 검증. 단순 토큰 갱신과 다른 기기의 로그인은 소유 증명으로 인정하지 않음.
- `member_account_merges`: 원 계정→대표 계정. 원 계정의 기존 JWT는 Data API 사전 검사·RLS·쓰기 트리거로 제한.
- `member_merge_row_audit`: 통합 전 행 스냅샷. 서비스 전용. 번호/스냅샷은 기존 개인정보 파기 시 함께 제거.
- `member_signup_benefit_claims`: 서버 비밀키로 HMAC한 번호별 혜택 발급 원장. 번호 원문으로 저장하지 않음.
- 주문/수거/판매/정산/포인트는 소유자만 이동하며 금액·계좌 스냅샷·수수료 정책을 변경하지 않는다. 관리자 행위자 이력도 보존한다.
- 동일 상품 장바구니·찜·재입고 알림 중복만 제거. 중복 쿠폰의 기존 사용 이력은 원 계정에 보존하며 추가 사용은 막는다. 이후 환불 복원은 대표 계정의 한 장으로 전달.
- 입금 대기 주문/유효한 카드 결제 세션이 있으면 통합 중단. 미인증 계정의 주문 화면은 차단되므로 입금 완료 또는 고객센터 취소로 해결한다. 결제창만 닫은 세션은 기존 24시간 만료 후 재시도. 자동 취소/환불/승인하지 않는다.
- 모바일 포함 Data API 전체는 `enforce_member_identity_request()`로 보호한다. RLS는 Realtime/직접 테이블 접근도 제한한다. 서비스/관리자 경로는 기존 인증에 따른다.

## 운영 전환 승인 후 순서

루트 `AGENTS.md`의 자동 ship hard-stop에 해당했던 새 환경 변수·인증 서비스 설정·회원 계정 통합은 2026-10-01 사용자가 운영 전환을 명시 승인했다. 아래는 실제 적용 순서 및 재현 절차다.

1. 최신 계정 집계와 양 repo 상태 확인. 타 세션 미추적 SQL을 포함하지 않는다.
2. 아래 4개 migration을 한 묶음으로 dry-run한 뒤 같은 해시의 파일만 적용:
   - `20261001054602_phone_member_identity.sql`
   - `20261001060422_phone_identity_enforcement.sql`
   - `20261001060424_member_selected_account_merge.sql`
   - `20261001060942_phone_verified_referral_rewards.sql`
3. Frontend Production에 `SUPABASE_SEND_SMS_HOOK_SECRET` 신규 등록. 표준 `v1,whsec_` 형식의 새 32바이트 난수 서명 키를 생성해 Supabase와 동일하게 설정하며 화면/로그/커밋에 기록하지 않는다. 기존 SOLAPI/Supabase 서비스 키는 재사용.
4. Supabase Phone provider 활성화, SMS 자동 확인 OFF, OTP 만료 300초. Send SMS Hook의 URI를 `https://subook.kr/api/auth/phone-sms-hook`으로 연결하고 동일한 서명 비밀키 사용. 이메일 자동 확인을 켜지 않는다.
5. 양 repo 검증·명시 파일 commit/push 후 루트 `npm run deploy:public`. Production `READY` 확인. 관리자 앱의 배포는 필요 없음.
6. 기존 PostgREST pre-request 설정 확인(2026-10-01 현재 없음). 다른 설정이 생겼다면 덮어쓰지 말고 합성 검토. `authenticator`의 `pgrst.db_pre_request=public.enforce_member_identity_request`를 설정하고 `NOTIFY pgrst, 'reload config'`.
7. 운영 검증할 휴대폰의 명시적인 테스트 발송 동의를 확보. 정책 행의 `phone_signup_enabled=true`, `merge_enabled=true`, `enabled=true`, `activated_at=now()`를 같은 트랜잭션으로 활성화. 실제 문자 수신·신규 가입·기존 로그인 게이트·대표 계정 통합을 확인한다. 실제 고객 계정은 테스트 목적으로 통합하지 않는다.
8. 번호 유일성, 쿠폰 양쪽 발급 시각/개수, 이전 계정 접근 차단 확인. 검증용 계정은 승인된 범위로 정리한다.

검토용 dry-run 명령(루트):

```powershell
node backend/scripts/apply-reviewed-migration.mjs 20261001054602_phone_member_identity.sql,20261001060422_phone_identity_enforcement.sql,20261001060424_member_selected_account_merge.sql,20261001060942_phone_verified_referral_rewards.sql dry-run
```

Supabase CLI dry-run은 적용 목록만 확인하며 SQL 실행 검증은 하지 않는다. SQL은 PGlite 테스트와 실제 운영 스키마의 롤백 트랜잭션으로 검증했다.

운영 전환에서 발견한 차이: `complete_member_auth_sms_hook()`은 void RPC라 PostgREST가 204/빈 본문을 반환한다. 발송 성공 후 JSON 파싱 실패로 인증이 취소되지 않도록 빈 응답을 허용하고 테스트에 204 응답을 사용한다. 첫 실제 발송에서 발견 후 플래그를 일시 해제해 수정 배포했고, 두 번째 발송/OTP 검증 성공 후 정상 운영 상태를 확인했다.

## 장애 시

### 기존 계정 안내 뒤 반복 SMS 방지 (2026-10-05)

`20261004161015_remember_verified_account_login.sql`: 중복 번호를 인증하고 기존 계정을 안내받아도 20분 증명이 만료되면 다시 SMS를 요구하던 문제를 수정했다. 소유 증명의 유효기간은 유지하고, `member_phone_proofs.login_hint_account_ids`에 실제 검증 당시 확인한 로그인 안내 대상만 보관한다. 다음 로그인은 계정 ID 기준으로 복원하므로 브라우저 저장소 삭제나 다른 기기에서도 동일하다.

- 만료 후에는 마스킹 이메일·실제 로그인 수단만 안내한다. `verified` 전환, 번호 귀속, 혜택 발급, 회원 데이터 접근, 통합 권한을 부여하거나 증명 만료를 연장하지 않는다.
- 안내할 계정이 지금도 같은 번호로 유효한지 다시 확인한다. 번호 소유자 변경·차단·탈퇴·개인정보 파기·통합된 원 계정은 후보에서 제외한다. 새로 인증에 성공했을 때만 이전 안내 대상을 교체한다.
- 배포 전 증명은 기존 기록을 수정하지 않고 인증 당시 이미 존재한 번호 소유자/전환 전 번호 기록과 대조하여 복원한다. 인증하지 않은 프로필 번호나 사용자 metadata로는 안내가 생기지 않는다.
- 저장 컬럼은 기존 비공개 증명 테이블의 RLS·권한·파기 경로를 사용하며, 내부 조회 함수/트리거는 일반 사용자가 실행할 수 없다.
- 화면은 “이전에 휴대폰 인증으로 확인한 계정이에요. 문자 인증 없이 아래 방법으로 로그인해 주세요.”를 표시한다. 기존 로그인 버튼과 “다른 번호로 인증하기”를 유지한다.

검증: 관련 DB 테스트 44개·frontend 282개·lint/public build 통과. 실제 운영 스키마에서도 임시 계정만 사용해 구형/새 인증 기록·만료·Data API 접근 차단·권한을 검증하고 전체 트랜잭션을 롤백했다. PC/390px 브라우저의 모의 세션으로 재로그인·새로고침 시 SMS 폼 생략, 다른 번호 입력, 카카오 로그인 이동, 미인증/최초 인증 분기를 확인했다. 실제 문자 발송·고객 계정 통합·OAuth 로그인 완료는 실행하지 않았다.

공식 근거: [DB 함수 권한](https://supabase.com/docs/guides/database/functions), [RLS](https://supabase.com/docs/guides/database/postgres/row-level-security), [운영 스키마 롤백 검증에 사용한 Query API](https://supabase.com/docs/reference/api/v1-run-a-query).

### 번호 인증 후 기존 계정 힌트 (2026-10-01)

`20261001110924_verified_phone_account_hints.sql`: 기존 계정 안내가 모호하다는 사용자 피드백으로 이메일 일부와 로그인 수단을 반환한다. `get_my_member_identity()`에서 현재 사용자의 유효한 번호 증명·중복 상태를 확인한 경우에만 `existing_accounts`를 포함하며, 가입 전에는 `verify_signup_phone_challenge()`의 비밀값·OTP 성공 응답에만 포함한다.

비공개 `_member_existing_phone_accounts`는 인증된 번호 소유자가 있으면 그 계정만 선택한다. 없으면 현재 유효한 기존 번호 기록을 가진 계정을 최대 5개 반환한다. 본인·삭제·탈퇴·차단·통합 원 계정과 다른 인증 번호가 있는 과거 기록은 제외한다. 전체 이메일·사용자 ID·전화번호·주문/포인트·관리자 여부를 반환하지 않는다. 내부 임시 이메일은 숨긴다. 실제 `auth.identities`와 비밀번호 유무로 로그인 방법을 결정하며, 최초 provider metadata를 추측에 쓰지 않는다. 기존 grants/RLS를 약화하지 않으며 회원/번호/통합 이력은 변경하지 않는다.

검증: 관련 DB 47개·frontend 273개·lint/public build 통과. 운영 스키마에서 임시 Auth/identity/OTP 데이터를 만들고 인증 전/후·만료·틀린 코드·회원가입 증명·비공개 권한을 확인한 뒤 트랜잭션 전체 롤백했다. 실제 회원 계정은 테스트에 사용하지 않았다.

운영 적용 완료: Backend `1ab2cd9`, Frontend `e15136f`, production `dpl_2CDrhxVFSx8xZQ2eszj7ewmCoa9u` READY / production. 해당 migration만 dry-run 후 적용했으며 설치된 함수의 권한·인증 조건을 다시 롤백 검증했다. 배포 번들에서도 PC/390/320px·단일/복수 계정·이메일 안내 보존·소셜 로그인 이동·비밀번호 찾기·로그아웃 실패 및 기존 가입 분기를 모의 API로 확인했다. 실제 OAuth 제공자 로그인 완료는 미검증이다.

### 2026-10-01 Google 로그인 후 번호 인증 → 통합 불가 오류

운영 Postgres 로그의 10:35:48 UTC 오류와 직전 번호 증명을 대조했다. 현재 계정은 관리자 권한을 함께 가진 기존 회원이었다. `_claim_member_phone`은 생성 시각만으로 `merge_required`를 반환했지만, `start_member_account_merge`는 관리자 보호 조건으로 현재 계정을 후보에서 제외해 “통합할 수 없는 계정입니다.”를 반환했다.

`20261001104338_align_phone_merge_eligibility.sql`에서 인증 응답·상태 재조회·통합 시작에 같은 비공개 후보 조회를 적용한다. 현재 계정과 다른 기존 계정이 실제 후보이고, 인증된 번호 소유자도 후보에 포함될 때만 통합을 안내한다. 관리자 겸용 계정·회원 프로필 없는 과거 OAuth·신규 번호 소유자 등 완료할 수 없는 경우는 `existing_account`로 기존 로그인을 안내한다. 신규 가입 금지 우회, 관리자 권한, 번호 소유권 및 실제 자산 이관 함수는 그대로 유지한다.

Frontend는 저장된 통합 요청 없이 `/auth/merge`에 들어올 때 최신 상태를 확인한다. 기존 계정 안내·증명 만료는 번호 확인 화면으로, 이미 인증된 계정은 마이페이지로 이동한다. 기존 정상 통합 요청의 재로그인 증명은 유지한다.

검증: 운영 오류 조건을 PGlite에서 재현한 뒤 보호 계정/누락 프로필/신규 계정/일반 통합/인증 만료/함수 권한을 회귀 검증했다. 관련 DB 테스트 40개, frontend 273개, lint/build 및 Google 번호 인증·오류 화면 복구 모의 브라우저 검증 통과. 운영 스키마에서도 임시 계정 트랜잭션으로 동일 조건을 확인하고 전체 롤백했다. 실제 고객 계정·번호·관리자 권한은 변경하지 않았다.

새 통합을 우선 `merge_enabled=false`로 중단. 강제 인증 장애는 `enabled=false`로 게이트를 해제한다. 이미 휴대폰으로 가입한 회원을 위해 Phone provider/로그인과 최신 frontend는 유지한다. 운영 전환 후 원래 frontend로 단독 롤백하지 않는다.

실제 통합 이력이 생긴 뒤에는 SQL을 역실행하지 않는다. 원 계정 재개/소유자 복원은 request별 스냅샷과 이후 주문·환불을 대조한 뒤 운영자 확인을 거친다. 자동 복원/쿠폰 재발급 금지. 원 계정 파기 전 보관 기간은 30일이다.

## 검증 근거

- PGlite: OTP 실패 횟수, 직접 변조, 번호 중복, hook 예약/멱등, 재로그인 소유 증명, 타인 정보 차단, 실패 시 전체 롤백, 자산 보존, 쿠폰 동시 발급/만료, 환불 복원, 개인정보 파기.
- API 모의 테스트: 표준 webhook 원문 서명/시간 검증, 무서명 발송 차단, 중복 발송 차단, 실패 응답, JWT/서버 인증 번호만 Auth 연결.
- 브라우저 모의 E2E: 신규 휴대폰 OTP→약관(비밀번호 없음), 오입력, 기존 회원 강제 인증→통합, 기존 이메일 미인증 계정의 휴대폰 전환, desktop/mobile overflow 및 런타임 오류 없음.
- 운영 E2E: 사용자에게 동의받은 번호의 SMS 수신→OTP 확인→기존 계정 통합 후보 화면. 기존 계정의 상세 자산은 로그인 전 비공개, 통합 버튼 비활성 확인. 고객 계정 통합은 실행하지 않음. 테스트 계정/미제출 통합 요청 정리 완료.
- 최종 검증: frontend 271개, backend 18개, lint/public/admin build 통과. 운영 발송 서명 검증/204 완료 응답 및 신규 가입 페이지 확인.
- 공식 근거: [Phone Auth](https://supabase.com/docs/guides/auth/phone-login), [Send SMS Hook](https://supabase.com/docs/guides/auth/auth-hooks/send-sms-hook), [Data API 보안](https://supabase.com/docs/guides/api/securing-your-api), [JWT 인증 증거](https://supabase.com/docs/guides/auth/jwt-fields), [전화번호 확인](https://supabase.com/docs/reference/javascript/auth-admin-updateuserbyid), [표준 webhook](https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md), [Vercel Web Request](https://vercel.com/docs/functions/runtimes/node-js).
