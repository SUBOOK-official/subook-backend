-- 일성월심 앱 이용 안내 알림톡: 앱이 스토어에 나올 때까지 모아 두고, 켜면 기다리던 주문에 한꺼번에 보낸다.
--   · 기본은 꺼짐(사용자 결정 2026-12-29 "앱 나오면 보내기"). 앱 등록(발급)·환불 처리는 이 스위치와 상관없이 그대로 돈다.
--   · 꺼져 있는 동안 안내를 못 보낸 것은 "남은 일"로 치지 않는다 → 대기열이 실패로 쌓이거나 슬랙 경고가 나지 않는다.
--   · 슬랙 경고는 앱 등록이 막힌 것과 안내 알림톡만 못 나간 것을 구분해서 쓴다.
-- 되돌리기: 20261118121612·20261227101500의 함수 정의를 다시 만들고 guide_send_enabled 칸은 두면 된다.

alter table public.ilseong_app_settings
  add column if not exists guide_send_enabled boolean not null default false;

comment on column public.ilseong_app_settings.guide_send_enabled is
  '앱 이용 안내 알림톡을 보내는지. false면 모아 두고, ilseong_app_set_guide_sending(true)로 켜면 기다리던 주문에 나간다.';

create or replace function public.ilseong_app_get_settings()
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $function$
  select jsonb_build_object(
    'sales_enabled', s.sales_enabled,
    'refund_policy', s.refund_policy,
    'app_download_url', s.app_download_url,
    'guide_send_enabled', s.guide_send_enabled,
    'updated_at', s.updated_at
  )
  from public.ilseong_app_settings s where s.id = 1;
$function$;

create or replace function public._ilseong_app_order_outstanding(p_order_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select exists (
    select 1 from public.order_app_codes c
    where c.order_id = p_order_id
      and (
        (c.status = 'pending' and c.revoke_requested_at is null)
        or (c.revoke_requested_at is not null and c.revoke_processed_at is null)
        or (c.code is not null and c.status in ('issued', 'redeemed')
            and c.notified_at is null and c.revoke_requested_at is null
            and exists (select 1 from public.ilseong_app_settings s where s.id = 1 and s.guide_send_enabled))
      )
  );
$function$;

-- 안내를 아직 못 받은 주문(앱 등록은 끝났고 환불로 끝나지 않은 것)
create or replace function public._ilseong_app_guide_waiting_orders()
returns setof bigint
language sql
stable
security definer
set search_path to 'public'
as $function$
  select distinct c.order_id
  from public.order_app_codes c
  where c.code is not null
    and c.status in ('issued', 'redeemed')
    and c.notified_at is null
    and c.revoke_requested_at is null;
$function$;

create or replace function public.ilseong_app_set_guide_sending(p_enabled boolean, p_actor uuid default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_order_id bigint;
  v_queued integer := 0;
begin
  if p_enabled is null then
    raise exception '켤지 끌지 정해 주세요.';
  end if;

  update public.ilseong_app_settings
  set guide_send_enabled = p_enabled, updated_at = now(), updated_by = p_actor
  where id = 1;

  if p_enabled then
    for v_order_id in select w from public._ilseong_app_guide_waiting_orders() as w order by w loop
      perform public.ilseong_app_retry_order(v_order_id);
      v_queued := v_queued + 1;
    end loop;
  end if;

  return jsonb_build_object('settings', public.ilseong_app_get_settings(), 'queued', v_queued);
end;
$function$;

create or replace function public.ilseong_app_admin_overview()
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $function$
  select jsonb_build_object(
    'settings', public.ilseong_app_get_settings(),
    'test_buyer_email', (select m.email from public.ilseong_app_settings s
      join public.member_profiles m on m.user_id = s.test_buyer_id where s.id = 1),
    'counts', jsonb_build_object(
      'pending', (select count(*) from public.ilseong_app_jobs where status = 'pending'),
      'failed', (select count(*) from public.ilseong_app_jobs where status = 'failed'),
      'guides_waiting', (select count(*) from public._ilseong_app_guide_waiting_orders()),
      'lines_pending', (select count(*) from public.order_app_codes where status = 'pending' and revoke_requested_at is null),
      'lines_issued', (select count(*) from public.order_app_codes where status = 'issued'),
      'lines_redeemed', (select count(*) from public.order_app_codes where status = 'redeemed'),
      'lines_revoked', (select count(*) from public.order_app_codes where status = 'revoked')
    ),
    'jobs', coalesce((
      select jsonb_agg(x order by x->>'status' desc, (x->>'next_attempt_at'))
      from (
        select jsonb_build_object(
          'id', j.id, 'order_id', j.order_id, 'order_number', o.order_number, 'status', j.status,
          'attempts', j.attempts, 'next_attempt_at', j.next_attempt_at, 'last_error', j.last_error,
          'updated_at', j.updated_at
        ) as x
        from public.ilseong_app_jobs j
        join public.orders o on o.id = j.order_id
        where j.status in ('pending', 'failed')
        order by j.updated_at desc
        limit 50
      ) t
    ), '[]'::jsonb),
    'products', coalesce((
      select jsonb_agg(jsonb_build_object(
        'product_id', p.id, 'title', p.title, 'option', p.option, 'status', p.status,
        'is_listed', p.is_listed, 'app_product_code', ap.app_product_code,
        'sale_opens_at', ap.sale_opens_at
      ) order by p.id)
      from public.ilseong_app_products ap
      join public.products p on p.id = ap.product_id
    ), '[]'::jsonb)
  );
$function$;

create or replace function public.ilseong_app_finish_job(p_job_id bigint, p_error text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_job public.ilseong_app_jobs%rowtype;
  v_order_number text;
  v_delay interval;
  v_guide_only boolean;
  c_max_attempts constant integer := 12;
begin
  select * into v_job from public.ilseong_app_jobs where id = p_job_id for update;
  if not found then
    return null;
  end if;

  if p_error is null then
    if public._ilseong_app_order_outstanding(v_job.order_id) then
      -- 처리 중 새 일이 생겼다(예: 환불). 곧 다시 처리한다.
      if v_job.attempts >= c_max_attempts then
        p_error := '처리 후에도 남은 작업이 계속 있습니다.';
      else
        update public.ilseong_app_jobs
        set next_attempt_at = now(), locked_until = null, last_error = null, updated_at = now()
        where id = p_job_id
        returning * into v_job;
        return jsonb_build_object('id', v_job.id, 'status', v_job.status, 'again', true);
      end if;
    else
      update public.ilseong_app_jobs
      set status = 'done', done_at = now(), locked_until = null, last_error = null, updated_at = now()
      where id = p_job_id
      returning * into v_job;
      return jsonb_build_object('id', v_job.id, 'status', v_job.status);
    end if;
  end if;

  -- 안내 알림톡은 등록·환불 처리가 다 끝난 뒤에 보내므로, 여기서 난 오류면 앱 등록은 끝난 것이다
  v_guide_only := p_error like '알림톡 발송 실패%';

  if v_job.attempts >= c_max_attempts then
    update public.ilseong_app_jobs
    set status = 'failed', locked_until = null, last_error = left(p_error, 1000), updated_at = now()
    where id = p_job_id
    returning * into v_job;

    select order_number into v_order_number from public.orders where id = v_job.order_id;
    perform public.notify_ops_slack(format(
      ':rotating_light: 일성월심 %s %s회 실패 — 주문 %s%s오류: %s%s어드민 > 일성월심 앱에서 다시 시도해 주세요.',
      case when v_guide_only then '앱 이용 안내 알림톡(앱 등록은 끝났어요)' else '앱 등록' end,
      v_job.attempts, coalesce(v_order_number, v_job.order_id::text), E'\n', left(p_error, 300), E'\n'));
  else
    v_delay := make_interval(mins => least(360, power(2, greatest(v_job.attempts, 1) - 1)::integer));
    update public.ilseong_app_jobs
    set next_attempt_at = now() + v_delay, locked_until = null, last_error = left(p_error, 1000), updated_at = now()
    where id = p_job_id
    returning * into v_job;

    -- 12회(약 20시간)를 다 쓰기 전에 먼저 알린다: 다시 해도 같은 오류면 첫 실패에, 그 밖에는 네 번째 실패(약 7분)에 한 번
    if v_job.attempts = 4 or (v_job.attempts = 1 and p_error like '[확인 필요]%') then
      select order_number into v_order_number from public.orders where id = v_job.order_id;
      perform public.notify_ops_slack(format(
        ':warning: 일성월심 %s — 주문 %s%s오류: %s%s자동으로 계속 다시 시도합니다.',
        case when v_guide_only then '앱 이용 안내 알림톡이 나가지 않고 있어요(앱 등록은 끝났어요)' else '앱 등록이 늦어지고 있어요' end,
        coalesce(v_order_number, v_job.order_id::text), E'\n', left(p_error, 300), E'\n'));
    end if;
  end if;

  return jsonb_build_object('id', v_job.id, 'status', v_job.status, 'next_attempt_at', v_job.next_attempt_at,
    'attempts', v_job.attempts);
end;
$function$;

-- 새 함수는 서버(service_role)만 부른다
revoke all on function public._ilseong_app_guide_waiting_orders() from public, anon, authenticated;
revoke all on function public.ilseong_app_set_guide_sending(boolean, uuid) from public, anon, authenticated;
grant execute on function public._ilseong_app_guide_waiting_orders() to service_role;
grant execute on function public.ilseong_app_set_guide_sending(boolean, uuid) to service_role;
