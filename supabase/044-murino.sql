-- 044 — Мурино: отдельная Telegram-группа, отчёты по своей кассе, праздничные часы брони (31.12.2026)

-- 1) Отзывы гостей — в тему «Акция, Отзывы» группы своей точки (telegram_chat_id:feedback:<точка>),
--    если её нет — как раньше, в telegram_chat_id:<точка>.
do $do$
declare d text; o text := $o$select value into venue_chat from public.app_secrets where key = 'telegram_chat_id:' || f.venue_id;$o$;
begin
  d := pg_get_functiondef('public.feedback_notify(public.feedback)'::regprocedure);
  if position(o in d) > 0 then
    execute replace(d, o, $n$venue_chat := public.venue_tg_chat(f.venue_id, 'feedback');$n$);
  elsif position('venue_tg_chat(f.venue_id' in d) = 0 then raise exception 'feedback_notify: другой текст функции';
  end if;
end $do$;

-- 2) Бронь: 31.12.2026 оба паба закрыты, 1.01.2027 — с 16:00
do $do$
declare d text; o text := $o$  g := coalesce((p->>'guests')::int, 0);$o$;
begin
  d := pg_get_functiondef('public.place_reservation(jsonb)'::regprocedure);
  if position('праздничные часы' in d) > 0 then return; end if;
  if position(o in d) = 0 then raise exception 'place_reservation: другой текст функции'; end if;
  execute replace(d, o, $n$  -- праздничные часы 2026/27
  if ts >= '2026-12-31 12:00+03' and ts < '2027-01-01 12:00+03' then raise exception '31 декабря паб закрыт. Ждём вас 1 января с 16:00'; end if;
  if ts >= '2027-01-01 12:00+03' and ts < '2027-01-01 16:00+03' then raise exception '1 января паб открывается в 16:00 — выберите время позже'; end if;
$n$ || o);
end $do$;

-- 3) Отчёты и выручка Мурино по расписанию. Пока в app_secrets нет iiko_server_url:murino, функции молча пропускают запуск.
do $do$
declare r record; body_new text;
begin
  for r in select jobname, schedule, command from cron.job where jobname in ('shift-report-daily', 'lunch-report-weekdays', 'crm-sync-hourly') loop
    body_new := case r.jobname
      when 'shift-report-daily' then replace(r.command, '{"action":"send"}', '{"action":"send","venue":"murino"}')
      when 'lunch-report-weekdays' then replace(r.command, '{"action":"lunch"}', '{"action":"lunch","venue":"murino"}')
      else replace(r.command, $a$'venue','petrogradka'$a$, $a$'venue','murino','trigger','cron'$a$) end;
    if body_new = r.command then raise exception 'cron %: другой текст задания', r.jobname; end if;
    perform cron.schedule(r.jobname || '-murino', case r.jobname when 'crm-sync-hourly' then '10 * * * *' else r.schedule end, body_new);
  end loop;
end $do$;
