-- =====================================================================
--  042 · Брони из Яндекс Еды «Бронирования» (тариф «Кастом», Eats reservation API 1.0.3)
--
--  Брони Яндекса пишутся в ту же таблицу reservations (source = 'yandex'), что и брони
--  из приложения и с сайта: видны в админке, в Telegram и на кассе.
--
--  Как работает:
--   • Яндекс каждые 5 минут спрашивает свободное время на 30 дней (функция yandex → ya_slots);
--     отдаём только столы из yandex_settings.table_ids (схема залов — из кассы, waiter_cache pos_layout).
--   • Бронь Яндекса (ya_create) сразу подтверждается (auto_approve) на свободный стол.
--     Касса (плагин 2.4) показывает окно «Бронь из Яндекса», ставит резерв iiko на этот стол
--     и отмечает «сотрудники видели» (pos_ya_ack). Можно отклонить.
--   • «Гость пришёл» — автоматически: на столе брони открыт заказ iiko (снимок кассы pos_tables)
--     в окне −45…+120 минут от начала брони. Нет заказа через noshow_after_min после начала → «не пришёл».
--     Вручную — кнопки «Состоялась» / «Не пришли» в админке (set_reservation_status).
--   • Статусы уходят в Яндекс функцией yandex (cron раз в минуту):
--       confirmed → APPROVED; done → CLIENT_CAME, после окончания брони → FINISHED (платный);
--       noshow → CANCELED guest_no_show (бесплатно); declined → CANCELED other; cancelled → CANCELED guest_cancelled.
--  Можно запускать повторно.
-- =====================================================================

begin;

-- ---------- поля в reservations ----------
alter table public.reservations add column if not exists source        text not null default 'app';
alter table public.reservations add column if not exists yandex_id     text;
alter table public.reservations add column if not exists duration_min  int;
alter table public.reservations add column if not exists table_id      text;   -- id стола iiko
alter table public.reservations add column if not exists table_label   text;
alter table public.reservations add column if not exists staff_ack_at  timestamptz;  -- касса показала бронь сотрудникам
alter table public.reservations add column if not exists came_at       timestamptz;
alter table public.reservations add column if not exists came_source   text;   -- iiko | staff
alter table public.reservations add column if not exists canceled_by   text;   -- yandex | staff | auto
alter table public.reservations add column if not exists ya_pushed     text;   -- последний статус, принятый Яндексом
alter table public.reservations add column if not exists ya_push_error text;
alter table public.reservations add column if not exists ya_push_tries int not null default 0;
alter table public.reservations add column if not exists ya_next_try   timestamptz;

create unique index if not exists reservations_yandex_id on public.reservations (yandex_id) where yandex_id is not null;
create index if not exists reservations_table_time on public.reservations (table_id, starts_at) where table_id is not null;
create index if not exists reservations_yandex_open on public.reservations (status, starts_at) where source = 'yandex';

-- ---------- настройки ----------
create table if not exists public.yandex_settings (
  id                    int primary key default 1 check (id = 1),
  enabled               boolean not null default false,           -- главный выключатель: false → свободных слотов нет
  place_id              text not null default 'patriki-petrogradka', -- Partner Reservation Place ID (сообщаем Яндексу)
  venue_id              text not null default 'petrogradka',
  table_ids             text[] not null default '{}',             -- id столов iiko, которые отдаём Яндексу
  table_seats           jsonb not null default '{}',              -- {"<id стола>": мест} — в iiko у столов места не указаны
  hours                 jsonb not null default '{"1":["12:00","02:00"],"2":["12:00","02:00"],"3":["12:00","02:00"],"4":["12:00","02:00"],"5":["12:00","04:00"],"6":["12:00","04:00"],"7":["12:00","02:00"]}',
  closed_dates          date[] not null default '{}',             -- дни, когда брони не берём (31.12 и т.п.)
  step_min              int not null default 30,
  lead_min              int not null default 60,                  -- не раньше чем через N минут
  last_before_close_min int not null default 60,                  -- бронь должна закончиться за N минут до закрытия
  default_duration_min  int not null default 120,
  auto_approve          boolean not null default true,
  noshow_after_min      int not null default 90,                  -- без заказа на столе N минут после начала → «не пришёл»
  updated_at            timestamptz not null default now()
);
insert into public.yandex_settings (id) values (1) on conflict do nothing;
alter table public.yandex_settings add column if not exists table_seats jsonb not null default '{}';

-- журнал обмена с Яндексом (споры и сверка счетов)
create table if not exists public.yandex_log (
  id        bigserial primary key,
  at        timestamptz not null default now(),
  direction text not null,          -- in: Яндекс → мы; out: мы → Яндекс
  method    text, path text, status int,
  body      jsonb, response jsonb
);
create index if not exists yandex_log_at on public.yandex_log (at);

alter table public.yandex_settings enable row level security;
alter table public.yandex_log enable row level security;
revoke all on public.yandex_settings, public.yandex_log from anon, authenticated;
drop policy if exists "yandex settings owner" on public.yandex_settings;
create policy "yandex settings owner" on public.yandex_settings for select to authenticated using (public.is_owner());

-- ---------- столы для Яндекса (из снимка кассы) ----------
create or replace function public.ya_tables() returns jsonb
language sql stable security definer set search_path = public as $$
  with s as (select * from yandex_settings where id = 1),
  lay as (
    select sec->>'id' as hall_id, sec->>'name' as hall_name, t->>'id' as id, t->>'name' as name,
           coalesce((s.table_seats->>(t->>'id'))::int, nullif(nullif(t->>'seats', '')::int, 0), 4) as seats
    from s, waiter_cache c, jsonb_array_elements(c.data) sec, jsonb_array_elements(sec->'tables') t
    where c.key = 'pos_layout:' || s.venue_id
  )
  select jsonb_build_object(
    'tables', coalesce((select jsonb_agg(jsonb_build_object(
        'id', l.id, 'name', l.name, 'hall_id', l.hall_id, 'is_available', s.enabled,
        'guests_capacity', jsonb_build_object('min', 1, 'max', greatest(l.seats, 1)))
        order by l.hall_name, l.name)
      from lay l, s where l.id = any(s.table_ids)), '[]'),
    'halls', coalesce((select jsonb_agg(distinct jsonb_build_object('id', l.hall_id, 'name', l.hall_name, 'is_available', s.enabled))
      from lay l, s where l.id = any(s.table_ids)), '[]'));
$$;

-- занят ли стол в интервале (любые брони: Яндекс, сайт, приложение)
create or replace function public.ya_table_busy(p_table text, p_from timestamptz, p_to timestamptz, p_except uuid default null) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from reservations r
    where r.table_id = p_table and r.status in ('new', 'confirmed', 'done')
      and r.id is distinct from p_except
      and tstzrange(r.starts_at, r.starts_at + make_interval(mins => coalesce(r.duration_min, 120))) && tstzrange(p_from, p_to));
$$;

-- рабочие интервалы на день (МСК): [открытие, закрытие), закрытие после полуночи — на следующий день
create or replace function public.ya_day_window(p_day date, out w_from timestamptz, out w_to timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare s yandex_settings; h jsonb; o time; c time;
begin
  select * into s from yandex_settings where id = 1;
  if p_day = any(s.closed_dates) then return; end if;
  h := s.hours -> extract(isodow from p_day)::text;
  if h is null or jsonb_array_length(h) < 2 then return; end if;
  o := (h->>0)::time; c := (h->>1)::time;
  w_from := (p_day + o) at time zone 'Europe/Moscow';
  w_to   := ((case when c <= o then p_day + 1 else p_day end) + c) at time zone 'Europe/Moscow';
end $$;

-- свободные слоты: {slots:[{from, table_ids}], tables:[…]}
create or replace function public.ya_slots(p_date date, p_days int, p_duration int) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s yandex_settings; tabs jsonb; d date; w record; t timestamptz; fin timestamptz;
        free text[]; slots jsonb := '[]'; tid text; dur interval;
begin
  select * into s from yandex_settings where id = 1;
  tabs := ya_tables() -> 'tables';
  if not s.enabled or jsonb_array_length(tabs) = 0 then
    return jsonb_build_object('slots', '[]'::jsonb, 'tables', '[]'::jsonb);
  end if;
  dur := make_interval(mins => greatest(coalesce(p_duration, s.default_duration_min), 15));
  for d in select generate_series(p_date, p_date + least(greatest(p_days, 1), 60) - 1, interval '1 day')::date loop
    select * into w from ya_day_window(d);
    continue when w.w_from is null;
    t := greatest(w.w_from, now() + make_interval(mins => s.lead_min));
    -- выравнивание на шаг сетки от открытия
    t := w.w_from + make_interval(mins => (ceil(extract(epoch from (t - w.w_from)) / 60 / s.step_min) * s.step_min)::int);
    fin := w.w_to - make_interval(mins => s.last_before_close_min);
    while t + dur <= fin loop
      free := '{}';
      for tid in select x->>'id' from jsonb_array_elements(tabs) x loop
        if not ya_table_busy(tid, t, t + dur) then free := free || tid; end if;
      end loop;
      if cardinality(free) > 0 then
        slots := slots || jsonb_build_object('from', to_char(t at time zone 'Europe/Moscow', 'YYYY-MM-DD"T"HH24:MI:SS"+03:00"'), 'table_ids', to_jsonb(free));
      end if;
      t := t + make_interval(mins => s.step_min);
    end loop;
  end loop;
  return jsonb_build_object('slots', slots, 'tables', (
    select coalesce(jsonb_agg(jsonb_build_object('id', x->>'id', 'name', x->>'name', 'hall_id', x->>'hall_id', 'guests_capacity', x->'guests_capacity')), '[]')
    from jsonb_array_elements(tabs) x));
end $$;

-- статус брони для Яндекса
create or replace function public.ya_status(r public.reservations) returns text
language sql stable as $$
  select case r.status
    when 'new' then 'CREATED'
    when 'confirmed' then 'APPROVED'
    when 'done' then case when now() >= r.starts_at + make_interval(mins => coalesce(r.duration_min, 120)) then 'FINISHED' else 'CLIENT_CAME' end
    else 'CANCELED' end;
$$;

create or replace function public.ya_cancel_reason(r public.reservations) returns text
language sql stable as $$
  select case r.status when 'noshow' then 'guest_no_show' when 'cancelled' then 'guest_cancelled'
                       when 'declined' then 'other' else null end;
$$;

create or replace function public.ya_reservation_json(r public.reservations) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'id', r.id::text, 'status', ya_status(r),
    'table_ids', case when r.table_id is not null then jsonb_build_array(r.table_id) end,
    'cancellation', case when r.status in ('noshow','cancelled','declined') then jsonb_build_object(
        'reason_code', ya_cancel_reason(r),
        'comment', case r.status when 'declined' then coalesce(nullif(r.staff_note, ''), 'Отклонено заведением') end) end));
$$;

-- ---------- создание брони Яндекса ----------
-- p: тело CreateReservation (reservation.*). Ответ: {reservation_id} или {error, message}.
create or replace function public.ya_create(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s yandex_settings; r reservations; ex reservations; yid text; ts timestamptz; dur int; g int;
        nm text; ph text; tid text; tlabel text; tabs jsonb;
begin
  yid := nullif(trim(p->>'yandex_reservation_id'), '');
  if yid is null then return jsonb_build_object('error', 'openapi_validation_request_error', 'message', 'нет yandex_reservation_id'); end if;

  perform pg_advisory_xact_lock(hashtextextended('ya-create', 0));   -- брони создаются строго по очереди

  select * into ex from reservations where yandex_id = yid;
  if found then return jsonb_build_object('reservation_id', ex.id::text); end if;   -- повтор запроса

  select * into s from yandex_settings where id = 1;
  if p->>'reservation_place_id' is distinct from s.place_id then
    return jsonb_build_object('error', 'reservation_place_id_not_found', 'message', 'неизвестное заведение');
  end if;
  if not s.enabled then return jsonb_build_object('error', 'no_available_places', 'message', 'приём броней выключен'); end if;

  begin
    ts := (p->'time_interval'->>'from')::timestamptz;
    dur := coalesce((p->'time_interval'->>'duration_minutes')::int, s.default_duration_min);
    g := (p->>'persons_count')::int;
  exception when others then
    return jsonb_build_object('error', 'openapi_validation_request_error', 'message', 'неверное время или число гостей');
  end;
  if ts is null or g is null or g < 1 or g > 100 or dur < 15 or dur > 720 then
    return jsonb_build_object('error', 'openapi_validation_request_error', 'message', 'неверное время или число гостей');
  end if;
  nm := left(coalesce(nullif(trim(p->'guest'->>'name'), ''), 'Гость Яндекса'), 80);
  ph := coalesce(p->'guest'->'phone'->>'number', '');
  if ph <> '' and ph !~ '^\+\d{11}$' then return jsonb_build_object('error', 'invalid_phone', 'message', 'неверный телефон'); end if;

  -- самый маленький подходящий свободный стол из отданных Яндексу
  tabs := ya_tables() -> 'tables';
  select x->>'id', x->>'name' into tid, tlabel
  from jsonb_array_elements(tabs) x
  where (x->'guests_capacity'->>'max')::int >= g
    and not ya_table_busy(x->>'id', ts, ts + make_interval(mins => dur))
  order by (x->'guests_capacity'->>'max')::int, x->>'name'
  limit 1;
  if tid is null then return jsonb_build_object('error', 'no_available_places', 'message', 'нет свободных столов на это время'); end if;

  insert into reservations (user_id, venue_id, starts_at, guests, name, phone, comment, source, yandex_id, duration_min,
                            table_id, table_label, status, handled_at, handled_by, staff_note)
  values (null, s.venue_id, ts, g, nm, ph, left(coalesce(p->>'comment', ''), 300), 'yandex', yid, dur,
          tid, tlabel, case when s.auto_approve then 'confirmed' else 'new' end,
          case when s.auto_approve then now() end, case when s.auto_approve then 'Яндекс (автоматически)' end,
          'Бронь из Яндекса')
  returning * into r;

  begin
    perform reservation_notify(r, '📲 Бронь из Яндекса' || coalesce(' · ' || tlabel, ''));
  exception when others then null;
  end;
  return jsonb_build_object('reservation_id', r.id::text);
end $$;

create or replace function public.ya_get(p_id text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r reservations;
begin
  select * into r from reservations where id::text = p_id and source = 'yandex';
  if not found then return jsonb_build_object('error', 'reservation_not_found', 'message', 'бронь не найдена'); end if;
  return jsonb_build_object('reservation', ya_reservation_json(r));
end $$;

-- отмена со стороны Яндекса (гость отменил или перенёс)
create or replace function public.ya_cancel(p_id text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r reservations;
begin
  select * into r from reservations where id::text = p_id and source = 'yandex' for update;
  if not found then return jsonb_build_object('error', 'reservation_not_found', 'message', 'бронь не найдена'); end if;
  if r.status in ('new', 'confirmed') then
    update reservations set status = 'cancelled', canceled_by = 'yandex', ya_pushed = 'CANCELED', updated_at = now()
    where id = r.id returning * into r;
    begin perform reservation_notify(r, '❌ Яндекс: гость отменил бронь'); exception when others then null; end;
  end if;
  return '{}'::jsonb;
end $$;

-- ---------- раз в минуту: «пришёл» / «не пришёл» ----------
create or replace function public.ya_tick() returns jsonb
language plpgsql security definer set search_path = public as $$
declare s yandex_settings; snap jsonb; seen timestamptz; r reservations; came int := 0; noshow int := 0; hit boolean;
begin
  select * into s from yandex_settings where id = 1;
  select data, updated_at into snap, seen from waiter_cache where key = 'pos_tables:' || s.venue_id;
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
          and seen is not null and seen > now() - interval '10 minutes' then   -- касса на связи — снимок свежий
      update reservations set status = 'noshow', canceled_by = 'auto', updated_at = now(),
             staff_note = 'Нет заказа на столе ' || coalesce(r.table_label, '') || ' — гость не пришёл'
      where id = r.id;
      noshow := noshow + 1;
    end if;
  end loop;
  -- ручная отметка «Состоялась» в админке
  update reservations set came_at = coalesce(came_at, now()), came_source = coalesce(came_source, 'staff')
  where source = 'yandex' and status = 'done' and came_at is null;
  return jsonb_build_object('came', came, 'noshow', noshow);
end $$;

-- ---------- касса: брони Яндекса, о которых надо сказать сотрудникам ----------
create or replace function public.pos_ya_notices(p_key text, p_venue text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', id, 'number', number, 'starts_at', starts_at, 'guests', guests, 'name', name, 'phone', phone,
      'comment', comment, 'table_id', table_id, 'table', table_label, 'duration_min', duration_min, 'created_at', created_at)
      order by created_at)
    from reservations
    where venue_id = p_venue and source = 'yandex' and status = 'confirmed' and staff_ack_at is null
      and starts_at > now() - interval '3 hours'), '[]'::jsonb);
end $$;

-- касса: «понятно» (резерв iiko поставлен) или «отклонить»
create or replace function public.pos_ya_ack(p_key text, p_venue text, p_id uuid, p_decision text,
                                             p_staff text default '', p_iiko_reserve_id text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r reservations;
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;
  select * into r from reservations where id = p_id and venue_id = p_venue and source = 'yandex' for update;
  if not found then raise exception 'Бронь не найдена'; end if;
  if r.status <> 'confirmed' then raise exception 'Бронь уже отменена или закрыта'; end if;
  if p_decision = 'decline' then
    update reservations set status = 'declined', canceled_by = 'staff', staff_ack_at = now(), updated_at = now(),
           handled_by = left(coalesce(p_staff, ''), 80), staff_note = 'Отклонено на кассе'
    where id = p_id returning * into r;
    begin perform reservation_notify(r, '❌ Бронь из Яндекса отклонена на кассе'); exception when others then null; end;
  else
    update reservations set staff_ack_at = now(), updated_at = now(),
           handled_by = coalesce(nullif(left(coalesce(p_staff, ''), 80), ''), handled_by),
           iiko_reserve_id = coalesce(left(p_iiko_reserve_id, 64), iiko_reserve_id)
    where id = p_id returning * into r;
  end if;
  return jsonb_build_object('ok', true, 'status', r.status);
end $$;

-- ---------- права ----------
revoke all on function public.ya_tables(), public.ya_table_busy(text, timestamptz, timestamptz, uuid), public.ya_day_window(date),
  public.ya_slots(date, int, int), public.ya_status(public.reservations), public.ya_cancel_reason(public.reservations),
  public.ya_reservation_json(public.reservations), public.ya_create(jsonb), public.ya_get(text), public.ya_cancel(text),
  public.ya_tick() from public, anon, authenticated;
grant execute on function public.ya_tables(), public.ya_slots(date, int, int), public.ya_create(jsonb), public.ya_get(text),
  public.ya_cancel(text), public.ya_tick() to service_role;
revoke all on function public.pos_ya_notices(text, text), public.pos_ya_ack(text, text, uuid, text, text, text) from public;
grant execute on function public.pos_ya_notices(text, text), public.pos_ya_ack(text, text, uuid, text, text, text) to anon, authenticated;

commit;

-- =====================================================================
--  ПОСЛЕ применения (вручную, значения не хранить в репозитории):
--  1) Ключи:
--     insert into app_secrets(key, value) values
--       ('yandex_pull_client_id', '<наш client_id для Яндекса>'),
--       ('yandex_pull_client_secret', '<наш секрет для Яндекса, 40+ символов>'),
--       ('yandex_token_key', '<случайная строка 40+ символов — подпись наших токенов>'),
--       ('yandex_push_client_id', '<client_id от Яндекса>'),
--       ('yandex_push_client_secret', '<client_secret от Яндекса>'),
--       ('yandex_push_base', 'https://dc-partner.eda.yandex.net'),
--       ('yandex_cron_key', '<случайная строка>')
--     on conflict (key) do update set value = excluded.value;
--  2) Столы для Яндекса (id — из waiter_cache 'pos_layout:petrogradka'):
--     select sec->>'name' hall, t->>'name' tbl, t->>'seats' seats, t->>'id' id
--       from waiter_cache, jsonb_array_elements(data) sec, jsonb_array_elements(sec->'tables') t where key = 'pos_layout:petrogradka';
--     update yandex_settings set table_ids = array['<id>', '<id>'], table_seats = '{"<id>": 2, "<id>": 4}', enabled = true;
--  3) Cron раз в минуту:
--     select cron.schedule('yandex-tick', '* * * * *', $c$
--       select net.http_post(url := 'http://api-gw:8000/functions/v1/yandex/cron/tick',
--         headers := jsonb_build_object('Content-Type', 'application/json',
--                    'x-cron-key', (select value from public.app_secrets where key = 'yandex_cron_key')),
--         body := '{}'::jsonb, timeout_milliseconds := 25000);
--     $c$);
-- =====================================================================
