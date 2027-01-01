-- 046: стоп-лист кассы для приложения официантов (плагин 2.6 шлёт его в p_tables._stop).
-- Накатывать ДО плагина 2.6; со старым плагином работает без изменений.
create or replace function public.pos_poll(p_key text, p_venue text, p_tables jsonb default null,
                                           p_menu jsonb default null, p_version text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v text := coalesce(nullif(p_venue, ''), 'petrogradka'); t jsonb := p_tables; lay jsonb; stp jsonb;
        stale timestamptz := now() - interval '3 minutes'; ids uuid[]; res jsonb;
begin
  if not public.pos_key_ok(p_key) then raise exception 'Неверный ключ кассы'; end if;

  -- пульс кассы и снимок открытых заказов по столам
  insert into waiter_cache(key, data, updated_at)
  values ('pos_seen:' || v, jsonb_build_object('at', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'), 'version', p_version), now())
  on conflict (key) do update set data = excluded.data, updated_at = excluded.updated_at;

  if t is not null and jsonb_typeof(t) = 'object' then
    lay := t -> '_layout';
    t := t - '_layout';
    stp := t -> '_stop'; -- плагин 2.6: стоп-лист кассы, пустой массив = стопов нет
    t := t - '_stop';
    if stp is not null and jsonb_typeof(stp) = 'array' then
      insert into waiter_cache(key, data, updated_at) values ('pos_stop:' || v, stp, now())
      on conflict (key) do update set data = excluded.data, updated_at = excluded.updated_at;
    end if;
    if lay is not null and jsonb_typeof(lay) = 'array' and jsonb_array_length(lay) > 0 then
      insert into waiter_cache(key, data, updated_at) values ('pos_layout:' || v, lay, now())
      on conflict (key) do update set data = excluded.data, updated_at = excluded.updated_at;
    end if;
    insert into waiter_cache(key, data, updated_at) values ('pos_tables:' || v, t, now())
    on conflict (key) do update set data = excluded.data, updated_at = excluded.updated_at;
  end if;

  if p_menu is not null and jsonb_typeof(p_menu -> 'groups') = 'array' and jsonb_array_length(p_menu -> 'groups') > 0 then
    insert into waiter_cache(key, data, updated_at) values ('pos_menu:' || v, p_menu, now())
    on conflict (key) do update set data = excluded.data, updated_at = excluded.updated_at;
  end if;

  -- новые заказы официантов (и «взятые» больше 3 минут назад — касса могла перезапуститься)
  select array_agg(id order by created_at) into ids from (
    select id, created_at from waiter_orders
    where venue = v and (status = 'queued' or (status = 'taken' and taken_at < stale))
      and created_at >= now() - interval '6 hours'
    order by created_at limit 20
    for update skip locked
  ) q;

  if ids is null then return jsonb_build_object('orders', '[]'::jsonb); end if;

  update waiter_orders set status = 'taken', taken_at = now(), updated_at = now() where id = any(ids);

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', w.id, 'tableId', w.table_id, 'table', w.table_label, 'guests', w.guests,
           'waiterId', w.waiter_iiko_id, 'waiter', coalesce(s.name, ''), 'items', coalesce(w.payload, '[]'::jsonb),
           'created', w.created_at) order by w.created_at), '[]')
    into res
  from waiter_orders w left join waiter_staff s on s.id = w.staff_id
  where w.id = any(ids);

  return jsonb_build_object('orders', res);
end $$;
