// Патрики Паб — брони из Яндекс Еды «Бронирования» (тариф «Кастом», Eats reservation API 1.0.3).
//
// Наш API для Яндекса (pull) — адрес: https://<хост>/functions/v1/yandex
//   POST /security/oauth/token                 — токен для Яндекса (client_credentials; ключи app_secrets
//                                                yandex_pull_client_id / yandex_pull_client_secret)
//   GET  /v1/reservations/tables                — столы, отданные Яндексу (yandex_settings.table_ids)
//   GET  /v1/reservations/time-slots/available  — свободное время (Яндекс спрашивает каждые 5 мин на 30 дней)
//   POST /v1/reservations/reservation            — новая бронь (повтор с тем же yandex_reservation_id → та же бронь)
//   GET  /v1/reservations/reservation            — статус брони
//   POST /v1/reservations/reservation/cancel     — отмена гостем / перенос
// Служебное:
//   POST /cron/tick — раз в минуту (pg_cron, заголовок x-cron-key = app_secrets yandex_cron_key):
//        «пришёл»/«не пришёл» по кассе (ya_tick) и отправка статусов в Яндекс (push API,
//        app_secrets yandex_push_base / yandex_push_client_id / yandex_push_client_secret).
// Логика броней — в базе (042-yandex-reservations.sql). Деплой: verify_jwt = false (Яндекс приходит со своим токеном).

import { createClient } from 'npm:@supabase/supabase-js@2';

const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const db = createClient(Deno.env.get('SUPABASE_URL')!, SERVICE_KEY, { auth: { persistSession: false } });

const TOKEN_TTL = 3600; // секунд
const enc = new TextEncoder();

/* ---------------- общее ---------------- */

const secrets = new Map<string, { v: string; at: number }>();
async function secret(key: string): Promise<string> {
  const c = secrets.get(key);
  if (c && Date.now() - c.at < 60_000) return c.v;
  const { data } = await db.from('app_secrets').select('value').eq('key', key).maybeSingle();
  const v = ((data?.value as string) || '').trim();
  secrets.set(key, { v, at: Date.now() });
  return v;
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json; charset=utf-8' } });
}

const ERR_STATUS: Record<string, number> = {
  'incorrect-key': 401, 'invalid-token': 401, forbidden: 403,
  openapi_validation_request_error: 400, no_available_places: 400, invalid_phone: 400,
  reservation_place_id_not_found: 404, reservation_not_found: 404,
};
function fail(code: string, message: string, status?: number) {
  return json({ code, message }, status ?? ERR_STATUS[code] ?? 500);
}

function safeEqual(a: string, b: string) {
  if (!a || !b || a.length !== b.length) return false;
  let x = 0;
  for (let i = 0; i < a.length; i++) x |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return x === 0;
}

const b64url = (buf: ArrayBuffer | Uint8Array) =>
  btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');

async function hmac(text: string) {
  const key = await crypto.subtle.importKey('raw', enc.encode(await secret('yandex_token_key')), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return b64url(await crypto.subtle.sign('HMAC', key, enc.encode(text)));
}

async function issueToken() {
  const payload = b64url(enc.encode(JSON.stringify({ sub: 'yandex', exp: Math.floor(Date.now() / 1000) + TOKEN_TTL })));
  return `${payload}.${await hmac(payload)}`;
}

async function tokenOk(req: Request) {
  const t = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '').trim();
  const [payload, sig] = t.split('.');
  if (!payload || !sig || !(await secret('yandex_token_key'))) return false;
  if (!safeEqual(sig, await hmac(payload))) return false;
  try {
    const p = JSON.parse(atob(payload.replace(/-/g, '+').replace(/_/g, '/')));
    return typeof p.exp === 'number' && p.exp > Date.now() / 1000;
  } catch { return false; }
}

async function log(direction: 'in' | 'out', method: string, path: string, status: number, body: unknown, response: unknown) {
  try { await db.from('yandex_log').insert({ direction, method, path, status, body: body ?? null, response: response ?? null }); } catch { /* журнал не обязателен */ }
}

async function rpc(fn: string, args: Record<string, unknown> = {}) {
  const { data, error } = await db.rpc(fn, args);
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data as any;
}

async function placeOk(id: string | null) {
  const { data } = await db.from('yandex_settings').select('place_id').eq('id', 1).maybeSingle();
  return !!id && id === data?.place_id;
}

/* ---------------- pull: Яндекс → мы ---------------- */

async function oauthToken(req: Request) {
  const text = await req.text();
  let f: Record<string, string> = {};
  try {
    f = (req.headers.get('content-type') || '').includes('json') ? JSON.parse(text) : Object.fromEntries(new URLSearchParams(text));
  } catch { /* пустое тело */ }
  const id = await secret('yandex_pull_client_id'), sec = await secret('yandex_pull_client_secret');
  if (!id || !sec || !safeEqual(f.client_id || '', id) || !safeEqual(f.client_secret || '', sec)) {
    return fail('incorrect-key', 'Неверный client_id или client_secret');
  }
  return json({ access_token: await issueToken(), expires_in: TOKEN_TTL, token_type: 'bearer' });
}

async function handlePull(req: Request, path: string, url: URL) {
  if (!(await tokenOk(req))) return fail('invalid-token', 'Невалидный токен');
  const q = (k: string) => url.searchParams.get(k);

  if (req.method === 'GET' && path === '/v1/reservations/tables') {
    if (!(await placeOk(q('reservation_place_id')))) return fail('reservation_place_id_not_found', 'Неизвестное заведение');
    return json(await rpc('ya_tables'));
  }

  if (req.method === 'GET' && path === '/v1/reservations/time-slots/available') {
    if (!(await placeOk(q('reservation_place_id')))) return fail('reservation_place_id_not_found', 'Неизвестное заведение');
    const from = q('date_from') || '';
    const days = Number(q('days_count')), dur = Number(q('duration_minutes'));
    if (!/^\d{4}-\d{2}-\d{2}$/.test(from) || !(days >= 1) || !(dur >= 1)) {
      return fail('openapi_validation_request_error', 'Нужны date_from, days_count, duration_minutes');
    }
    return json(await rpc('ya_slots', { p_date: from, p_days: Math.min(days, 60), p_duration: dur }));
  }

  if (req.method === 'POST' && path === '/v1/reservations/reservation') {
    const body = await req.json().catch(() => null);
    const r = body?.reservation;
    if (!r) return fail('openapi_validation_request_error', 'Нет объекта reservation');
    const res = await rpc('ya_create', { p: r });
    await log('in', 'POST', path, res.error ? ERR_STATUS[res.error] ?? 400 : 200,
      { yandex_reservation_id: r.yandex_reservation_id, from: r.time_interval?.from, persons: r.persons_count }, res);
    return res.error ? fail(res.error, res.message) : json({ reservation_id: res.reservation_id });
  }

  if (req.method === 'GET' && path === '/v1/reservations/reservation') {
    const res = await rpc('ya_get', { p_id: q('reservation_id') || '' });
    return res.error ? fail(res.error, res.message) : json(res);
  }

  if (req.method === 'POST' && path === '/v1/reservations/reservation/cancel') {
    const body = await req.json().catch(() => null);
    const res = await rpc('ya_cancel', { p_id: String(body?.reservation_id || '') });
    await log('in', 'POST', path, res.error ? 404 : 200, body, res);
    return res.error ? fail(res.error, res.message) : json({});
  }

  return fail('openapi_validation_request_error', `Неизвестный метод ${req.method} ${path}`, 404);
}

/* ---------------- push: мы → Яндекс ---------------- */

const CHAIN = ['CREATED', 'APPROVED', 'CLIENT_CAME', 'FINISHED'];
let pushToken: { v: string; exp: number } | null = null;

async function yandexToken(base: string) {
  if (pushToken && pushToken.exp > Date.now() + 15_000) return pushToken.v;
  const form = new URLSearchParams({
    client_id: await secret('yandex_push_client_id'), client_secret: await secret('yandex_push_client_secret'),
    grant_type: 'client_credentials', scope: 'vendor_management',
  });
  const res = await fetch(base + '/oauth2/token', {
    method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: form, signal: AbortSignal.timeout(10_000),
  });
  const d = await res.json().catch(() => ({}));
  if (!res.ok || !d.access_token) throw new Error(`токен Яндекса: ${res.status} ${d.message || d.code || ''}`.trim());
  pushToken = { v: d.access_token, exp: Date.now() + Math.max(30, Number(d.expires_in) || 120) * 1000 };
  return pushToken.v;
}

/** Какой статус Яндекс должен видеть сейчас. */
function target(r: any): string | null {
  switch (r.status) {
    case 'confirmed': return 'APPROVED';
    case 'done': {
      const end = new Date(r.starts_at).getTime() + (r.duration_min || 120) * 60_000;
      return Date.now() >= end ? 'FINISHED' : 'CLIENT_CAME';
    }
    case 'noshow': case 'declined': case 'cancelled': return 'CANCELED';
    default: return null; // new — Яндекс сам знает, что бронь создана
  }
}

function cancellation(r: any) {
  if (r.status === 'noshow') return { reason_code: 'guest_no_show' };
  if (r.status === 'cancelled') return { reason_code: 'guest_cancelled' };
  return { reason_code: 'other', comment: (r.staff_note || 'Отклонено заведением').slice(0, 200) };
}

async function pushStatuses() {
  const base = (await secret('yandex_push_base')).replace(/\/+$/, '');
  if (!base || !(await secret('yandex_push_client_id'))) return { pushed: 0, skipped: 'нет ключей push' };
  const since = new Date(Date.now() - 7 * 86400e3).toISOString();
  const { data: rows, error } = await db.from('reservations')
    .select('id, yandex_id, status, starts_at, duration_min, staff_note, ya_pushed, ya_push_tries, ya_next_try, canceled_by')
    .eq('source', 'yandex').gte('starts_at', since).limit(200);
  if (error) throw new Error(error.message);

  let pushed = 0, failed = 0;
  for (const r of rows || []) {
    if (r.canceled_by === 'yandex') continue;
    if (r.ya_next_try && new Date(r.ya_next_try).getTime() > Date.now()) continue;
    const want = target(r);
    if (!want || want === r.ya_pushed || r.ya_pushed === 'CANCELED' || r.ya_pushed === 'FINISHED') continue;

    // статусы идут только вперёд: шлём по одному шагу
    let step = want;
    if (want !== 'CANCELED') {
      const from = Math.max(0, CHAIN.indexOf(r.ya_pushed || 'CREATED'));
      const to = CHAIN.indexOf(want);
      if (to <= from) continue;
      step = CHAIN[from + 1];
    }
    const body: Record<string, unknown> = { yandex_reservation_id: r.yandex_id, status: step };
    if (step === 'CANCELED') body.cancellation = cancellation(r);

    let status = 0, resp: any = null;
    try {
      const token = await yandexToken(base);
      const res = await fetch(base + '/partner-integration/v1/reservations/v1/reservation-status', {
        method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer ' + token },
        body: JSON.stringify(body), signal: AbortSignal.timeout(10_000),
      });
      status = res.status;
      resp = await res.json().catch(() => null);
      if (status === 401) pushToken = null;
    } catch (e) {
      resp = { message: String((e as Error).message || e) };
    }
    await log('out', 'POST', 'reservation-status', status, body, resp);

    if (status === 200) {
      await db.from('reservations').update({ ya_pushed: step, ya_push_error: null, ya_push_tries: 0, ya_next_try: null }).eq('id', r.id);
      pushed++;
    } else {
      const tries = (r.ya_push_tries || 0) + 1;
      const waitMin = Math.min(60, 2 ** Math.min(tries, 6));
      await db.from('reservations').update({
        ya_push_error: `${status || 'сеть'}: ${resp?.code || ''} ${resp?.message || ''}`.trim().slice(0, 300),
        ya_push_tries: tries, ya_next_try: new Date(Date.now() + waitMin * 60_000).toISOString(),
      }).eq('id', r.id);
      failed++;
    }
  }
  return { pushed, failed };
}

async function cronTick(req: Request) {
  const key = req.headers.get('x-cron-key') || '';
  const bearer = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
  const cronKey = await secret('yandex_cron_key');
  if (!(cronKey && safeEqual(key, cronKey)) && !(bearer && safeEqual(bearer, SERVICE_KEY))) return fail('forbidden', 'Нет доступа');
  const visits = await rpc('ya_tick');
  const push = await pushStatuses();
  return json({ ok: true, visits, push });
}

/* ---------------- обработчик ---------------- */

Deno.serve(async (req) => {
  const url = new URL(req.url);
  // /functions/v1/yandex/v1/... или /yandex/v1/... → /v1/...
  const path = (url.pathname.replace(/^.*?\/yandex(?=\/|$)/, '') || '/').replace(/\/+$/, '') || '/';
  try {
    if (req.method === 'POST' && path === '/security/oauth/token') return await oauthToken(req);
    if (req.method === 'POST' && path === '/cron/tick') return await cronTick(req);
    if (path.startsWith('/v1/reservations')) return await handlePull(req, path, url);
    if (path === '/' || path === '/health') return json({ ok: true, service: 'patriki-yandex-reservations' });
    return fail('openapi_validation_request_error', 'Неизвестный адрес', 404);
  } catch (e) {
    console.error('yandex:', e);
    return json({ code: 'internal', message: 'Внутренняя ошибка сервера' }, 500);
  }
});
