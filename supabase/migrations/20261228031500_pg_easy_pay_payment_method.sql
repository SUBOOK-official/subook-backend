-- 나이스페이 간편결제(카카오페이·네이버페이) — 결제 확정 때 실제 결제수단을 주문에 기록한다.
-- 바뀌는 곳은 confirm_pg_payment의 orders 갱신 한 줄(payment_method)뿐이고 나머지는 운영 정의 그대로다.
-- 승인 응답의 payMethod 값: https://github.com/nicepayments/nicepay-manual/blob/main/api/payment-window-server.md
-- 권한은 create or replace라 그대로 유지된다(service_role 전용). 되돌리려면 payment_method 대입을 뺀 정의로 다시 만든다.

CREATE OR REPLACE FUNCTION public.confirm_pg_payment(p_order_number text, p_payment_key text, p_amount integer, p_provider text DEFAULT 'toss'::text, p_raw jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_order record;
  v_conflict_count integer;
  v_conflict_orders bigint[];
  v_pg_tax_free integer;
  v_pg_tax_free_sent integer;
begin
  if p_payment_key is null or btrim(p_payment_key) = '' then
    raise exception 'payment_key required';
  end if;
  if p_order_number is null or btrim(p_order_number) = '' then
    raise exception 'order_number required';
  end if;

  select * into v_order from public.orders
  where order_number = p_order_number
  for update;
  if not found then
    raise exception 'Order not found: %', p_order_number;
  end if;

  -- 멱등성: 이미 이 paymentKey로 결제 처리된 주문 → 재호출(중복 리다이렉트/재시도)은
  --   에러 대신 동일 성공 반환. (paymentKey가 다르면 아래 분기로 떨어져 거부)
  if v_order.payment_status = 'paid' and v_order.payment_key = p_payment_key then
    return jsonb_build_object(
      'success', true,
      'idempotent', true,
      'order_id', v_order.id,
      'order_number', v_order.order_number,
      'new_status', v_order.status,
      'verified_amount', v_order.total_amount
    );
  end if;

  -- pending이 아니면(이미 다른 결제로 확정 / 취소 / 환불 / 만료) 거부.
  if v_order.status <> 'pending' then
    raise exception 'Cannot confirm payment from status: % (pending만 허용)', v_order.status;
  end if;

  -- 금액 검증: 토스 승인 금액 == 주문 총액. (위변조/금액조작 방어)
  if p_amount is null or p_amount <> v_order.total_amount then
    raise exception '결제 금액(%원)이 주문 금액(%원)과 일치하지 않습니다.',
      p_amount, v_order.total_amount;
  end if;

  -- 동일 책에 이미 확정된 active order가 있으면 reject.
  select array_agg(distinct o2.id), count(distinct o2.id)
    into v_conflict_orders, v_conflict_count
  from public.order_items oi
  inner join public.order_items oi2 on oi2.book_id = oi.book_id and oi2.order_id <> oi.order_id
  inner join public.orders o2 on o2.id = oi2.order_id
  where oi.order_id = v_order.id
    and oi2.refunded_at is null
    and o2.status not in ('pending', 'cancelled', 'refunded');

  if coalesce(v_conflict_count, 0) > 0 then
    raise exception '이미 다른 주문이 결제 확정된 책이 포함되어 있습니다. (충돌 주문: %)', v_conflict_orders;
  end if;

  -- 결제창에 면세 금액(taxFreeAmt)을 보낸 결제는 그 값이 상점 예비필드(mallReserved)로 되돌아온다.
  -- 없으면 null(면세 금액을 보내지 않은 결제) — 환불 때 면세 금액을 붙이지 않는다.
  if coalesce(p_provider, 'toss') = 'nicepay'
     and coalesce(p_raw->>'mallReserved', '') ~ '^subookTaxFree:[0-9]{1,9}$' then
    v_pg_tax_free_sent := split_part(p_raw->>'mallReserved', ':', 2)::integer;
    v_pg_tax_free := least(v_pg_tax_free_sent, v_order.total_amount);
  end if;

  -- ⚠ 변경: PG 결제 승인 = 곧바로 준비중. payment_status=paid + PG 메타 기록.
  update public.orders
  set
    status = 'preparing',
    payment_status = 'paid',
    payment_key = p_payment_key,
    pg_provider = coalesce(p_provider, 'toss'),
    -- 결제창에서 실제로 쓴 수단(승인 응답 payMethod)을 기록한다. 결제 세션은 회원·비회원 모두 'card'로 만들어진다.
    payment_method = case
      when coalesce(p_provider, 'toss') = 'nicepay' and p_raw->>'payMethod' = 'kakaopay' then 'kakao_pay'
      when coalesce(p_provider, 'toss') = 'nicepay' and p_raw->>'payMethod' = 'naverpay' then 'naver_pay'
      else payment_method
    end,
    pg_approved_at = now(),
    pg_raw = coalesce(p_raw, pg_raw),
    pg_tax_free_amount = v_pg_tax_free,
    updated_at = now()
  where id = v_order.id;

  -- 결제완료된 books를 reserved로 → storefront 즉시 비노출.
  update public.books
  set status = 'reserved'
  where id in (
    select oi.book_id from public.order_items oi where oi.order_id = v_order.id
  )
  and status = 'on_sale';

  -- 결제창에 보낸 면세 금액이 주문에 계산해 둔 값과 다르면 운영 채널에 알린다(결제는 그대로 확정, 알림 실패는 무시)
  if v_pg_tax_free_sent is not null and v_order.tax_free_amount is not null
     and v_pg_tax_free_sent <> v_order.tax_free_amount then
    begin
      perform public.notify_ops_slack(
        format('면세 금액 불일치: 주문 %s — 결제창에 보낸 값 %s원 / 주문 계산 %s원 (결제액 %s원)',
               v_order.order_number, v_pg_tax_free_sent, v_order.tax_free_amount, v_order.total_amount)
      );
    exception when others then
      null;
    end;
  end if;

  return jsonb_build_object(
    'success', true,
    'idempotent', false,
    'order_id', v_order.id,
    'order_number', v_order.order_number,
    'new_status', 'preparing',
    'verified_amount', v_order.total_amount
  );
end;
$function$;

notify pgrst, 'reload schema';
