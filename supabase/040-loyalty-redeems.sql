-- 040: журнал списаний баллов по дням (CRM → Система лояльности → «Списания по дням»)
-- Только владелец. Дни считаются по московскому времени.
-- Показывает каждое списание: время, заведение, гость, телефон, карта, сколько баллов, сумма чека,
-- откуда списано (iiko_order — id заказа iiko, по нему CRM открывает чек через crm-sync action 'order')
-- откуда списано (касса iiko / приложение / касса QR / CRM) и статус (проведено / удерживается / возвращено).

create index if not exists loyalty_tx_kind_created_idx on public.loyalty_tx (kind, created_at desc);

drop function if exists public.crm_loyalty_redeems(date, date, text);
create or replace function public.crm_loyalty_redeems(p_from date, p_to date, p_phone text default null)
returns table(
  id bigint, created_at timestamptz, day date, venue_id text, venue_name text,
  kind text, name text, phone text, card_no text, points int, amount int,
  source text, status text, note text, iiko_order text)
language sql stable security definer set search_path to 'public' as $$
  select t.id, t.created_at, (t.created_at at time zone 'Europe/Moscow')::date, t.venue_id, v.name,
         case when t.user_id is not null then 'app' else 'import' end,
         coalesce(nullif(p.name,''), i.name, ''), coalesce(p.phone, i.phone, t.import_phone, ''),
         coalesce(a.card_no, i.card_no, ''),
         -t.points, t.amount, t.source,
         case when t.source = 'pos' and t.ext_id like 'iiko-hold:%' then coalesce(r.status, 'closed') else 'closed' end,
         t.note, r.iiko_order
  from public.loyalty_tx t
  left join public.venues v on v.id = t.venue_id
  left join public.profiles p on p.id = t.user_id
  left join public.loyalty_accounts a on a.user_id = t.user_id
  left join public.loyalty_imports i on i.phone = t.import_phone
  left join public.iiko_redeems r on t.ext_id like 'iiko-hold:%' and r.id::text = substr(t.ext_id, 11)
  where public.is_owner()
    and t.kind = 'redeem'
    and t.created_at >= (p_from::timestamp at time zone 'Europe/Moscow')
    and t.created_at <  ((p_to + 1)::timestamp at time zone 'Europe/Moscow')
    and (coalesce(p_phone,'') = '' or right(regexp_replace(coalesce(p.phone, i.phone, t.import_phone, ''), '\D', '', 'g'), 10)
                                       like '%' || right(regexp_replace(p_phone, '\D', '', 'g'), 10) || '%')
  order by t.created_at desc
  limit 5000
$$;
revoke all on function public.crm_loyalty_redeems(date, date, text) from public, anon;
grant execute on function public.crm_loyalty_redeems(date, date, text) to authenticated;
