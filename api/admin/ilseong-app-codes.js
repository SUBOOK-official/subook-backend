import { createClient } from "@supabase/supabase-js";
import {
  IlseongApiError,
  createIlseongClient,
  getIlseongApiBaseUrl,
  getIlseongConfig,
  isValidRef,
  syncOrder,
} from "../_lib/ilseongPartner.js";
import { internalApiBaseUrl, toErrorText } from "../_lib/internalApi.js";
import { fetchSolapiTemplateStatus, getSolapiTemplateId } from "../_lib/solapiTemplates.js";

/**
 * 일성월심 앱 패키지 — 대기열 처리 크론 + 관리 API
 *
 * 앱 코드는 구매와 앱 교재 권한을 잇는 안쪽 기록이다. 주문마다 앱 서버에서 발급받되(주문한 회원을 함께 보낸다),
 * 구매자에게 보내거나 화면에 보여 주지 않는다 — 구매한 수북 계정으로 앱에 로그인하면 교재가 등록된다(2026-11-18).
 *
 * 크론(매분, Authorization: Bearer CRON_SECRET, GET):
 *   ILSEONG_API_BASE_URL·ILSEONG_PARTNER_SECRET가 없으면 앱 서버를 부르지 않고, 켜져 있던 판매만 끈다.
 *   있으면 ilseong_app_jobs에서 주문을 하나씩 가져와 발급 → 환불 폐기 → 앱 이용 안내 알림톡 순으로 맞춘다.
 *   실패는 ilseong_app_finish_job이 1·2·4…분(최대 6시간) 간격으로 다시 잡는다. 다시 해도 같은 오류는 첫 실패에,
 *   그 밖의 오류는 4번째 실패에 한 번 슬랙으로 알리고, 12회 넘으면 멈추고 운영 경보.
 *
 * 관리 API(관리자 로그인 토큰):
 *   GET  ?action=overview                         연결 여부·설정·대기열·앱 패키지 상품
 *   POST {action:"save_settings", salesEnabled?, refundPolicy?, appDownloadUrl?}   보내지 않은 것은 그대로 둔다
 *   POST {action:"set_guide_sending", enabled}    앱 이용 안내 알림톡 보내기 켜기·끄기. 켜면 기다리던 주문에 바로 나간다
 *   POST {action:"guide_template"}                앱 이용 안내 알림톡의 카카오 검수 상태
 *   POST {action:"order", orderNumber}            주문의 앱 등록 상태(코드는 담지 않는다)
 *   POST {action:"retry", orderId}                지금 다시 처리
 *   POST {action:"refresh", orderId}              앱 서버 상태(등록 여부) 다시 읽기
 *   POST {action:"resend", orderId}               앱 이용 안내 알림톡 다시 보내기(중복 허용)
 *   POST {action:"admin_ticket"}                  앱 서버에 직원으로 로그인할 1회용 입장권(직원 본인 것, 1분)
 *
 * 코드는 원문이든 가린 것이든 응답에 담지 않는다(이 서버와 앱 서버만 안다).
 */

const RUN_BUDGET_MS = 20_000;
const MAX_JOBS_PER_RUN = 25;
const NOTIFY_TIMEOUT_MS = 15_000;
// 다시 보내도 같은 결과인 오류의 표시. ilseong_app_finish_job이 이 말로 시작하는 오류를 첫 실패에 바로 알린다.
const NEEDS_CHECK_PREFIX = "[확인 필요] ";

function makeErrorResponse(error, code) {
  return { error: String(error || "Request failed."), code: String(code || "UNKNOWN") };
}

function parseBearerToken(authHeader) {
  const match = String(authHeader || "").match(/^Bearer\s+(.+)$/i);
  return match?.[1]?.trim() || "";
}

function createServiceClient() {
  // service_role은 VITE_* 키 폴백 금지(클라이언트 번들 위험) — URL만 폴백
  const url =
    process.env.SUPABASE_URL ||
    process.env.SUPABASE_ADMIN_URL ||
    process.env.VITE_SUPABASE_ADMIN_URL ||
    process.env.VITE_SUPABASE_URL;
  const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY || process.env.SUPABASE_SERVICE_KEY;
  if (!url || !serviceKey) return null;
  return createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
}

async function assertAdmin(accessToken) {
  const url = process.env.SUPABASE_ADMIN_URL || process.env.VITE_SUPABASE_ADMIN_URL;
  const anonKey = process.env.SUPABASE_ADMIN_ANON_KEY || process.env.VITE_SUPABASE_ADMIN_ANON_KEY;
  if (!url || !anonKey) {
    const error = new Error("SUPABASE_CONFIG_MISSING");
    error.statusCode = 500;
    throw error;
  }
  const userClient = createClient(url, anonKey, {
    global: { headers: { Authorization: `Bearer ${accessToken}` } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userResult, error: userError } = await userClient.auth.getUser(accessToken);
  if (userError || !userResult?.user) {
    const error = new Error("UNAUTHORIZED");
    error.statusCode = 401;
    throw error;
  }
  const { data: isAdmin, error: adminError } = await userClient.rpc("is_admin_user");
  if (adminError || !isAdmin) {
    const error = new Error("FORBIDDEN");
    error.statusCode = 403;
    throw error;
  }
  return { userId: userResult.user.id, email: userResult.user.email || null };
}

function rpcCaller(service) {
  return async (name, args) => {
    const { data, error } = await service.rpc(name, args);
    if (error) throw new Error(`${name}: ${error.message}`);
    return data;
  };
}

// 알림톡은 기존 send-notification(솔라피)을 그대로 쓴다. 수신번호·주문번호는 그쪽이 주문에서 다시 읽는다.
export function makeNotifier({ baseUrl, cronSecret, fetchImpl = globalThis.fetch }) {
  return async ({ order, allowDuplicate }) => {
    if (!cronSecret) return { ok: false, error: "CRON_SECRET 미설정" };
    try {
      const response = await fetchImpl(`${baseUrl}/api/admin/send-notification`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${cronSecret}` },
        body: JSON.stringify({
          notificationType: "app_guide",
          refType: "order",
          refId: order.id,
          recipientPhone: order.recipient_phone,
          allowDuplicate: Boolean(allowDuplicate),
          templateVariables: {},
        }),
        signal: AbortSignal.timeout(NOTIFY_TIMEOUT_MS),
      });
      const data = await response.json().catch(() => ({}));
      if (response.ok && data?.success) return { ok: true, deduped: Boolean(data.deduped) };
      return { ok: false, error: [toErrorText(data?.error), `HTTP ${response.status}`].filter(Boolean).join(" · ") };
    } catch (err) {
      return { ok: false, error: err?.message || String(err) };
    }
  };
}

// 관리 화면에 보내는 줄: 상태만 담고 코드는 뺀다
function toAdminLines(lines) {
  return (Array.isArray(lines) ? lines : []).map((line) => ({
    line_ref: line.line_ref,
    order_item_id: line.order_item_id,
    title: line.title,
    app_product_code: line.app_product_code,
    status: line.status,
    issued_at: line.issued_at,
    redeemed_at: line.redeemed_at,
    reissued_at: line.reissued_at,
    notified_at: line.notified_at,
    revoke_requested_at: line.revoke_requested_at,
    revoke_access: line.revoke_access,
    revoke_processed_at: line.revoke_processed_at,
  }));
}

function toAdminContext(context) {
  if (!context?.order) return null;
  const { order } = context;
  return {
    order: { id: order.id, order_number: order.order_number, status: order.status, payment_status: order.payment_status },
    lines: toAdminLines(context.lines),
  };
}

// ── 크론: 대기열 처리 ─────────────────────────────────────────
export async function runQueue({ service, config, notify, clientFactory = createIlseongClient, now = () => Date.now() }) {
  const rpc = rpcCaller(service);
  if (!config.configured) {
    const disabled = await rpc("ilseong_app_disable_sales", {});
    return { configured: false, processed: 0, salesDisabled: disabled === true };
  }

  const client = clientFactory({ baseUrl: config.baseUrl, secret: config.secret });
  const startedAt = now();
  const results = [];
  while (results.length < MAX_JOBS_PER_RUN && now() - startedAt < RUN_BUDGET_MS) {
    const job = await rpc("ilseong_app_claim_job", {});
    if (!job?.id) break;
    let errorMessage = null;
    try {
      const context = await rpc("ilseong_app_order_context", { p_order_id: job.order_id });
      await syncOrder({ context, client, rpc, notify });
    } catch (err) {
      errorMessage = err instanceof IlseongApiError
        ? `${err.retryable ? "" : NEEDS_CHECK_PREFIX}${err.message}`
        : `처리 오류: ${err?.message || err}`;
      console.error("ilseong-app-codes job failed", job.id, job.order_id, errorMessage);
    }
    const finished = await rpc("ilseong_app_finish_job", { p_job_id: job.id, p_error: errorMessage });
    results.push({ jobId: job.id, orderId: job.order_id, ok: !errorMessage, status: finished?.status ?? null });
  }
  return {
    configured: true,
    processed: results.length,
    failed: results.filter((item) => !item.ok).length,
    results,
  };
}

// ── 관리 API ─────────────────────────────────────────────────
async function loadOrderContext(rpc, orderId) {
  const id = Number(orderId);
  if (!Number.isInteger(id) || id <= 0) {
    const error = new Error("주문 id가 올바르지 않습니다.");
    error.statusCode = 400;
    throw error;
  }
  const context = await rpc("ilseong_app_order_context", { p_order_id: id });
  if (!context?.order) {
    const error = new Error("주문을 찾을 수 없습니다.");
    error.statusCode = 404;
    throw error;
  }
  return context;
}

function requireConfigured(config) {
  if (!config.configured) {
    const error = new Error("앱 서버 연결 설정(ILSEONG_API_BASE_URL·ILSEONG_PARTNER_SECRET)이 없습니다.");
    error.statusCode = 409;
    error.code = "ILSEONG_NOT_CONFIGURED";
    throw error;
  }
}

// 앱 이용 안내 알림톡 템플릿 번호가 있고 카카오 검수를 통과해야 판매를 켠다.
// 없이 켜면 결제된 주문마다 안내 발송이 실패해 대기열에 쌓인다.
// 검수 상태를 확인하지 못했을 때(UNKNOWN: 솔라피 연결 실패 등)는 막지 않는다 — 확인된 미승인만 막는다.
const GUIDE_TEMPLATE_NOT_APPROVED = {
  PENDING: "아직 카카오 검수를 받지 않았습니다",
  INSPECTING: "카카오가 아직 검수하고 있습니다",
  REJECTED: "카카오 검수에서 반려됐습니다",
};

function requireGuideTemplateApproved(status, blocked = "판매를 켤") {
  if (GUIDE_TEMPLATE_NOT_APPROVED[status]) {
    const error = new Error(`앱 이용 안내 알림톡이 승인되지 않아 ${blocked} 수 없습니다. (${GUIDE_TEMPLATE_NOT_APPROVED[status]})`);
    error.statusCode = 409;
    error.code = "APP_GUIDE_TEMPLATE_NOT_APPROVED";
    throw error;
  }
}

function requireGuideTemplate(guideTemplateId, blocked = "판매를 켤") {
  if (!guideTemplateId) {
    const error = new Error(`앱 이용 안내 알림톡 템플릿 번호가 아직 없어 ${blocked} 수 없습니다. 솔라피에 템플릿을 등록하고 번호를 넣은 뒤 켜 주세요.`);
    error.statusCode = 409;
    error.code = "APP_GUIDE_TEMPLATE_MISSING";
    throw error;
  }
}

export async function handleAdminAction({
  action, body, service, config, notify, userId, userEmail = null, clientFactory = createIlseongClient,
  guideTemplateId = getSolapiTemplateId("app_guide"),
  templateStatus = fetchSolapiTemplateStatus,
}) {
  const rpc = rpcCaller(service);

  if (action === "overview") {
    const overview = await rpc("ilseong_app_admin_overview", {});
    return { configured: config.configured, guideTemplateReady: Boolean(guideTemplateId), apiBaseUrl: getIlseongApiBaseUrl(config), ...overview };
  }

  // 「일성월심 앱」 화면이 앱 서버에 직원으로 로그인할 때 쓰는 1회용 입장권.
  // 화면은 이 표로 앱 서버에 로그인해 1시간짜리 토큰을 받고, 그 토큰으로 앱 서버의 관리 API를 직접 부른다.
  // 여기까지 온 요청은 관리자임이 확인됐다(assertAdmin). 표는 1분 안에 한 번만 쓸 수 있다.
  if (action === "admin_ticket") {
    requireConfigured(config);
    if (!isValidRef(String(userId || ""))) {
      const error = new Error("직원 계정을 확인할 수 없습니다.");
      error.statusCode = 403;
      throw error;
    }
    const client = clientFactory({ baseUrl: config.baseUrl, secret: config.secret });
    const issued = await client.adminTicket({ staffRef: String(userId), staffName: userEmail });
    return { ticket: issued?.ticket ?? null, apiBaseUrl: getIlseongApiBaseUrl(config) };
  }

  if (action === "guide_template") {
    return {
      guideTemplateReady: Boolean(guideTemplateId),
      guideTemplateStatus: guideTemplateId ? await templateStatus(guideTemplateId) : "UNKNOWN",
    };
  }

  // 앱 이용 안내 알림톡을 보내기 시작하거나 멈춘다. 켜면 기다리던 주문이 대기열에 다시 올라가 1–2분 안에 나간다.
  if (action === "set_guide_sending") {
    if (typeof body.enabled !== "boolean") {
      const error = new Error("enabled(true/false)가 필요합니다.");
      error.statusCode = 400;
      throw error;
    }
    if (body.enabled) {
      requireGuideTemplate(guideTemplateId, "안내를 보낼");
      requireGuideTemplateApproved(await templateStatus(guideTemplateId), "안내를 보낼");
    }
    return rpc("ilseong_app_set_guide_sending", { p_enabled: body.enabled, p_actor: userId ?? null });
  }

  if (action === "save_settings") {
    // 보내지 않은 것은 그대로 둔다: 판매 스위치만 바꾸거나 환불 방식·앱 받는 곳 주소만 바꿀 수 있다
    const salesEnabled = typeof body.salesEnabled === "boolean" ? body.salesEnabled : null;
    if (salesEnabled) {
      requireConfigured(config);
      requireGuideTemplate(guideTemplateId);
    }
    const current = await rpc("ilseong_app_get_settings", {});
    // 꺼져 있던 판매를 켤 때만 카카오 검수 상태를 묻는다(이미 켜져 있으면 다른 설정 저장을 막지 않는다)
    if (salesEnabled && current?.sales_enabled !== true) {
      requireGuideTemplateApproved(await templateStatus(guideTemplateId));
    }
    const settings = await rpc("ilseong_app_save_settings", {
      p_sales_enabled: salesEnabled,
      p_refund_policy: body.refundPolicy ?? null,
      p_app_download_url: Object.hasOwn(body, "appDownloadUrl") ? body.appDownloadUrl ?? null : current?.app_download_url ?? null,
      p_actor: userId ?? null,
    });
    return { configured: config.configured, settings };
  }

  if (action === "order") {
    const orderId = await rpc("ilseong_app_find_order", { p_order_number: String(body.orderNumber || "") });
    if (!orderId) {
      const error = new Error("주문을 찾을 수 없습니다.");
      error.statusCode = 404;
      throw error;
    }
    return toAdminContext(await loadOrderContext(rpc, orderId));
  }

  if (action === "retry") {
    const context = await loadOrderContext(rpc, body.orderId);
    await rpc("ilseong_app_retry_order", { p_order_id: context.order.id });
    return { ok: true };
  }

  if (action === "refresh") {
    requireConfigured(config);
    const context = await loadOrderContext(rpc, body.orderId);
    const client = clientFactory({ baseUrl: config.baseUrl, secret: config.secret });
    try {
      const status = await client.getOrder(context.order.order_number);
      await rpc("ilseong_app_record_lines", { p_order_id: context.order.id, p_lines: status?.lines ?? [], p_reissued: false });
    } catch (err) {
      if (!(err instanceof IlseongApiError && err.code === "ORDER_NOT_FOUND")) throw err;
    }
    return toAdminContext(await loadOrderContext(rpc, context.order.id));
  }

  if (action === "resend") {
    const context = await loadOrderContext(rpc, body.orderId);
    const active = context.lines.filter((line) => line.code && ["issued", "redeemed"].includes(line.status) && !line.revoke_requested_at);
    if (active.length === 0) {
      const error = new Error("앱 이용 안내를 보낼 주문 줄이 없습니다.");
      error.statusCode = 409;
      throw error;
    }
    const sent = await notify({ order: context.order, allowDuplicate: true });
    if (sent.ok) {
      await rpc("ilseong_app_mark_notified", { p_order_id: context.order.id, p_line_refs: active.map((line) => line.line_ref) });
    }
    return { ...toAdminContext(await loadOrderContext(rpc, context.order.id)), notified: sent.ok, notifyError: sent.ok ? null : sent.error };
  }

  const error = new Error(`알 수 없는 action: ${action}`);
  error.statusCode = 400;
  throw error;
}

export default async function handler(req, res) {
  const token = parseBearerToken(req.headers.authorization);
  const cronSecret = process.env.CRON_SECRET;
  const service = createServiceClient();
  if (!service) {
    return res.status(500).json(makeErrorResponse("Missing Supabase configuration", "CONFIG_MISSING"));
  }
  const config = getIlseongConfig();
  const notify = makeNotifier({ baseUrl: internalApiBaseUrl(req), cronSecret });

  // 1) 크론
  if (cronSecret && token === cronSecret) {
    if (req.method !== "GET") {
      return res.status(405).json(makeErrorResponse("Method not allowed", "METHOD_NOT_ALLOWED"));
    }
    try {
      const result = await runQueue({ service, config, notify });
      return res.status(200).json({ success: true, ...result });
    } catch (err) {
      console.error("ilseong-app-codes cron error:", err);
      return res.status(500).json(makeErrorResponse(err?.message || "Internal error", "CRON_FAILED"));
    }
  }

  // 2) 관리자
  if (!token) {
    return res.status(401).json(makeErrorResponse("Missing auth token", "MISSING_AUTH_TOKEN"));
  }
  let admin;
  try {
    admin = await assertAdmin(token);
  } catch (err) {
    return res.status(err.statusCode || 500).json(makeErrorResponse(err.message, err.message));
  }

  let action;
  let body = {};
  if (req.method === "GET") {
    action = String(req.query?.action || "overview");
  } else if (req.method === "POST") {
    body = req.body && typeof req.body === "object" ? req.body : {};
    action = String(body.action || "");
  } else {
    res.setHeader("Allow", "GET, POST");
    return res.status(405).json(makeErrorResponse("Method not allowed", "METHOD_NOT_ALLOWED"));
  }
  if (req.method === "GET" && action !== "overview") {
    return res.status(405).json(makeErrorResponse("GET은 overview만 지원합니다.", "METHOD_NOT_ALLOWED"));
  }

  try {
    const result = await handleAdminAction({ action, body, service, config, notify, userId: admin.userId, userEmail: admin.email });
    return res.status(200).json({ success: true, ...result });
  } catch (err) {
    const status = err.statusCode || (err instanceof IlseongApiError ? 502 : 500);
    return res.status(status).json(makeErrorResponse(err.message, err.code || "ILSEONG_APP_ERROR"));
  }
}
