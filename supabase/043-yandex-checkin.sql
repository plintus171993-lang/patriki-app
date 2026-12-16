-- =====================================================================
--  043 · Брони из Яндекса: «Гость пришёл?» на кассе + страховка 24 часов
--
--  Яндекс: статус брони нужно проставить за 24 ч от её начала, иначе бронь
--  закрывается как «гость был» и попадает в счёт (79 ₽ за гостя).
--
--  Как работает:
--   • Заказ открыт на столе брони → «пришёл» автоматически (как в 042).
--   • Через ask_after_min (30) минут после начала, если заказа нет, касса
--     спрашивает сотрудника: «✅ Пришёл / ❌ Не пришёл / ⏳ Опаздывает».
--       Пришёл     → done  → Яндексу CLIENT_CAME → FINISHED (платно);
--       Не пришёл  → noshow → Яндексу CANCELED guest_no_show (бесплатно);
--       Опаздывает → спросить снова через late_snooze_min (15) минут.
--   • Никто не ответил → авто «не пришёл» через noshow_after_min (теперь 120)
--     при свежем снимке кассы (касса на связи и на столе пусто).
--   • Страховка: бронь без итога через 3 ч и 12 ч после начала → сообщение
--     в Telegram точки и владельцу «отметьте в админке». Статус не ушёл в
--     Яндекс за 1 ч → сообщение.
--   • ya_month_report(месяц) — список «пришёл» для сверки счёта Яндекса.
-- =====================================================================
begin;

alter table public.reservations add column if not exists ya_ask_after   timestamptz;  -- «опаздывает» → спросить не раньше
alter table public.reservations add column if not exists ya_late_count  int not null default 0;
alter table public.reservations add column if not exists ya_remind_lvl  int not null default 0;  -- 1 = 3 ч, 2 = 12 ч
alter table public.reservations add column if not exists ya_push_alert  timestamptz;  -- когда сообщили о сбое отправки

alter table public.yandex_settings add column if not exists ask_after_min   int not null default 30;
alter table public.yandex_settings add column if not exists late_snooze_min int not null default 15;
update public.yandex_settings set noshow_after_min = 120 where id = 1 and noshow_after_min = 90;

-- ---------- раз в минуту: «пришёл» / «не пришёл» / страховка ----------
create or replace function public.ya_tick() returns jsonb
language plpgsql security definer set search_path = public as $$
declare s yandex_settings; snap jsonb; seen timestamptz; r reservations; came int := 0; noshow int := 0;
        reminded int := 0; hit boolean; head text;
begin
  select * into s from yandex_settings where id = 1;
  select data into snap from waiter_cache where key = 'pos_tables:' || s.venue_id;
  select updated_at into seen from waiter_cache where key = 'pos_seen:' || s.venue_id;

  for r in select * from reservations
           where source = 'yandex' and status = 'confirmed' and table_id is not null
             and starts_at between now() - interval '1 day' and now() + interval '45 minutes'
           for update skip locked loop
    -- на столе брони открыт заказ, начатый за 45 мин до … 120 мин после начала брони
    hit := snap is not null and exists (
      select 1 from jsonb_array_elements(case when jsonb_typeof(snap -> r.table_id) = 'array' then snap -> r.table_id else '[]' end) o
      where ((o->>'created')::timestamp at time zone 'Europe/Moscow')
            between r.starts_at - interval '45 minutes' and r.starts_at + interval '120 minutes');
    if hit then
      update reservations set status = 'done', came_at = now(), came_source = 'iiko', updated_at = now() where id = r.id;
      came := came + 1;
    elsif now() > r.starts_at + make_interval(mins => s.noshow_after_min)
          and (r.ya_ask_after is null or r.ya_ask_after <= now())          -- «опаздывает» — ждём ответа сотрудника
          and seen is not null and seen > now() - interval '10 minutes' then   -- касса на связи — снимок свежий
      update reservations set status = 'noshow', canceled_by = 'auto', updated_at = now(),
             staff_note = 'Нет заказа на столе ' || coalesce(r.table_label, '') || ', на кассе не ответили — гость не пришёл'
      where id = r.id;
      noshow := noshow + 1;
    end if;
  end loop;

  -- ручная отметка «Состоялась» в админке
  update reservations set came_at = coalesce(came_at, now()), came_source = coalesce(came_source, 'staff')
  where source = 'yandex' and status = 'done' and came_at is null;

  -- страховка 24 ч: бронь без итога через 3 ч и 12 ч после начала
  for r in select * from reservations
           where source = 'yandex' and status in ('new', 'confirmed')
             and ((ya_remind_lvl < 1 and starts_at < now() - interval '3 hours')
               or (ya_remind_lvl < 2 and starts_at < now() - interval '12 hours'))
             and starts_at > now() - interval '2 days'
           for update skip locked loop
    head := case when r.starts_at < now() - interval '12 hours'
      then '🚨 Бронь из Яндекса без итога 12 ч! До счёта осталось ' ||
           greatest(0, ceil(extract(epoch from (r.starts_at + interval '24 hours' - now())) / 3600))::int ||
           ' ч. Отметьте в админке «Состоялась» или «Не пришли»'
      else '⏰ Бронь из Яндекса без итога: гость пришёл? Отметьте в админке «Состоялась» или «Не пришли» (через 24 ч Яндекс посчитает «гость был»)' end;
    begin perform reservation_notify(r, head); exception when others then null; end;
    update reservations set ya_remind_lvl = case when r.starts_at < now() - interval '12 hours' then 2 else 1 end where id = r.id;
    reminded := reminded + 1;
  end loop;

  -- статус не уходит в Яндекс больше часа
  for r in select * from reservations
           where source = 'yandex' and ya_push_error is not null and ya_push_tries >= 6
             and (ya_push_alert is null or ya_push_alert < now() - interval '6 hours')
             and starts_at > now() - interval '7 days'
           for update skip locked loop
    begin perform reservation_notify(r, '⚠ Яндекс не принимает статус брони больше часа: ' || left(r.ya_push_error, 120)
      || '. Проверьте бронь в кабинете Яндекс Бронирований'); exception when others then null; end;
    update reservations set ya_push_alert = now() where id = r.id;
  end loop;

  return jsonb_build_object('came', came, 'noshow', noshow, 'reminded', reminded);
end $$;

-- ---------- касса: брони, по которым пора спросить «гость пришёл?» ----------
create or replace function public.pos_ya_checkins(p_key text, p_venue text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s yandex_settings;
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;
  select * into s from yandex_settings where id = 1;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', id, 'number', number, 'starts_at', starts_at, 'guests', guests, 'name', name, 'phone', phone,
      'comment', comment, 'table_id', table_id, 'table', table_label, 'duration_min', duration_min,
      'created_at', created_at, 'late_count', ya_late_count)
      order by starts_at)
    from reservations
    where venue_id = p_venue and source = 'yandex' and status = 'confirmed'
      and starts_at <= now() - make_interval(mins => s.ask_after_min)
      and starts_at > now() - interval '1 day'
      and (ya_ask_after is null or ya_ask_after <= now())), '[]'::jsonb);
end $$;

-- касса: ответ сотрудника. p_answer = came | noshow | late
create or replace function public.pos_ya_checkin(p_key text, p_venue text, p_id uuid, p_answer text, p_staff text default '')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare r reservations; s yandex_settings; who text := nullif(left(coalesce(p_staff, ''), 80), '');
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;
  select * into s from yandex_settings where id = 1;
  select * into r from reservations where id = p_id and venue_id = p_venue and source = 'yandex' for update;
  if not found then raise exception 'Бронь не найдена'; end if;
  if r.status = 'done' and p_answer = 'came' then return jsonb_build_object('ok', true, 'status', r.status); end if;
  if r.status <> 'confirmed' then raise exception 'Бронь уже закрыта (статус: %)', r.status; end if;

  if p_answer = 'came' then
    update reservations set status = 'done', came_at = now(), came_source = 'staff', updated_at = now(),
           handled_by = coalesce(who, handled_by)
    where id = p_id returning * into r;
  elsif p_answer = 'noshow' then
    update reservations set status = 'noshow', canceled_by = 'staff', updated_at = now(),
           handled_by = coalesce(who, handled_by),
           staff_note = 'Гость не пришёл — отмечено на кассе' || coalesce(' (' || who || ')', '')
    where id = p_id returning * into r;
    begin perform reservation_notify(r, '🚫 Гость из Яндекса не пришёл — бронь снята на кассе'); exception when others then null; end;
  elsif p_answer = 'late' then
    update reservations set ya_ask_after = now() + make_interval(mins => s.late_snooze_min),
           ya_late_count = ya_late_count + 1, updated_at = now()
    where id = p_id returning * into r;
  else
    raise exception 'Неизвестный ответ: %', p_answer;
  end if;
  return jsonb_build_object('ok', true, 'status', r.status, 'ask_after', r.ya_ask_after);
end $$;

-- ---------- сверка счёта Яндекса за месяц ----------
create or replace function public.ya_month_report(p_month date default date_trunc('month', now() - interval '1 month')::date)
returns table(number bigint, starts_at timestamptz, guests int, name text, table_label text, status text,
              ya_pushed text, came_source text, yandex_id text)
language sql stable security definer set search_path = public as $$
  select r.number, r.starts_at, r.guests, r.name, r.table_label, r.status, r.ya_pushed, r.came_source, r.yandex_id
  from reservations r
  where r.source = 'yandex'
    and (r.starts_at at time zone 'Europe/Moscow') >= date_trunc('month', p_month)
    and (r.starts_at at time zone 'Europe/Moscow') <  date_trunc('month', p_month) + interval '1 month'
  order by r.starts_at;
$$;

revoke all on function public.ya_tick(), public.ya_month_report(date) from public, anon, authenticated;
grant execute on function public.ya_tick(), public.ya_month_report(date) to service_role;
revoke all on function public.pos_ya_checkins(text, text), public.pos_ya_checkin(text, text, uuid, text, text) from public;
grant execute on function public.pos_ya_checkins(text, text), public.pos_ya_checkin(text, text, uuid, text, text) to anon, authenticated;

commit;
