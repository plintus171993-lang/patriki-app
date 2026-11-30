// Патрики Офис — выгрузка выручки из сервера iiko в CRM.
// Каждому типу оплаты iiko соответствует своя касса (crm_cashboxes.iiko_pay_type), касса создаётся сама при первой оплате.
// В CRM НЕ попадают: тип оплаты «Рубли» и оплата баллами (баллы — не деньги, они в разделе «Система лояльности»; сумма пишется в crm_daily_revenue.loyalty).
// Доступ: владелец (JWT из панели) или x-pos-key = app_secrets.pos_api_key, либо service-role.
// body: { from, to, venue:'petrogradka', action:'preview'|'save'|'types'|'probe'|'order' } — по умолчанию вчера, preview.
//   types — создать кассы по всем типам оплат, встречавшимся за 90 дней (без операций, остаток 0).
// Запускается каждый час задачей pg_cron «crm-sync-hourly» (см. supabase/025-crm-money.sql). Деплой: verify_jwt = false.
import { createClient } from 'npm:@supabase/supabase-js@2';

const URL_ = Deno.env.get('SUPABASE_URL')!;
const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
const db = createClient(URL_, SERVICE_KEY, { auth: { persistSession: false } });
const CORS = { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-pos-key', 'Access-Control-Allow-Methods': 'POST, OPTIONS' };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { 'Content-Type': 'application/json', ...CORS } });
const SKIP = (name: string) => /^рубл/i.test(name.trim());
const IS_POINTS = (name: string) => /балл|loyalty/i.test(name);

async function secret(key: string) {
  const { data } = await db.from('app_secrets').select('value').eq('key', key).maybeSingle();
  return ((data?.value as string) || '').trim();
}
async function sha1(s: string) {
  const h = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(s));
  return [...new Uint8Array(h)].map((b) => b.toString(16).padStart(2, '0')).join('');
}
const addDay = (d: string, n = 1) => new Date(new Date(d + 'T12:00:00Z').getTime() + n * 864e5).toISOString().slice(0, 10);
const mskToday = () => new Date(Date.now() + 3 * 3600e3).toISOString().slice(0, 10);

async function allowed(req: Request) {
  const auth = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
  if (auth && auth === SERVICE_KEY) return true;
  const pk = req.headers.get('x-pos-key');
  if (pk && pk === await secret('pos_api_key')) return true;
  if (!auth) return false;
  const u = createClient(URL_, Deno.env.get('SUPABASE_ANON_KEY')!, { global: { headers: { Authorization: 'Bearer ' + auth } }, auth: { persistSession: false } });
  const { data } = await u.rpc('crm_me');
  return !!(data && (data as any).owner);
}

async function olap(from: string, to: string) {
  const base = (await secret('iiko_server_url')).replace(/\/+$/, '');
  const login = await secret('iiko_server_login'), pass = await secret('iiko_server_password');
  if (!base || !login || !pass) throw new Error('нет доступа к серверу iiko');
  const a = await fetch(`${base}/api/auth?login=${encodeURIComponent(login)}&pass=${await sha1(pass)}`);
  const key = (await a.text()).trim();
  if (!a.ok || key.length > 100 || key.includes('<')) throw new Error(`сервер iiko не принял логин (${a.status})`);
  try {
    const body = {
      reportType: 'SALES', buildSummary: false,
      groupByRowFields: ['OpenDate.Typed', 'PayTypes', 'PayTypes.Group'],
      aggregateFields: ['DishDiscountSumInt'],
      filters: {
        'OpenDate.Typed': { filterType: 'DateRange', periodType: 'CUSTOM', from, to: addDay(to), includeLow: true, includeHigh: false },
        'OrderDeleted': { filterType: 'IncludeValues', values: ['NOT_DELETED'] },
        'DeletedWithWriteoff': { filterType: 'IncludeValues', values: ['NOT_DELETED'] },
      },
    };
    const r = await fetch(`${base}/api/v2/reports/olap?key=${key}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    const txt = await r.text();
    if (!r.ok) throw new Error(`OLAP ${r.status}: ${txt.slice(0, 200)}`);
    const pay = ((JSON.parse(txt).data || []) as any[]).map((x) => ({
      day: String(x['OpenDate.Typed'] || '').slice(0, 10), name: String(x['PayTypes'] || '').trim(),
      grp: String(x['PayTypes.Group'] || ''), sum: Number(x['DishDiscountSumInt'] || 0),
    })).filter((x) => x.day && x.name && x.name !== '(без оплаты)' && !SKIP(x.name));
    // оборот кухни и бара — по верхней группе блюд iiko («Блюда Кухня» / «Блюда Бар»)
    const extra = async (rows: string[], agg: string[]) => {
      const q = await fetch(`${base}/api/v2/reports/olap?key=${key}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ ...body, groupByRowFields: rows, aggregateFields: agg }) });
      return q.ok ? ((await q.json()).data || []) as any[] : [];
    };
    const groups = (await extra(['OpenDate.Typed', 'DishGroup.TopParent'], ['DishDiscountSumInt'])).map((x) => ({
      day: String(x['OpenDate.Typed'] || '').slice(0, 10), group: String(x['DishGroup.TopParent'] || ''), sum: Number(x['DishDiscountSumInt'] || 0) }));
    // сервисный сбор — надбавка к заказу в iiko (OrderIncrease)
    const inc = (await extra(['OpenDate.Typed', 'OrderIncrease.Type'], ['IncreaseSum'])).map((x) => ({
      day: String(x['OpenDate.Typed'] || '').slice(0, 10), type: String(x['OrderIncrease.Type'] || ''), sum: Number(x['IncreaseSum'] || 0) }));
    return { pay, groups, inc };
  } finally {
    await fetch(`${base}/api/logout?key=${key}`).catch(() => {});
  }
}

// probe — только чтение: какие поля есть в OLAP и как выручка делится по группам / местам приготовления,
// что похоже на сервисный сбор и какие кассовые смены за день. Нужен, чтобы настроить кухню/бар и сервис.
async function probe(day: string) {
  const base = (await secret('iiko_server_url')).replace(/\/+$/, '');
  const login = await secret('iiko_server_login'), pass = await secret('iiko_server_password');
  const a = await fetch(`${base}/api/auth?login=${encodeURIComponent(login)}&pass=${await sha1(pass)}`);
  const key = (await a.text()).trim();
  if (!a.ok || key.length > 100 || key.includes('<')) throw new Error(`сервер iiko не принял логин (${a.status})`);
  const out: Record<string, unknown> = { day };
  const filters = {
    'OpenDate.Typed': { filterType: 'DateRange', periodType: 'CUSTOM', from: day, to: addDay(day), includeLow: true, includeHigh: false },
    'OrderDeleted': { filterType: 'IncludeValues', values: ['NOT_DELETED'] },
    'DeletedWithWriteoff': { filterType: 'IncludeValues', values: ['NOT_DELETED'] },
  };
  const olapQ = async (rows: string[], agg: string[]) => {
    const r = await fetch(`${base}/api/v2/reports/olap?key=${key}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ reportType: 'SALES', buildSummary: false, groupByRowFields: rows, aggregateFields: agg, filters }) });
    const t = await r.text(); return r.ok ? JSON.parse(t).data : { error: r.status + ' ' + t.slice(0, 300) };
  };
  try {
    const c = await fetch(`${base}/api/v2/reports/olap/columns?reportType=SALES&key=${key}`);
    const cols = c.ok ? await c.json() : {};
    out.columns = Object.keys(cols).filter((k) => /cook|group|categ|service|surcharge|discount|sum|place|section|store|type/i.test(k)).slice(0, 200);
    out.byTopGroup = await olapQ(['DishGroup.TopParent'], ['DishDiscountSumInt', 'DishSumInt']);
    out.byCookingPlace = await olapQ(['CookingPlaceType'], ['DishDiscountSumInt']);
    out.byCategory = await olapQ(['DishCategory'], ['DishDiscountSumInt']);
    const dishes = await olapQ(['DishName'], ['DishDiscountSumInt', 'DishAmountInt']);
    out.serviceLike = Array.isArray(dishes) ? dishes.filter((x: any) => /обслуж|сервис|service|чаев/i.test(String(x.DishName))) : dishes;
    out.surcharge = await olapQ(['OrderIncrease.Type'], ['IncreaseSum']);
    const s = await fetch(`${base}/api/v2/cashshifts/list?openDateFrom=${day}&openDateTo=${addDay(day)}&status=ANY&key=${key}`);
    out.cashShifts = s.ok ? (await s.text()).slice(0, 4000) : 'cashshifts ' + s.status;
  } finally { await fetch(`${base}/api/logout?key=${key}`).catch(() => {}); }
  return out;
}

// order — состав одного заказа iiko (для журнала списаний баллов): блюда, скидки, оплаты, официант. Только чтение.
// body: { action:'order', order:'<uuid заказа iiko>', day:'YYYY-MM-DD' (день по Москве), debug?:true }
async function orderDetails(order: string, day: string, debug = false) {
  if (!/^[0-9a-f-]{36}$/i.test(order)) throw new Error('неверный номер заказа');
  const base = (await secret('iiko_server_url')).replace(/\/+$/, '');
  const login = await secret('iiko_server_login'), pass = await secret('iiko_server_password');
  if (!base || !login || !pass) throw new Error('нет доступа к серверу iiko');
  const a = await fetch(`${base}/api/auth?login=${encodeURIComponent(login)}&pass=${await sha1(pass)}`);
  const key = (await a.text()).trim();
  if (!a.ok || key.length > 100 || key.includes('<')) throw new Error(`сервер iiko не принял логин (${a.status})`);
  const filters = {
    // учётный день iiko может отличаться от календарного (ночная смена) — берём запас ±1 день
    'OpenDate.Typed': { filterType: 'DateRange', periodType: 'CUSTOM', from: addDay(day, -1), to: addDay(day, 2), includeLow: true, includeHigh: false },
    'UniqOrderId.Id': { filterType: 'IncludeValues', values: [order] },
  };
  const q = async (rows: string[], agg: string[]) => {
    const r = await fetch(`${base}/api/v2/reports/olap?key=${key}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ reportType: 'SALES', buildSummary: false, groupByRowFields: rows, aggregateFields: agg, filters }) });
    const t = await r.text(); if (!r.ok) throw new Error(`OLAP ${r.status}: ${t.slice(0, 200)}`);
    return (JSON.parse(t).data || []) as any[];
  };
  try {
    if (debug) {
      const c = await fetch(`${base}/api/v2/reports/olap/columns?reportType=SALES&key=${key}`);
      const cols = c.ok ? await c.json() : {};
      return { columns: Object.keys(cols).filter((k) => /order|waiter|cashier|auth|user|table|num|time|discount|pay|deleted|storned|guest|card/i.test(k)) };
    }
    const head = await q(['OrderNum', 'TableNum', 'OpenTime', 'CloseTime', 'WaiterName', 'Cashier', 'OrderDeleted', 'Storned'], ['DishSumInt', 'DishDiscountSumInt', 'GuestNum']);
    const items = await q(['DishName', 'DishGroup.TopParent'], ['DishAmountInt', 'DishSumInt', 'DishDiscountSumInt']);
    const disc = await q(['OrderDiscount.Type'], ['DiscountSum']).catch(() => []);
    const pays = await q(['PayTypes'], ['DishDiscountSumInt']).catch(() => []);
    const h = head[0] || {};
    return {
      found: head.length > 0,
      number: h.OrderNum ?? null, table: h.TableNum ?? null, open: h.OpenTime ?? null, close: h.CloseTime ?? null,
      waiter: h.WaiterName || '', cashier: h.Cashier || '', deleted: h.OrderDeleted || '', storned: h.Storned || '',
      guests: h.GuestNum ?? null,
      sum: head.reduce((s, x) => s + Number(x.DishSumInt || 0), 0), paid: head.reduce((s, x) => s + Number(x.DishDiscountSumInt || 0), 0),
      items: items.map((x) => ({ name: x.DishName || '', group: x['DishGroup.TopParent'] || '', qty: Number(x.DishAmountInt || 0), sum: Number(x.DishSumInt || 0), paid: Number(x.DishDiscountSumInt || 0) })),
      discounts: disc.filter((x) => x['OrderDiscount.Type']).map((x) => ({ name: x['OrderDiscount.Type'], sum: Number(x.DiscountSum || 0) })),
      pays: pays.map((x) => ({ name: x.PayTypes || '', sum: Number(x.DishDiscountSumInt || 0) })),
    };
  } finally { await fetch(`${base}/api/logout?key=${key}`).catch(() => {}); }
}

const kindFor = (grp: string) => grp === 'CASH' ? 'cash' : grp === 'CARD' ? 'bank' : 'other';

async function cashboxFor(venue: string, name: string, grp: string, cache: Map<string, string>) {
  if (cache.has(name)) return cache.get(name)!;
  let { data } = await db.from('crm_cashboxes').select('id').eq('venue_id', venue).eq('iiko_pay_type', name).maybeSingle();
  if (!data) {
    const { count } = await db.from('crm_cashboxes').select('id', { count: 'exact', head: true }).eq('venue_id', venue);
    const ins = await db.from('crm_cashboxes').insert({ venue_id: venue, name, kind: kindFor(grp), iiko_pay_type: name, sort: (count || 0) + 1 }).select('id').single();
    if (ins.error) throw new Error(ins.error.message);
    data = ins.data;
  }
  cache.set(name, data!.id);
  return data!.id as string;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  try {
    if (!(await allowed(req))) return json({ error: 'Нет доступа' }, 403);
    const b = await req.json().catch(() => ({}));
    const venue = b.venue || 'petrogradka';
    const cache = new Map<string, string>();

    if (b.action === 'order') return json(await orderDetails(String(b.order || ''), b.day || mskToday(), !!b.debug));
    if (b.action === 'probe') return json(await probe(b.from || addDay(mskToday(), -1)));
    if (b.action === 'types') {
      const to = mskToday(), from = addDay(to, -90);
      const rows = (await olap(from, to)).pay;
      const types = new Map<string, string>();
      rows.forEach((r) => { if (!IS_POINTS(r.name)) types.set(r.name, r.grp); });
      for (const [name, grp] of types) await cashboxFor(venue, name, grp, cache);
      return json({ venue, types: [...types].map(([name, grp]) => ({ name, grp })) });
    }

    const yesterday = addDay(mskToday(), -1);
    const from = b.from || yesterday, to = b.to || from;
    if (to < from || (new Date(to).getTime() - new Date(from).getTime()) > 62 * 864e5) return json({ error: 'Период до 62 дней' }, 400);

    const res = await olap(from, to), rows = res.pay;
    const days: Record<string, any> = {};
    const dayOf = (d: string) => days[d] = days[d] || { day: d, cashless: 0, cash: 0, loyalty: 0, yandex: 0, kitchen: 0, bar: 0, service: 0, types: {} as Record<string, { grp: string; sum: number }> };
    for (const g of res.groups) { if (!g.day) continue; const t = dayOf(g.day); if (/кух/i.test(g.group)) t.kitchen += g.sum; else if (/бар/i.test(g.group)) t.bar += g.sum; }
    for (const i of res.inc) { if (!i.day || !i.type || !i.sum) continue; dayOf(i.day).service += i.sum; }
    for (const r of rows) {
      const t = dayOf(r.day);
      if (IS_POINTS(r.name)) { t.loyalty += r.sum; continue; }
      if (/яндекс|yandex/i.test(r.name)) t.yandex += r.sum;
      else if (r.grp === 'CASH') t.cash += r.sum;
      else if (r.grp === 'CARD') t.cashless += r.sum;
      const ty = t.types[r.name] = t.types[r.name] || { grp: r.grp, sum: 0 };
      ty.sum += r.sum;
    }
    const list = Object.values(days).sort((a: any, z: any) => a.day.localeCompare(z.day));
    if (b.action !== 'save') return json({ from, to, venue, days: list });

    let saved = 0;
    for (const t of list as any[]) {
      const by: Record<string, number> = {};
      for (const [n, v] of Object.entries(t.types) as any) by[n] = v.sum;
      const { error } = await db.from('crm_daily_revenue').upsert({ venue_id: venue, day: t.day, cashless: t.cashless, cash: t.cash, loyalty: t.loyalty || null, yandex: t.yandex || null, kitchen_turnover: t.kitchen || null, bar_turnover: t.bar || null, service_fee: t.service || null, by_pay_type: by, source: 'iiko', updated_at: new Date().toISOString() }, { onConflict: 'venue_id,day' });
      if (error) throw new Error(error.message);
      for (const [name, v] of Object.entries(t.types) as any) {
        const cb = await cashboxFor(venue, name, v.grp, cache);
        await db.from('crm_cash_ops').delete().eq('cashbox_id', cb).eq('op_date', t.day).eq('source', 'iiko');
        if (v.sum > 0) await db.from('crm_cash_ops').insert({ cashbox_id: cb, op_date: t.day, direction: 'in', amount: v.sum, category: 'Выручка', comment: `${name} за день (iiko)`, source: 'iiko' });
      }
      saved++;
    }
    return json({ from, to, venue, saved, days: list });
  } catch (e) {
    return json({ error: String((e as Error).message || e) }, 400);
  }
});
