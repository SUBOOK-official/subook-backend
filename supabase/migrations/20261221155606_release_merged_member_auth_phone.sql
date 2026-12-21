-- 계정 통합 뒤 "휴대폰 로그인 연결"이 끝나지 않던 문제 (2026-12-18 운영 발생).
--
-- 통합할 원 계정이 Auth(auth.users.phone)에 같은 번호를 쥐고 있으면, 대표 계정에 그 번호를 연결하는
-- Auth 관리 API 호출이 users_phone_key 중복으로 500이 된다. 기존 API는 원 계정 번호를 빈 문자열로
-- 보내 비우려 했지만 Auth는 빈 번호를 "변경 없음"으로 처리한다(200을 돌려주고 번호는 그대로).
-- 그래서 DB 통합은 끝났는데 화면은 오류에 머물렀고, 회원은 통합 화면에서 로그인을 되풀이했다.
--
-- 이 함수는 대표 계정으로 통합이 끝난 원 계정이 Auth에 쥔 그 번호만 비운다.
--   - 통합 기록(member_account_merges: 원 계정 → 대표 계정)이 있는 계정만 대상이다.
--   - 대표 계정이 인증한 번호와 같은 번호만 비운다. 다른 번호·다른 회원은 건드리지 않는다.
--   - 회원 자산·프로필·번호 인증 기록(member_phone_identities)은 바꾸지 않는다.
--   - 여러 번 불러도 결과가 같다(재시도 가능).
--
-- 롤백: drop function public.release_merged_member_auth_phone(uuid);
--       (비운 번호는 원 계정이 이미 통합되어 쓰지 않는 값이며, 되돌릴 필요가 없다.)
begin;

create function public.release_merged_member_auth_phone(p_user_id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare v_phone text; v_released integer;
begin
  select phone into v_phone from public.member_phone_identities where user_id=p_user_id;
  if v_phone is null or exists(select 1 from public.member_account_merges where source_user_id=p_user_id) then
    raise exception '휴대폰 인증이 필요합니다.';
  end if;
  update auth.users u set phone=null,phone_confirmed_at=null
  where u.id<>p_user_id and public.normalize_member_phone(u.phone)=v_phone
    and exists(select 1 from public.member_account_merges g where g.source_user_id=u.id and g.target_user_id=p_user_id);
  get diagnostics v_released=row_count;
  return jsonb_build_object('released',v_released);
end;
$$;

-- 새 함수는 public·anon·authenticated 모두 막고 서버(service_role)만 부른다.
revoke all on function public.release_merged_member_auth_phone(uuid) from public,anon,authenticated;
grant execute on function public.release_merged_member_auth_phone(uuid) to service_role;

select pg_notify('pgrst','reload schema');
commit;
