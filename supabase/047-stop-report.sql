-- 047: ежедневная сводка стоп-листа в Telegram, отдельно по каждому пабу.
-- Чат: telegram_chat_id:stop:<точка>, иначе тема «Касса» точки. Время — 12:15 МСК (cron в UTC).
-- Касса не отдаёт дату стопа, поэтому запоминаем её сами, когда позиция появляется в pos_stop:<точка>.
begin;
create table if not exists public.pos_stop_since (
  venue      text not null,
  product_id text not null,
  size_id    text not null default '',
  since      timestamptz,          -- null — стояла на стопе ещё до начала учёта
  primary key (venue, product_id, size_id)
);
alter table public.pos_stop_since enable row level security;
revoke all on public.pos_stop_since from public, anon, authenticated;

insert into public.pos_stop_since (venue, product_id, size_id, since)
select substr(c.key, 10), x->>'id', coalesce(x->>'sizeId', ''), null
  from public.waiter_cache c, jsonb_array_elements(c.data) x
 where c.key like 'pos\_stop:%' and jsonb_typeof(c.data) = 'array' and (x->>'left')::numeric <= 0
on conflict do nothing;

create or replace function public.pos_stop_track() returns trigger
language plpgsql security definer set search_path = public as $$
declare v text := substr(new.key, 10);
begin
  if jsonb_typeof(new.data) <> 'array' then return null; end if;
  delete from pos_stop_since s where s.venue = v and not exists (
    select 1 from jsonb_array_elements(new.data) x
     where x->>'id' = s.product_id and coalesce(x->>'sizeId', '') = s.size_id and (x->>'left')::numeric <= 0);
  insert into pos_stop_since (venue, product_id, size_id, since)
  select distinct v, x->>'id', coalesce(x->>'sizeId', ''), now() from jsonb_array_elements(new.data) x
   where x->>'id' is not null and (x->>'left')::numeric <= 0
  on conflict do nothing;
  return null;
exception when others then return null; -- учёт дат не должен мешать связи с кассой
end $$;
revoke all on function public.pos_stop_track() from public, anon, authenticated;
drop trigger if exists pos_stop_track on public.waiter_cache;
create trigger pos_stop_track after insert or update of data on public.waiter_cache
  for each row when (new.key like 'pos\_stop:%') execute function public.pos_stop_track();

-- текст сводки; null — касса точки стоп-лист ещё не присылала
create or replace function public.stop_report_text(p_venue text) returns text
language plpgsql stable security definer set search_path = public as $$
declare stp jsonb; seen timestamptz; vname text; n int; res text; body text; few text;
begin
  select data into stp from waiter_cache where key = 'pos_stop:' || p_venue;
  if stp is null or jsonb_typeof(stp) <> 'array' then return null; end if;
  select updated_at into seen from waiter_cache where key = 'pos_seen:' || p_venue;
  select name into vname from venues where id = p_venue;

  with menu as (
    select distinct on (i.v->>'id') i.v->>'id' as id, i.v->>'name' as name, g.v->>'name' as grp, g.o as gord, i.v->'sizes' as sizes
      from waiter_cache c, jsonb_array_elements(c.data->'groups') with ordinality g(v, o), jsonb_array_elements(g.v->'items') i(v)
     where c.key = 'pos_menu:' || p_venue order by i.v->>'id', g.o
  ), mods as (
    select distinct on (x->>'id') x->>'id' as id, x->>'name' as name
      from waiter_cache c, jsonb_array_elements(c.data->'groups') g, jsonb_array_elements(g->'items') i,
           jsonb_array_elements(case when jsonb_typeof(i->'mods') = 'array' then i->'mods' else '[]' end) m,
           jsonb_array_elements(case when jsonb_typeof(m->'items') = 'array' then m->'items' else '[]' end) x
     where c.key = 'pos_menu:' || p_venue
  ), items as (
    select (s->>'left')::numeric as lft, t.since,
           coalesce(m.name, d.name, 'Позиция не из меню кассы')
             || coalesce(' (' || (select z->>'name' from jsonb_array_elements(case when jsonb_typeof(m.sizes) = 'array' then m.sizes else '[]' end) z where z->>'id' = s->>'sizeId') || ')', '') as name,
           coalesce(m.grp, case when d.id is not null then 'Добавки' else 'Прочее' end) as grp, coalesce(m.gord, 9999) as gord
      from jsonb_array_elements(stp) s
      left join menu m on m.id = s->>'id'
      left join mods d on d.id = s->>'id' and m.id is null
      left join pos_stop_since t on t.venue = p_venue and t.product_id = s->>'id' and t.size_id = coalesce(s->>'sizeId', '')
  ), lines as (
    select grp, min(gord) as gord,
           string_agg('• ' || name
             || case when since is not null then ' — с ' || to_char(since at time zone 'Europe/Moscow', 'DD.MM') else '' end
             || case when lft < 0 then ' ⚠️ продали после стопа: ' || replace(trim_scale(round(-lft, 3))::text, '.', ',') else '' end, E'\n' order by name) as txt, count(*) as n
      from items where lft <= 0 group by grp
  )
  select (select string_agg(upper(grp) || E'\n' || txt, E'\n\n' order by gord, grp) from lines),
         (select sum(l.n)::int from lines l),
         (select string_agg('• ' || name || ' — ' || replace(trim_scale(round(lft, 3))::text, '.', ','), E'\n' order by name) from items where lft > 0)
    into body, n, few;

  res := '⛔ Стоп-лист · ' || coalesce(vname, p_venue) || ' · ' || to_char(now() at time zone 'Europe/Moscow', 'DD.MM') || E'\n';
  if seen is null or seen < now() - interval '15 minutes' then
    res := res || '⚠️ Касса не на связи, данные на ' || coalesce(to_char(seen at time zone 'Europe/Moscow', 'DD.MM HH24:MI'), '—') || E'\n';
  end if;
  res := res || case when body is null then E'\nНа стопе ничего нет.' else E'\nНа стопе: ' || n || E'\n\n' || body end;
  if few is not null then res := res || E'\n\nЗАКАНЧИВАЕТСЯ\n' || few; end if;
  if body is not null then
    res := res || E'\n\nЧто уже есть в наличии — снимите со стопа на кассе: ☰ → Сервис → Стоп-лист. Пока позиция на стопе, официанты не могут её заказать.';
  end if;
  return left(res, 4000);
end $$;
revoke all on function public.stop_report_text(text) from public, anon, authenticated;

create or replace function public.stop_report_send() returns int
language plpgsql security definer set search_path = public as $$
declare v record; t text; chat text; n int := 0;
begin
  for v in select id from venues order by sort loop
    t := stop_report_text(v.id);
    chat := coalesce(
      nullif((select value from app_secrets where key = 'telegram_chat_id:stop:' || v.id), ''),
      nullif((select value from app_secrets where key = 'telegram_chat_id:kassy:' || v.id), ''),
      case when v.id = 'petrogradka' then (select value from app_secrets where key = 'telegram_chat_id:kassy') end);
    if t is not null and chat is not null then perform tg_send(chat, t); n := n + 1; end if;
  end loop;
  return n;
end $$;
revoke all on function public.stop_report_send() from public, anon, authenticated;
commit;

select cron.schedule('stop-report-daily', '15 9 * * *', 'select public.stop_report_send()');
