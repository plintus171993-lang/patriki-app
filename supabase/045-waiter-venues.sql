-- 045: приложение официантов на две точки. Место работы — у сотрудника, меняет управляющий.
-- Всё, что было до миграции, — Петроградка. Накатывать ДО новой функции waiter (старая с ней совместима).
begin;
alter table public.waiter_staff add column if not exists venue text not null default 'petrogradka' references public.venues(id);

-- минимумы и заказы поставщикам — у каждой точки свои (id товаров в сети iiko общие)
alter table public.stock_items  add column if not exists venue text not null default 'petrogradka' references public.venues(id);
alter table public.stock_orders add column if not exists venue text not null default 'petrogradka' references public.venues(id);
alter table public.stock_items drop constraint if exists stock_items_pkey;
alter table public.stock_items add constraint stock_items_pkey primary key (venue, product_id);
commit;
notify pgrst, 'reload schema';
