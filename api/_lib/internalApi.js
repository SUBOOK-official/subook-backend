// 서버가 자기 자신의 다른 API를 부를 때 쓰는 주소와 오류 문구.
//
// Vercel 크론은 admin.subook.kr이 아니라 배포마다 다른 주소(subook-admin-….vercel.app)로 함수를 부른다.
// 그 주소는 로그인(Vercel Authentication)으로 막혀 있어, 요청에 적힌 host로 다시 부르면 함수에 닿지 못한다.
// 2026-12-29에 앱 이용 안내·배송 완료·재입고 알림톡이 이 때문에 나가지 않던 것을 고쳤다.

export const ADMIN_BASE_URL = "https://admin.subook.kr";

/** 이 서버의 API를 부를 주소. 개발 PC에서만 요청의 host를 쓰고, 그 밖에는 언제나 어드민 도메인이다. */
export function internalApiBaseUrl(req) {
  const host = String(req?.headers?.host || "");
  return /^(localhost|127\.0\.0\.1)(:\d+)?$/i.test(host) ? `http://${host}` : ADMIN_BASE_URL;
}

/**
 * 응답의 error를 사람이 읽는 글로 바꾼다.
 * 우리 API는 글자로 주지만 Vercel이 앞에서 막으면 { error: { code, message } } 꼴이라 그대로 붙이면 [object Object]가 된다.
 */
export function toErrorText(error, fallback = "") {
  if (typeof error === "string") return error || fallback;
  if (error && typeof error === "object") {
    const text = [error.code, error.message].filter((part) => typeof part === "string" || typeof part === "number").join(" ");
    return text || JSON.stringify(error).slice(0, 200);
  }
  return fallback;
}
