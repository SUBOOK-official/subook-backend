-- 이메일 가입 순서를 휴대폰 번호 → 이메일로 바꾼다 (2026-12-29).
--
-- 까닭: 가입 화면이 이메일을 먼저 적게 하고 휴대폰 인증을 시킨 뒤 다시 이메일 인증으로 돌려보냈다.
--   인증 기록이 이메일에 묶여 있어 이메일 없이는 문자를 보낼 수 없었기 때문이다.
--
-- 하는 일: 이메일 없이 만든 휴대폰 인증을 받는다. 계정이 생기는 순간 그 계정의 이메일로 묶인다.
--   · 인증을 쓰려면 지금처럼 브라우저만 가진 비밀값(64자)이 맞아야 하고, 한 번만, 20분 안에만 쓸 수 있다.
--   · 이메일을 함께 보낸 인증(이전 화면)은 지금처럼 그 이메일로만 쓸 수 있다.
--   · 발송 한도, 번호 중복 확인, 소셜 가입 규칙은 그대로다.
-- 롤백: reserve·claim 함수는 20261001080300·20261001091226, before_member_user_created는 20261117180240 정의로 복원.
begin;

alter table public.member_signup_phone_challenges alter column email drop not null;

create or replace function public.reserve_signup_phone_challenge(p_id uuid,p_email text,p_phone text,p_secret_hash text,p_code_hash text,p_ip_hash text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare v_phone text:=public.normalize_member_phone(p_phone); v_result jsonb;
begin
  if (p_email is not null and (length(p_email)>254 or p_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'))
    or p_secret_hash !~ '^[a-f0-9]{64}$' or p_code_hash !~ '^[a-f0-9]{64}$' or p_ip_hash !~ '^[a-f0-9]{64}$' then
    raise exception '입력 정보를 확인해 주세요.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('signup-ip:'||p_ip_hash,0));
  if (select count(*) from public.member_signup_phone_challenges where ip_hash=p_ip_hash and created_at>now()-interval '1 day')>=20 then
    return jsonb_build_object('success',false,'error','인증 요청 한도를 초과했습니다. 잠시 후 다시 시도해 주세요.');
  end if;
  v_result:=public.reserve_member_auth_sms(v_phone);
  if not coalesce((v_result->>'success')::boolean,false) then return v_result; end if;
  insert into public.member_signup_phone_challenges(id,email,phone,secret_hash,code_hash,ip_hash)
    values(p_id,lower(btrim(p_email)),v_phone,p_secret_hash,p_code_hash,p_ip_hash);
  return jsonb_build_object('success',true);
end;
$$;
revoke all on function public.reserve_signup_phone_challenge(uuid,text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.reserve_signup_phone_challenge(uuid,text,text,text,text,text) to service_role;

create or replace function public.before_member_user_created(event jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare v_email text:=lower(btrim(event->'user'->>'email')); v_provider text:=event->'user'->'app_metadata'->>'provider';
  v_id text:=event->'user'->'user_metadata'->>'signup_phone_id'; v_secret text:=event->'user'->'user_metadata'->>'signup_phone_secret';
begin
  if v_email is null or v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
    return jsonb_build_object('error',jsonb_build_object('http_code',400,'message','이메일이 있는 계정으로 가입해 주세요.'));
  end if;
  if v_provider in ('kakao','google','apple') then return '{}'::jsonb; end if;
  if v_provider<>'email' or v_id is null or v_id !~ '^[a-f0-9-]{36}$' or v_secret is null or length(v_secret)<>64 then
    return jsonb_build_object('error',jsonb_build_object('http_code',400,'message','회원가입 화면에서 휴대폰 인증을 먼저 완료해 주세요.'));
  end if;
  if not exists(select 1 from public.member_signup_phone_challenges where id=v_id::uuid and (email is null or email=v_email)
    and secret_hash=encode(extensions.digest(v_secret,'sha256'),'hex') and verified_at is not null and expires_at>now() and claimed_at is null) then
    return jsonb_build_object('error',jsonb_build_object('http_code',400,'message','휴대폰 인증이 만료됐습니다. 다시 인증해 주세요.'));
  end if;
  if exists(select 1 from public.member_signup_phone_challenges c where c.id=v_id::uuid and public._member_phone_conflicts(null,c.phone)) then
    return jsonb_build_object('error',jsonb_build_object('http_code',400,'message','이 전화번호로 가입된 계정이 있습니다. 기존 계정으로 로그인해 주세요.'));
  end if;
  return '{}'::jsonb;
end;
$$;
revoke all on function public.before_member_user_created(jsonb) from public,anon,authenticated;
grant execute on function public.before_member_user_created(jsonb) to supabase_auth_admin;

create or replace function public.claim_signup_phone_challenge() returns trigger
language plpgsql security definer set search_path='' as $$
declare v_id text:=new.raw_user_meta_data->>'signup_phone_id'; v_secret text:=new.raw_user_meta_data->>'signup_phone_secret'; v_phone text;
begin
  if v_id is null or v_id !~ '^[a-f0-9-]{36}$' or v_secret is null then return new; end if;
  update public.member_signup_phone_challenges set email=lower(new.email),claimed_user_id=new.id,claimed_at=now()
    where id=v_id::uuid and (email is null or email=lower(new.email)) and secret_hash=encode(extensions.digest(v_secret,'sha256'),'hex')
      and verified_at is not null and expires_at>now() and claimed_at is null returning phone into v_phone;
  if v_phone is null then raise exception '휴대폰 인증을 다시 진행해 주세요.'; end if;
  if public._claim_member_phone(new.id,v_phone)->>'status'<>'verified' then
    raise exception '이 전화번호로 가입된 계정이 있습니다. 기존 계정으로 로그인해 주세요.';
  end if;
  return new;
end;
$$;
revoke all on function public.claim_signup_phone_challenge() from public,anon,authenticated;

select pg_notify('pgrst','reload schema');
commit;
