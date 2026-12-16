-- 043: уведомления в Telegram без персональных данных гостей (решение владельца 16.12.2026).
-- В Telegram уходят: номер, заведение, время, состав, сумма, оплата, улица доставки (без дома и квартиры),
-- пометка «есть комментарий». Имя, телефон, полный адрес и комментарий — только в админке по номеру.
-- Откат: функции из резервной копии /root/tg-no-pd/before.sql на сервере.

-- улица без дома, корпуса и квартиры: «Петроградская наб., 8, кв. 12» → «Петроградская наб.»
create or replace function public.tg_street(p text) returns text
language sql immutable set search_path = public as $$
  select nullif(btrim(regexp_replace(regexp_replace(coalesce(p, ''), '\s*(,|\s)\s*(д\.?|дом|кв\.?|корп\.?|к\.|стр\.?|лит\.?)?\s*\d.*$', '', 'i'), '[\s,]+$', ''), ' ,'), '')
$$;

create or replace function public.order_tg_text(o orders, p_head text)
returns text language plpgsql stable security definer set search_path to 'public' as $function$
declare msg text; vn text; line jsonb; pay_text text; street text;
begin
  select name into vn from public.venues where id = o.venue_id;
  pay_text := case o.payment when 'cash' then 'наличные' when 'online' then '💳 ОПЛАЧЕН ОНЛАЙН (заблокировано)' else 'карта курьеру' end;
  msg := format(E'%s №%s\n📍 %s\n%s\n\n', p_head, o.number, upper(coalesce(vn, o.venue_id)), o.when_text);
  for line in select * from jsonb_array_elements(o.items) loop
    msg := msg || format(E'• %s × %s = %s ₽\n', line->>'name', line->>'qty', (line->>'price')::int * (line->>'qty')::int);
  end loop;
  street := public.tg_street(o.address);
  msg := msg || format(E'\nИтого: %s ₽ (%s)', o.total, pay_text);
  if street is not null then msg := msg || E'\n🚚 ' || street; end if;
  if coalesce(o.comment, '') <> '' then msg := msg || E'\n💬 есть комментарий'; end if;
  msg := msg || E'\n👤 Имя, телефон и адрес — в админке по номеру заказа';
  return msg;
end $function$;

create or replace function public.reservation_tg_text(r reservations, p_head text)
returns text language sql stable security definer set search_path to 'public' as $function$
  select format(E'%s №%s\n📍 %s\n🗓 %s\n👥 %s чел.%s%s\n👤 Имя и телефон — в админке по номеру брони',
    p_head, r.number, upper(coalesce((select name from public.venues where id = r.venue_id), r.venue_id)),
    to_char(r.starts_at at time zone 'Europe/Moscow', 'DD.MM.YYYY, HH24:MI'), r.guests,
    case when coalesce(r.comment, '') <> '' then E'\n💬 есть комментарий' else '' end,
    case when r.deposit > 0 then format(E'\nДепозит: %s ₽ (%s)', r.deposit, r.payment_status) else '' end);
$function$;

create or replace function public.feedback_tg_text(f feedback)
returns text language sql stable security definer set search_path to 'public' as $function$
  select format(E'%s №%s\n📍 %s\n%s%s\n\n%s%s%s',
    case f.kind when 'complaint' then '🔴 Обращение (жалоба)' when 'idea' then '💡 Обращение (предложение)'
                when 'thanks' then '🙏 Обращение (благодарность)' else '⭐ Отзыв' end,
    f.number,
    coalesce((select name from public.venues where id = f.venue_id), 'заведение не указано'),
    case when f.rating is not null then repeat('★', f.rating) || repeat('☆', 5 - f.rating) else '' end,
    case when f.order_number is not null then E'\nЗаказ №' || f.order_number else '' end,
    f.text,
    case when f.wants_call then E'\n\n📞 Просит перезвонить — телефон в админке' else '' end,
    case when f.kind <> 'review' then E'\n\n↩️ Ответьте на это сообщение (Reply) — гость увидит ответ в приложении.' else '' end);
$function$;

create or replace function public.event_request_notify(r event_requests, p_head text)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare venue_chat text; owner_chat text; msg text;
begin
  msg := format(E'%s №%s · %s\n📍 %s\n🗓 %s\n👥 %s\n%s%s%s👤 Имя и телефон — в админке (вкладка «Сайт»)',
    p_head, r.number, public.event_kind_ru(r.kind),
    coalesce(upper((select name from public.venues where id = r.venue_id)), 'Паб не выбран'),
    coalesce(to_char(r.event_date, 'DD.MM.YYYY'), 'дата не выбрана'),
    coalesce(r.guests::text || ' гостей', 'гостей не указано'),
    case when r.format <> '' then 'Формат: ' || r.format || E'\n' else '' end,
    case when r.budget <> '' then 'Бюджет: ' || r.budget || E'\n' else '' end,
    case when coalesce(r.comment, '') <> '' then E'💬 есть пожелания\n' else '' end);
  if r.venue_id is not null then select value into venue_chat from public.app_secrets where key = 'telegram_chat_id:' || r.venue_id; end if;
  select value into owner_chat from public.app_secrets where key = 'telegram_chat_id';
  if venue_chat is not null then perform public.tg_send(venue_chat, msg); end if;
  if owner_chat is not null and owner_chat is distinct from venue_chat then perform public.tg_send(owner_chat, msg); end if;
exception when others then null;
end $function$;

create or replace function public.loyalty_alert(p_res jsonb, p_amount integer, p_source text, p_venue text)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare c public.loyalty_settings := public.loyalty_cfg(); chat text; who text; pts int; red int; reasons text[] := '{}';
begin
  pts := coalesce((p_res->>'points')::int, 0);
  red := coalesce((p_res->>'redeemed')::int, 0);
  if p_source = 'venue' and p_amount >= c.manual_alert_amount then reasons := reasons || format('ручной чек на %s ₽ (без проверки по iiko)', p_amount); end if;
  if pts >= c.alert_points then reasons := reasons || format('начислено %s баллов', pts); end if;
  if red >= c.alert_points then reasons := reasons || format('списано %s баллов', red); end if;
  if cardinality(reasons) = 0 then return; end if;
  select value into chat from public.app_secrets where key = 'telegram_chat_id';
  if chat is null then return; end if;
  select nullif(name, '') into who from public.admins where user_id = auth.uid();
  perform public.tg_send(chat, format(E'🔔 Баллы: %s\nЧек: %s ₽ · +%s / −%s · %s\n%s\n👤 Гость — в админке («Баллы»)',
    array_to_string(reasons, ', '), p_amount, pts, red,
    coalesce((select name from public.venues where id = p_venue), p_venue, ''),
    case p_source when 'venue' then 'Касса · QR в админке' || coalesce(', сотрудник: ' || who, '') else 'касса iiko' end));
exception when others then null;
end $function$;

create or replace function public.pk_send_sms(event jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare ph text := event->'user'->>'phone'; code text := event->'sms'->>'otp'; chat text;
begin
  ph := coalesce(nullif(event->'user'->>'phone_change', ''), nullif(event->'sms'->>'phone', ''), ph);
  insert into public.sms_outbox (phone, otp) values (coalesce(ph, ''), coalesce(code, ''));
  delete from public.sms_outbox where created_at < now() - interval '1 day';
  select value into chat from public.app_secrets where key = 'telegram_chat_id';
  if chat is not null then perform public.tg_send(chat, '🔑 Запрошен код входа по SMS — код в админке'); end if;
  return '{}'::jsonb;
end $function$;
