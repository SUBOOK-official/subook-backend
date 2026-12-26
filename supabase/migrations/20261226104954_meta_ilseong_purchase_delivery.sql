-- 일성월심 주문의 결제 완료 Purchase를 일성월심 Meta 데이터 세트로도 보낸다 (2026-12-26)
--
-- 배경: 일성월심 광고는 새 광고 계정·새 데이터 세트(일성월심_웹 1648318823270330,
--       비즈니스 2074206039938552)로 집행한다. 구매는 브라우저가 아니라 서버가 실제 결제
--       확인 뒤에 보내므로(20260910191535), 새 데이터 세트도 서버 전송이 있어야 구매가 잡힌다.
--       일성월심 광고의 구매 수에 중고 교재 주문이 섞이지 않도록 일성월심 상품(앱 패키지로
--       지정된 상품, ilseong_app_products)이 들어 있는 주문만 보낸다.
--
-- 변경: 기존 전송(수북 데이터 세트)의 함수·표·크론은 손대지 않는다.
--   1) meta_ilseong_purchase_outbox — 일성월심 데이터 세트용 전송 큐
--   2) 기존 큐(meta_purchase_outbox)에 주문이 적재될 때, 일성월심 상품이 들어 있으면
--      같은 event_id·발생 시각·payload를 새 큐에 복사하는 트리거. 실패해도 기존 적재는 그대로다.
--   3) meta_ilseong_purchase_sweep — 새 큐를 1분마다 전송(pg_cron subook-meta-ilseong-purchase-sweep)
--      스위치는 기존 meta_tracking_config.enabled를 같이 쓴다. 토큰은 Vault
--      meta_ilseong_capi_access_token. 토큰을 넣기 전에는 적재만 하고 보내지 않는다
--      (결제 뒤 36시간 안에 토큰이 들어오면 원래 결제 시각으로 보낸다).
--   기존 주문 소급 전송 없음. 주문·결제·정산 테이블은 변경하지 않는다.
--   https://developers.facebook.com/documentation/ads-commerce/conversions-api/using-the-api
--
-- 롤백: select cron.unschedule('subook-meta-ilseong-purchase-sweep');
--       drop trigger trg_meta_purchase_outbox_ilseong_copy on public.meta_purchase_outbox;
--       drop function public.meta_ilseong_copy_purchase(), public.meta_ilseong_purchase_sweep(),
--         public.meta_ilseong_purchase_http(jsonb,text);
--       drop table public.meta_ilseong_purchase_outbox;
begin;

create table public.meta_ilseong_purchase_outbox (
  order_id bigint primary key references public.orders(id) on delete cascade,
  event_id text not null unique,
  event_time timestamptz not null,
  payload jsonb,
  status text not null default 'pending' check (status in ('pending','confirmed','failed')),
  attempts integer not null default 0,
  last_http_status integer,
  last_error text,
  next_attempt_at timestamptz not null default clock_timestamp(),
  sent_at timestamptz,
  confirmed_at timestamptz,
  created_at timestamptz not null default clock_timestamp()
);
create index meta_ilseong_purchase_outbox_due on public.meta_ilseong_purchase_outbox(next_attempt_at)
  where status='pending';

alter table public.meta_ilseong_purchase_outbox enable row level security;
revoke all on public.meta_ilseong_purchase_outbox from public, anon, authenticated;
grant all on public.meta_ilseong_purchase_outbox to service_role;

comment on table public.meta_ilseong_purchase_outbox is
  '일성월심 Meta 데이터 세트(1648318823270330)용 결제 완료 Purchase 전송 큐. 일성월심 상품이 든 주문만, 기존 큐와 같은 event_id·payload.';

-- 기존 큐에 적재되는 순간 복사한다. payload는 전송 성공 직후 지워지므로 이때만 얻을 수 있다.
create function public.meta_ilseong_copy_purchase()
returns trigger language plpgsql security definer set search_path = '' as $function$
begin
  if new.payload is null then return new; end if;
  if not exists (
    select 1 from public.order_items oi
    left join public.books b on b.id = oi.book_id
    join public.ilseong_app_products ap on ap.product_id = coalesce(oi.product_id, b.product_id)
    where oi.order_id = new.order_id
  ) then
    return new;
  end if;
  insert into public.meta_ilseong_purchase_outbox(order_id, event_id, event_time, payload)
  values (new.order_id, new.event_id, new.event_time, new.payload)
  on conflict (order_id) do nothing;
  return new;
exception when others then
  -- 복사 실패가 기존 수북 데이터 세트 적재나 결제 트랜잭션을 막으면 안 된다.
  return new;
end;
$function$;
revoke all on function public.meta_ilseong_copy_purchase() from public, anon, authenticated, service_role;
create trigger trg_meta_purchase_outbox_ilseong_copy
  after insert on public.meta_purchase_outbox for each row
  execute function public.meta_ilseong_copy_purchase();

create function public.meta_ilseong_purchase_http(p_payload jsonb, p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  r record;
  v_body jsonb;
begin
  -- 동기 HTTP는 결제 트랜잭션에서 호출하지 않고, 별도 크론에서만 실행한다.
  perform set_config('http.curlopt_connecttimeout_ms','2000',true);
  perform set_config('http.curlopt_timeout_ms','10000',true);
  select * into r from extensions.http(row(
    'POST','https://graph.facebook.com/v26.0/1648318823270330/events',
    array[row('Authorization','Bearer '||p_token)::extensions.http_header],
    'application/json',jsonb_build_object('data',jsonb_build_array(p_payload))::text
  )::extensions.http_request);
  begin v_body:=r.content::jsonb; exception when others then v_body:='{}'::jsonb; end;
  return jsonb_build_object('http_status',r.status,'events_received',v_body->'events_received',
    'error_code',v_body#>'{error,code}','transient',
    r.status=429 or r.status>=500 or coalesce(v_body#>>'{error,is_transient}','false')='true');
exception when others then
  -- 원문 오류/응답/Authorization은 기록하거나 반환하지 않는다.
  return '{"http_status":null,"transient":true}'::jsonb;
end;
$function$;
revoke all on function public.meta_ilseong_purchase_http(jsonb,text) from public, anon, authenticated, service_role;

create function public.meta_ilseong_purchase_sweep()
returns void language plpgsql security definer set search_path = '' as $function$
declare
  v_token text;
  r record;
  v_result jsonb;
  v_retry boolean;
  v_error text;
begin
  if not pg_try_advisory_xact_lock(hashtextextended('subook-meta-ilseong-purchase-sweep',0)) then return; end if;

  update public.meta_ilseong_purchase_outbox set status='failed',last_error='retry_window_exhausted'
    where status='pending' and (attempts>=12 or event_time<clock_timestamp()-interval '36 hours');
  -- 개인정보와 해시도 무기한 보관하지 않는다. 성공 payload는 아래에서 즉시 제거한다.
  update public.meta_ilseong_purchase_outbox set payload=null
    where payload is not null and created_at<clock_timestamp()-interval '7 days';
  delete from public.meta_ilseong_purchase_outbox where created_at<clock_timestamp()-interval '90 days';

  if not coalesce((select enabled from public.meta_tracking_config where singleton),false) then return; end if;
  select decrypted_secret into v_token from vault.decrypted_secrets
    where name='meta_ilseong_capi_access_token' limit 1;
  if nullif(btrim(v_token),'') is null then return; end if;
  for r in select * from public.meta_ilseong_purchase_outbox
    where status='pending' and next_attempt_at<=clock_timestamp() and payload is not null
    order by next_attempt_at limit 5 for update skip locked
  loop
    begin
      v_result:=public.meta_ilseong_purchase_http(r.payload,v_token);
      if v_result->>'http_status'='200' and v_result->>'events_received'='1' then
        update public.meta_ilseong_purchase_outbox set status='confirmed',attempts=attempts+1,
          sent_at=clock_timestamp(),confirmed_at=clock_timestamp(),last_http_status=200,
          last_error=null,payload=null where order_id=r.order_id;
      else
        v_retry:=coalesce(v_result->>'transient','false')='true';
        v_error:='http_'||coalesce(v_result->>'http_status','timeout')||'_graph_'||coalesce(v_result->>'error_code','unknown');
        update public.meta_ilseong_purchase_outbox set status=case when v_retry then 'pending' else 'failed' end,
          attempts=attempts+1,sent_at=clock_timestamp(),last_http_status=(v_result->>'http_status')::integer,
          last_error=v_error,next_attempt_at=clock_timestamp()+make_interval(mins=>least(60,power(2,least(r.attempts+1,6))::integer))
          where order_id=r.order_id;
      end if;
    exception when others then
      update public.meta_ilseong_purchase_outbox set attempts=attempts+1,last_error='transport_failed',
        next_attempt_at=clock_timestamp()+interval '5 minutes' where order_id=r.order_id;
    end;
  end loop;
end;
$function$;
revoke all on function public.meta_ilseong_purchase_sweep() from public, anon, authenticated;
grant execute on function public.meta_ilseong_purchase_sweep() to service_role;
select cron.schedule('subook-meta-ilseong-purchase-sweep','* * * * *','select public.meta_ilseong_purchase_sweep();');

commit;
