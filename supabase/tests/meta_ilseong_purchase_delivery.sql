-- 반드시 BEGIN/ROLLBACK 안에서 실행. HTTP 전송 함수는 아래 테스트 대역으로 교체한다.
-- 테스트의 주문·입금·앱 패키지 지정·토큰은 모두 롤백하며 실제 구매 이벤트를 만들지 않는다.
-- 전일 상품 2370이 있는 DB가 필요하다(20260910191535 테스트와 같은 조건).
create or replace function public.meta_ilseong_purchase_http(p_payload jsonb,p_token text)
returns jsonb language plpgsql security definer set search_path='' as $mock$
begin
  perform set_config('subook.meta_ilseong_test_last_event_id',p_payload->>'event_id',true);
  return current_setting('subook.meta_ilseong_test_http_result',true)::jsonb;
end;
$mock$;
do $test$
declare
  v_plain bigint;
  v_ilseong bigint;
  v_book bigint;
  v_number text := 'META-ILS-TEST-'||upper(substr(md5(gen_random_uuid()::text),1,16));
  v_main record;
  v_copy record;
begin
  if has_table_privilege('anon','public.meta_ilseong_purchase_outbox','SELECT')
     or has_table_privilege('authenticated','public.meta_ilseong_purchase_outbox','SELECT')
     or has_function_privilege('anon','public.meta_ilseong_purchase_http(jsonb,text)','EXECUTE')
     or has_function_privilege('authenticated','public.meta_ilseong_purchase_http(jsonb,text)','EXECUTE')
     or has_function_privilege('anon','public.meta_ilseong_purchase_sweep()','EXECUTE')
     or has_function_privilege('authenticated','public.meta_ilseong_purchase_sweep()','EXECUTE')
     or has_function_privilege('anon','public.meta_ilseong_copy_purchase()','EXECUTE')
     or has_function_privilege('authenticated','public.meta_ilseong_copy_purchase()','EXECUTE') then
    raise exception 'Ilseong Meta data or token permissions too broad';
  end if;
  if not (select relrowsecurity from pg_class where oid='public.meta_ilseong_purchase_outbox'::regclass) then
    raise exception 'Ilseong Meta RLS missing';
  end if;

  perform set_config('request.jwt.claim.sub','',true);
  perform set_config('request.jwt.claims','{"role":"anon"}',true);
  perform set_config('request.headers','{"origin":"https://subook.kr","user-agent":"Subook SQL rollback test","x-forwarded-for":"192.0.2.10"}',true);
  select id into v_book from public.books where product_id=2370 order by id limit 1;
  if v_book is null then raise exception 'Test requires existing catalog product 2370'; end if;

  -- 일성월심 상품이 없는 주문: 기존 큐에만 적재된다.
  insert into public.orders(order_number,status,payment_status,payment_method,
    shipping_recipient_name,shipping_recipient_phone,shipping_postal_code,shipping_address_line1,
    total_amount,subtotal,item_count,guest_terms_agreed_at,created_at)
  values(v_number||'-PLAIN','pending','pending','bank_transfer','검증전용','010-0000-0000','00000','롤백 테스트',
    59000,59000,1,clock_timestamp(),clock_timestamp()) returning id into v_plain;
  insert into public.order_items(order_id,book_id,product_id,title,quantity,unit_price,total_price)
    values(v_plain,v_book,2370,'검증전용',1,59000,59000);
  if public.attach_meta_checkout_context(v_number||'-PLAIN','01000000000','fb.1.1789000000000.123',null)->>'recorded'<>'true' then
    raise exception 'Context rejected';
  end if;
  update public.orders set payment_status='paid' where id=v_plain;
  if not exists(select 1 from public.meta_purchase_outbox where order_id=v_plain) then
    raise exception 'Main queue missing for plain order';
  end if;
  if exists(select 1 from public.meta_ilseong_purchase_outbox where order_id=v_plain) then
    raise exception 'Non-Ilseong order copied to Ilseong queue';
  end if;

  -- 같은 상품을 앱 패키지로 지정한 뒤의 주문: 두 큐에 같은 event_id·시각·payload로 적재된다.
  insert into public.ilseong_app_products(product_id) values(2370) on conflict (product_id) do nothing;
  insert into public.orders(order_number,status,payment_status,payment_method,
    shipping_recipient_name,shipping_recipient_phone,shipping_postal_code,shipping_address_line1,
    total_amount,subtotal,item_count,guest_terms_agreed_at,created_at)
  values(v_number||'-ILS','pending','pending','bank_transfer','검증전용','010-0000-0000','00000','롤백 테스트',
    59000,59000,1,clock_timestamp(),clock_timestamp()) returning id into v_ilseong;
  insert into public.order_items(order_id,book_id,product_id,title,quantity,unit_price,total_price)
    values(v_ilseong,v_book,2370,'검증전용',1,59000,59000);
  if public.attach_meta_checkout_context(v_number||'-ILS','01000000000','fb.1.1789000000000.123',null)->>'recorded'<>'true' then
    raise exception 'Context rejected';
  end if;
  if exists(select 1 from public.meta_ilseong_purchase_outbox where order_id=v_ilseong) then
    raise exception 'Unpaid Ilseong order tracked';
  end if;
  update public.orders set payment_status='paid' where id=v_ilseong;
  select event_id,event_time,payload into v_main from public.meta_purchase_outbox where order_id=v_ilseong;
  select event_id,event_time,payload,status into v_copy from public.meta_ilseong_purchase_outbox where order_id=v_ilseong;
  if v_main.event_id is null or v_copy.event_id is distinct from v_main.event_id
     or v_copy.event_time is distinct from v_main.event_time
     or v_copy.payload is distinct from v_main.payload or v_copy.status<>'pending'
     or v_copy.payload->>'event_name'<>'Purchase' or v_copy.payload#>>'{custom_data,value}'<>'59000' then
    raise exception 'Ilseong copy differs from main queue';
  end if;

  -- 재결제 전이·재적재에도 한 건만 유지된다.
  update public.orders set payment_status='refunded' where id=v_ilseong;
  update public.orders set payment_status='paid' where id=v_ilseong;
  perform public.meta_enqueue_purchase(v_ilseong);
  if (select count(*) from public.meta_ilseong_purchase_outbox where order_id=v_ilseong)<>1 then
    raise exception 'Ilseong queue duplicated';
  end if;

  -- 토큰이 없으면 보내지 않고 대기한다.
  update public.meta_tracking_config set enabled=true;
  delete from vault.secrets where name='meta_ilseong_capi_access_token';
  perform set_config('subook.meta_ilseong_test_http_result','{"http_status":200,"events_received":1}',true);
  perform public.meta_ilseong_purchase_sweep();
  if (select status||':'||attempts from public.meta_ilseong_purchase_outbox where order_id=v_ilseong)<>'pending:0' then
    raise exception 'Sent without a token';
  end if;

  -- 스위치가 꺼져 있으면 토큰이 있어도 보내지 않는다.
  perform vault.create_secret('SQL_ROLLBACK_TEST_NOT_A_REAL_TOKEN','meta_ilseong_capi_access_token');
  update public.meta_tracking_config set enabled=false;
  perform public.meta_ilseong_purchase_sweep();
  if (select attempts from public.meta_ilseong_purchase_outbox where order_id=v_ilseong)<>0 then
    raise exception 'Sent while disabled';
  end if;
  update public.meta_tracking_config set enabled=true;

  -- 일시 오류는 같은 ID로 재시도, 성공하면 payload를 바로 지운다. 기존 큐 상태는 건드리지 않는다.
  perform set_config('subook.meta_ilseong_test_http_result','{"http_status":503,"transient":true}',true);
  perform public.meta_ilseong_purchase_sweep();
  if (select status||':'||attempts from public.meta_ilseong_purchase_outbox where order_id=v_ilseong)<>'pending:1' then
    raise exception 'Transient error not retried';
  end if;
  update public.meta_ilseong_purchase_outbox set next_attempt_at=clock_timestamp() where order_id=v_ilseong;
  perform set_config('subook.meta_ilseong_test_http_result','{"http_status":200,"events_received":1}',true);
  perform public.meta_ilseong_purchase_sweep();
  if current_setting('subook.meta_ilseong_test_last_event_id')<>v_main.event_id then
    raise exception 'Retry event ID changed';
  end if;
  if (select status from public.meta_ilseong_purchase_outbox where order_id=v_ilseong)<>'confirmed'
     or (select payload from public.meta_ilseong_purchase_outbox where order_id=v_ilseong) is not null then
    raise exception 'Success not finalized';
  end if;
  if (select status||':'||attempts from public.meta_purchase_outbox where order_id=v_ilseong)<>'pending:0'
     or (select payload from public.meta_purchase_outbox where order_id=v_ilseong) is null then
    raise exception 'Ilseong sweep touched the main queue';
  end if;

  -- 영구 오류는 코드만 남긴다.
  insert into public.meta_ilseong_purchase_outbox(order_id,event_id,event_time,payload)
    select order_id,event_id,event_time,payload from public.meta_purchase_outbox where order_id=v_plain;
  perform set_config('subook.meta_ilseong_test_http_result','{"http_status":400,"error_code":190,"transient":false,"message":"DO_NOT_LOG_TOKEN"}',true);
  perform public.meta_ilseong_purchase_sweep();
  if (select status||':'||last_error from public.meta_ilseong_purchase_outbox where order_id=v_plain)<>'failed:http_400_graph_190' then
    raise exception 'Permanent error handling failed';
  end if;
end;
$test$;
select 'permissions, non-Ilseong exclusion, identical copy, dedup, no token, disabled switch, retry, success cleanup, main queue untouched, error redaction' as verified;
