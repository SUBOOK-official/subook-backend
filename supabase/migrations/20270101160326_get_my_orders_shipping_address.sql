-- 마이페이지 주문 상세에 배송지 노출 (2027-01-02 카카오톡 문의 후속)
--
-- 배경: 회원은 주문 뒤 자기가 입력한 배송지를 다시 볼 화면이 없었다. get_my_orders가
--   수령인 이름만 반환해 주문 상세 창이 결제 정보만 보여 줬다(비회원 주문 조회는 주소 노출).
--   주소록(배송지 관리)은 주문 당시 주소와 다를 수 있어 확인 수단이 못 된다.
--
-- 변경: 반환 JSON에 주문 5필드 추가 (CREATE OR REPLACE — 비파괴, 시그니처·권한 동일):
--   shipping_recipient_phone / shipping_postal_code / shipping_address_line1 /
--   shipping_address_line2 / shipping_memo
--   본인 주문만 반환하는 조건(o.user_id = auth.uid())은 그대로다.
--
-- 본문은 20260902111905의 최신 정의 기반(2027-01-02 운영 정의와 대조 확인).
--   (⚠ 재정의 시 paid_at·쿠폰·포인트 필드·품목 환불 필드·식스샵 cover_image_url fallback 유지 필수)

begin;

create or replace function public.get_my_orders(
  p_limit integer default 20,
  p_offset integer default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid;
  v_result jsonb;
begin
  v_user_id := auth.uid();
  if v_user_id is null then
    raise exception 'Authentication required';
  end if;

  select coalesce(jsonb_agg(row_data order by row_data->>'created_at' desc), '[]'::jsonb)
  into v_result
  from (
    select jsonb_build_object(
      'id', o.id,
      'order_number', o.order_number,
      'status', o.status,
      'payment_method', o.payment_method,
      'payment_status', o.payment_status,
      'shipping_recipient_name', o.shipping_recipient_name,
      'shipping_recipient_phone', o.shipping_recipient_phone,
      'shipping_postal_code', o.shipping_postal_code,
      'shipping_address_line1', o.shipping_address_line1,
      'shipping_address_line2', o.shipping_address_line2,
      'shipping_memo', o.shipping_memo,
      'subtotal', o.subtotal,
      'shipping_fee', o.shipping_fee,
      'discount_amount', o.discount_amount,
      'coupon_discount_amount', o.coupon_discount_amount,
      'applied_member_coupon_id', o.applied_member_coupon_id,
      'points_used', coalesce(o.points_used, 0),
      'paid_at', o.paid_at,
      'pg_approved_at', o.pg_approved_at,
      'total_amount', o.total_amount,
      'item_count', o.item_count,
      'tracking_number', o.tracking_number,
      'tracking_carrier', o.tracking_carrier,
      'confirmed_at', o.confirmed_at,
      'auto_confirm_at', o.auto_confirm_at,
      'created_at', o.created_at,
      'updated_at', o.updated_at,
      'refund_requested_at', o.refund_requested_at,
      'refund_request_reason', o.refund_request_reason,
      'refunded_at', o.refunded_at,
      'refund_reason', o.refund_reason,
      'refunded_amount', o.refunded_amount,
      'items', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', oi.id,
          'book_id', oi.book_id,
          'product_id', oi.product_id,
          'title', oi.title,
          'option_label', oi.option_label,
          'condition_grade', oi.condition_grade,
          'cover_image_url', coalesce(
            nullif(btrim(oi.cover_image_url), ''),
            nullif(btrim(p.cover_image_url), '')
          ),
          'quantity', oi.quantity,
          'unit_price', oi.unit_price,
          'total_price', oi.total_price,
          'refunded_at', oi.refunded_at,
          'refund_amount', oi.refund_amount
        ) order by oi.id)
        from public.order_items oi
        left join public.products p on p.id = oi.product_id
        where oi.order_id = o.id
      ), '[]'::jsonb)
    ) as row_data
    from public.orders o
    where o.user_id = v_user_id
    order by o.created_at desc
    limit p_limit offset p_offset
  ) sub;

  return v_result;
end;
$$;

commit;
