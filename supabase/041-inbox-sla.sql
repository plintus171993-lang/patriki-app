-- =====================================================================
--  Обновление 041: контроль заявок (плагин «Карта Патрики» 2.4)
--  • inbox_events — журнал действий по заявкам: не дозвонился, позвонил, отложил, эскалации
--  • pos_inbox: + попытки дозвона у броней и заказов, + заявки на мероприятия с сайта (ключ «events»).
--    Плагин 2.3 лишние поля и ключ «events» не читает — работает как раньше.
--  • pos_inbox_log(p_key, p_venue, p_kind, p_id, p_action, p_staff, p_note) — касса пишет действие;
--    для мероприятий «called» → статус in_work, «cancel» → cancelled (+ заметка в staff_note).
--  • inbox_sla_tick() — pg_cron каждую минуту: заявка без реакции дольше срока →
--    1) чат брони/доставки точки, 2) группа учредителей. Не дозвонились 30 мин назад и заявка висит → напоминание.
--  • inbox_daily_report() — pg_cron 02:30 МСК: итог дня по заявкам в группу учредителей.
--  Сроки (минуты): бронь 5 / 15, доставка 3 / 10, мероприятие 15 / 60 (чат точки / учредители).
--  ВКЛЮЧЕНИЕ уведомлений: insert into app_secrets(key, value) values ('inbox_sla', 'on')
--     on conflict (key) do update set value = 'on';   выключить — value = 'off'. По умолчанию выключено.
--  Часы: заявка, пришедшая с 02:00 до 12:00 МСК, начинает отсчёт в 12:00; ночью эскалаций нет.
-- =====================================================================

create table if not exists public.inbox_events (
  id         bigserial primary key,
  kind       text not null check (kind in ('reservation', 'order', 'event')),
  ref_id     uuid not null,
  venue_id   text,
  action     text not null,          -- no_answer | called | cancel | snooze | esc1 | esc2 | retry
  staff      text not null default '',
  note       text not null default '',
  created_at timestamptz not null default now()
);
create index if not exists inbox_events_ref on public.inbox_events (ref_id, created_at);
create index if not exists inbox_events_time on public.inbox_events (created_at);
alter table public.inbox_events enable row level security;
drop policy if exists "inbox_events admin read" on public.inbox_events;
create policy "inbox_events admin read" on public.inbox_events for select to authenticated
  using (public.is_owner() or public.can_manage(coalesce(venue_id, '')));
grant select on public.inbox_events to authenticated;

-- начало отсчёта: заявка ночью (02:00–12:00 МСК) — с 12:00 того же дня
create or replace function public.inbox_clock_start(ts timestamptz) returns timestamptz
language sql immutable as $$
  select case when extract(hour from ts at time zone 'Europe/Moscow') >= 2
               and extract(hour from ts at time zone 'Europe/Moscow') < 12
              then (date_trunc('day', ts at time zone 'Europe/Moscow') + interval '12 hours') at time zone 'Europe/Moscow'
              else ts end;
$$;

create or replace function public.inbox_attempts(p_id uuid) returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.inbox_events where ref_id = p_id and action = 'no_answer';
$$;

-- ---------- заявки для главной кассы (+ попытки, + мероприятия) ----------
create or replace function public.pos_inbox(p_key text, p_venue text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare since timestamptz := now() - interval '2 days'; rs jsonb; os jsonb; es jsonb;
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;
  if not exists (select 1 from venues where id = p_venue) then raise exception 'Неизвестное заведение: %', p_venue; end if;

  select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]') into rs from (
    select id, number, starts_at, guests, name, phone, comment, deposit, payment_status, created_at,
           public.inbox_attempts(id) as attempts
    from reservations
    where venue_id = p_venue and status = 'new' and created_at >= since
      and (coalesce(deposit, 0) = 0 or payment_status in ('held', 'paid'))
  ) r;

  -- онлайн-заказ показываем, только когда деньги уже заблокированы
  select coalesce(jsonb_agg(to_jsonb(o) order by o.created_at), '[]') into os from (
    select id, number, customer_name, phone, address, comment, when_text, payment, payment_status, items,
           subtotal, delivery_fee, total, points_redeemed, created_at,
           case when payment = 'online' then
                  case when payment_status = 'paid' then 'ОПЛАЧЕН онлайн'
                       else 'ОПЛАЧЕН онлайн (деньги заблокированы, спишутся при принятии)' end
                when payment = 'cash' then 'наличными курьеру'
                when payment = 'card' then 'картой курьеру'
                else payment end as payment_text,
           public.inbox_attempts(id) as attempts
    from orders
    where venue_id = p_venue and status = 'new' and created_at >= since
      and (payment <> 'online' or payment_status in ('held', 'paid'))
  ) o;

  -- заявки на мероприятия с сайта: без точки — показываем на Петроградке
  select coalesce(jsonb_agg(to_jsonb(e) order by e.created_at), '[]') into es from (
    select id, number, kind, public.event_kind_ru(kind) as kind_text, event_date, guests, format, budget,
           name, phone, comment, created_at, public.inbox_attempts(id) as attempts
    from event_requests
    where coalesce(venue_id, 'petrogradka') = p_venue and status = 'new'
      and created_at >= now() - interval '14 days'
  ) e;

  return jsonb_build_object('reservations', rs, 'orders', os, 'events', es);
end $$;

-- ---------- действие сотрудника по заявке ----------
create or replace function public.pos_inbox_log(p_key text, p_venue text, p_kind text, p_id uuid,
                                                p_action text, p_staff text default '', p_note text default '')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare ev public.event_requests; chat text; head text; num text; n int;
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;
  if p_kind not in ('reservation', 'order', 'event') then raise exception 'Неизвестный тип заявки'; end if;
  if p_action not in ('no_answer', 'called', 'cancel', 'snooze') then raise exception 'Неизвестное действие'; end if;

  if p_kind = 'event' and p_action in ('called', 'cancel') then
    update event_requests
       set status = case when p_action = 'called' then 'in_work' else 'cancelled' end,
           staff_note = trim(both E'\n' from staff_note || E'\n' ||
                        to_char(now() at time zone 'Europe/Moscow', 'DD.MM HH24:MI') || ' ' ||
                        coalesce(nullif(p_staff, ''), 'касса') || ': ' || coalesce(p_note, '')),
           updated_at = now()
     where id = p_id and status = 'new'
    returning * into ev;
    if ev.id is null then raise exception 'Заявку уже обработали — обновите список'; end if;
  end if;

  insert into inbox_events (kind, ref_id, venue_id, action, staff, note)
  values (p_kind, p_id, nullif(p_venue, ''), p_action, coalesce(p_staff, ''), coalesce(p_note, ''));

  -- в чат точки: не дозвонились / мероприятие взяли в работу или закрыли
  if p_action in ('no_answer', 'called', 'cancel') then
    num := coalesce(
      (select number::text from reservations where id = p_id),
      (select number::text from orders where id = p_id),
      (select number::text from event_requests where id = p_id), '?');
    head := case p_kind when 'reservation' then 'Бронь' when 'order' then 'Доставка' else 'Заявка на мероприятие' end;
    select value into chat from app_secrets
     where key in ('telegram_chat_id:' || case p_kind when 'order' then 'delivery' else 'booking' end || ':' || p_venue,
                   'telegram_chat_id:' || p_venue)
     order by length(key) desc limit 1;
    if chat is not null then
      n := public.inbox_attempts(p_id);
      perform public.tg_send(chat, case p_action
        when 'no_answer' then format('📞 %s №%s: не дозвонились (попытка %s)%s', head, num, n,
                                     case when p_staff <> '' then ' — ' || p_staff else '' end)
        when 'called' then format('✅ %s №%s — в работе%s. %s', head, num,
                                  case when p_staff <> '' then ' (' || p_staff || ')' else '' end, p_note)
        else format('❌ %s №%s закрыта: %s%s', head, num, p_note,
                    case when p_staff <> '' then ' (' || p_staff || ')' else '' end) end);
    end if;
  end if;
  return jsonb_build_object('ok', true, 'attempts', public.inbox_attempts(p_id));
end $$;

-- ---------- сторож сроков: каждую минуту ----------
create or replace function public.inbox_sla_tick() returns void
language plpgsql security definer set search_path = public as $$
declare r record; age int; h int; chat1 text; chat2 text; last_na timestamptz; sw text;
begin
  select value into sw from app_secrets where key = 'inbox_sla';
  if coalesce(sw, 'off') <> 'on' then return; end if;
  h := extract(hour from now() at time zone 'Europe/Moscow');
  if h >= 2 and h < 12 then return; end if;   -- паб закрыт

  for r in
    select 'reservation'::text as kind, id, number, venue_id, created_at, 5 as l1, 15 as l2,
           format('Бронь №%s: %s, %s чел., %s, %s', number,
                  to_char(starts_at at time zone 'Europe/Moscow', 'DD.MM HH24:MI'), guests, name, phone) as txt
      from reservations
     where status = 'new' and created_at > now() - interval '2 days'
       and (coalesce(deposit, 0) = 0 or payment_status in ('held', 'paid'))
    union all
    select 'order', id, number, venue_id, created_at, 3, 10,
           format('Доставка №%s: %s ₽, %s, %s', number, total, customer_name, phone)
      from orders
     where status = 'new' and created_at > now() - interval '2 days'
       and (payment <> 'online' or payment_status in ('held', 'paid'))
    union all
    select 'event', id, number, coalesce(venue_id, 'petrogradka'), created_at, 15, 60,
           format('%s №%s: %s, %s чел., %s, %s', public.event_kind_ru(kind), number,
                  coalesce(to_char(event_date, 'DD.MM'), 'дата ?'), coalesce(guests::text, '?'), name, phone)
      from event_requests
     where status = 'new' and created_at > now() - interval '14 days'
  loop
    age := floor(extract(epoch from now() - public.inbox_clock_start(r.created_at)) / 60);
    if age < 0 then continue; end if;
    select value into chat1 from app_secrets
     where key in ('telegram_chat_id:' || case r.kind when 'order' then 'delivery' else 'booking' end || ':' || r.venue_id,
                   'telegram_chat_id:' || r.venue_id)
     order by length(key) desc limit 1;
    select value into chat2 from app_secrets where key in ('telegram_chat_id:founders', 'telegram_chat_id')
     order by length(key) desc limit 1;

    if not exists (select 1 from inbox_events where ref_id = r.id and action in ('no_answer', 'called')) then
      -- реакции не было
      if age >= r.l1 and not exists (select 1 from inbox_events where ref_id = r.id and action = 'esc1') then
        insert into inbox_events (kind, ref_id, venue_id, action, note) values (r.kind, r.id, r.venue_id, 'esc1', age || ' мин');
        if chat1 is not null then
          perform public.tg_send(chat1, format(E'⏰ Заявка ждёт %s мин без ответа (норматив %s мин)!\n%s\nПозвоните гостю и отметьте на кассе.', age, r.l1, r.txt));
        end if;
      end if;
      if age >= r.l2 and not exists (select 1 from inbox_events where ref_id = r.id and action = 'esc2') then
        insert into inbox_events (kind, ref_id, venue_id, action, note) values (r.kind, r.id, r.venue_id, 'esc2', age || ' мин');
        if chat2 is not null then
          perform public.tg_send(chat2, format(E'🚨 ПРОСРОЧЕНА заявка: %s мин без ответа\n%s', age, r.txt));
        end if;
      end if;
    else
      -- не дозвонились больше 30 минут назад, заявка так и висит — одно напоминание на каждую попытку
      select max(created_at) into last_na from inbox_events where ref_id = r.id and action = 'no_answer';
      if last_na is not null and last_na < now() - interval '30 minutes'
         and not exists (select 1 from inbox_events where ref_id = r.id and action in ('retry', 'called') and created_at > last_na) then
        insert into inbox_events (kind, ref_id, venue_id, action) values (r.kind, r.id, r.venue_id, 'retry');
        if chat1 is not null then
          perform public.tg_send(chat1, format(E'🔁 Не дозвонились полчаса назад — наберите ещё раз:\n%s', r.txt));
        end if;
      end if;
    end if;
  end loop;
exception when others then
  raise warning 'inbox_sla_tick: %', sqlerrm;
end $$;

-- ---------- итог дня: 02:30 МСК ----------
create or replace function public.inbox_daily_report() returns void
language plpgsql security definer set search_path = public as $$
declare sw text; chat text; t0 timestamptz := now() - interval '24 hours'; msg text;
        rec record; lines text := '';
begin
  select value into sw from app_secrets where key = 'inbox_sla';
  if coalesce(sw, 'off') <> 'on' then return; end if;
  select value into chat from app_secrets where key in ('telegram_chat_id:founders', 'telegram_chat_id')
   order by length(key) desc limit 1;
  if chat is null then return; end if;

  for rec in
    with items as (
      select 'Брони' as k, id, created_at, status <> 'new' as handled,
             least(case when status <> 'new' then updated_at end,
                   (select min(created_at) from inbox_events e where e.ref_id = x.id and e.action in ('no_answer', 'called'))) as first_reply
        from reservations x where created_at >= t0
      union all
      select 'Доставка', id, created_at, status <> 'new',
             least(case when status <> 'new' then updated_at end,
                   (select min(created_at) from inbox_events e where e.ref_id = x.id and e.action in ('no_answer', 'called')))
        from orders x where created_at >= t0
      union all
      select 'Мероприятия', id, created_at, status <> 'new',
             least(case when status <> 'new' then updated_at end,
                   (select min(created_at) from inbox_events e where e.ref_id = x.id and e.action in ('no_answer', 'called')))
        from event_requests x where created_at >= t0
    )
    select k, count(*) as total, count(*) filter (where handled) as done,
           round(percentile_cont(0.5) within group (order by extract(epoch from first_reply - public.inbox_clock_start(created_at)) / 60)
                 filter (where first_reply is not null))::int as median_min,
           count(*) filter (where exists (select 1 from inbox_events e where e.ref_id = items.id and e.action = 'esc1')) as late
      from items group by k order by k
  loop
    lines := lines || format(E'\n%s: %s, обработано %s, ответ в среднем за %s мин, просрочено %s',
                             rec.k, rec.total, rec.done, coalesce(rec.median_min::text, '—'), rec.late);
  end loop;
  if lines = '' then lines := E'\nНовых заявок не было.'; end if;
  msg := '📋 Заявки за сутки' || lines;
  perform public.tg_send(chat, msg);
exception when others then
  raise warning 'inbox_daily_report: %', sqlerrm;
end $$;

revoke all on function public.pos_inbox(text, text) from public;
grant execute on function public.pos_inbox(text, text) to anon, authenticated;
revoke all on function public.pos_inbox_log(text, text, text, uuid, text, text, text) from public;
grant execute on function public.pos_inbox_log(text, text, text, uuid, text, text, text) to anon, authenticated;
revoke all on function public.inbox_sla_tick() from public, anon, authenticated;
revoke all on function public.inbox_daily_report() from public, anon, authenticated;
revoke all on function public.inbox_attempts(uuid) from public, anon;

select cron.unschedule('inbox-sla') where exists (select 1 from cron.job where jobname = 'inbox-sla');
select cron.schedule('inbox-sla', '* * * * *', $$select public.inbox_sla_tick()$$);
select cron.unschedule('inbox-daily') where exists (select 1 from cron.job where jobname = 'inbox-daily');
select cron.schedule('inbox-daily', '30 23 * * *', $$select public.inbox_daily_report()$$);
