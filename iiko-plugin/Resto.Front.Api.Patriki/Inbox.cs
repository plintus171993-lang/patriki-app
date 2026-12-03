using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Media;
using System.Reactive.Linq;
using System.Text;
using System.Threading;
using Resto.Front.Api.Data.Assortment;
using Resto.Front.Api.Data.Brd;
using Resto.Front.Api.Data.Orders;
using Resto.Front.Api.Data.Organization.Sections;
using Resto.Front.Api.Data.View;
using Resto.Front.Api.Extensions;
using Resto.Front.Api.UI;

namespace Resto.Front.Api.Patriki
{
    /// <summary>
    /// Заявки из приложения «Патрики» на главной кассе: новая бронь или новый заказ на доставку
    /// всплывает окном поверх экрана iikoFront. Официант звонит гостю и нажимает:
    ///   бронь  — «Подтвердить» (выбирает стол → резерв в iiko) или «Отклонить»;
    ///   заказ  — «Принять» (заказ на стол «Доставка» → на кухню) или «Отклонить».
    /// Решение уходит на сервер, гость видит статус в приложении, в Telegram точки — отметка.
    /// Включается в patriki.json: "Inbox": true (только на главной кассе).
    /// </summary>
    internal sealed class Inbox : IDisposable
    {
        private const string Sender = "Заявки Патрики";

        private readonly List<IDisposable> subscriptions = new List<IDisposable>();
        private readonly object sync = new object();
        private readonly Dictionary<string, Request> pending = new Dictionary<string, Request>();   // id → заявка
        private readonly Dictionary<string, DateTime> showAfter = new Dictionary<string, DateTime>(); // «Позже»
        private readonly HashSet<string> announced = new HashSet<string>();
        private readonly HashSet<string> overdueAnnounced = new HashSet<string>();   // 2.4: о просрочке уже сказали
        private IDisposable statusBar;
        private string statusText = null;
        private int busy;       // идёт опрос
        private int showing;    // открыто окно заявки
        private DateTime lastError = DateTime.MinValue;

        public Inbox()
        {
            PluginContext.Log.Info("Заявки Патрики: включены на этой кассе");
            subscriptions.Add(PluginContext.Operations.AddButtonToPluginsMenu("Заявки из приложения", x => OpenList(x.vm)));
            var every = TimeSpan.FromSeconds(Math.Max(5, Config.Current.PollSeconds));
            subscriptions.Add(Observable.Timer(TimeSpan.FromSeconds(10), every).Subscribe(_ => Poll()));
        }

        public void Dispose()
        {
            foreach (var s in subscriptions) { try { s.Dispose(); } catch { /* фронт уже закрыт */ } }
            subscriptions.Clear();
            try { statusBar?.Dispose(); } catch { /* */ }
        }

        /* ================= опрос сервера ================= */

        private void Poll()
        {
            if (Interlocked.Exchange(ref busy, 1) == 1) return;
            try
            {
                var fresh = Api.Inbox(Config.Current.Venue);
                List<Request> newcomers;
                lock (sync)
                {
                    var ids = new HashSet<string>(fresh.Select(r => r.Id));
                    foreach (var gone in pending.Keys.Where(k => !ids.Contains(k)).ToList()) { pending.Remove(gone); showAfter.Remove(gone); }
                    foreach (var r in fresh)
                    {
                        // попытки дозвона: сервер помнит их после обновления 041, до него — только касса
                        if (pending.TryGetValue(r.Id, out var old)) r.Attempts = Math.Max(r.Attempts, old.Attempts);
                        pending[r.Id] = r;
                    }
                    newcomers = fresh.Where(r => announced.Add(r.Id)).ToList();
                }
                UpdateStatusBar();

                foreach (var r in newcomers)
                {
                    PluginContext.Operations.AddNotificationMessage(r.Headline, Sender, TimeSpan.FromMinutes(2));
                    PluginContext.Log.Info($"Заявки Патрики: новая заявка — {r.Headline}");
                }
                if (newcomers.Count > 0) Beep();

                // 2.4: заявка вышла за срок — громкий сигнал, уведомление, окно поднимается сразу
                List<Request> late;
                lock (sync)
                {
                    late = pending.Values.Where(r => Sla.Overdue(r) && overdueAnnounced.Add(r.Id)).ToList();
                    foreach (var r in late) showAfter.Remove(r.Id);
                }
                foreach (var r in late)
                {
                    PluginContext.Operations.AddNotificationMessage($"⚠ ПРОСРОЧЕНО ({Sla.Wait(r)} мин): {r.Headline}", Sender, TimeSpan.FromMinutes(3));
                    PluginContext.Log.Warn($"Заявки Патрики: просрочена — {r.Headline}, ждёт {Sla.Wait(r)} мин");
                }
                if (late.Count > 0) { Beep(); Beep(); }
                UpdateStatusBar();

                ShowNextDue();
            }
            catch (Exception ex)
            {
                // нет связи — не засыпаем кассу сообщениями, пишем в лог не чаще раза в 5 минут
                if (DateTime.Now - lastError > TimeSpan.FromMinutes(5))
                {
                    lastError = DateTime.Now;
                    PluginContext.Log.Warn("Заявки Патрики: не удалось получить заявки — " + ex.Message);
                }
            }
            finally { Interlocked.Exchange(ref busy, 0); }
        }

        private void UpdateStatusBar()
        {
            int n, late;
            lock (sync) { n = pending.Count; late = pending.Values.Count(Sla.Overdue); }
            var text = n == 0 ? "" : late > 0
                ? $"⚠ Заявки: {n}, ПРОСРОЧЕНО: {late} — Доп. операции → «Заявки из приложения»"
                : $"🔔 Заявки из приложения: {n} — Доп. операции → «Заявки из приложения»";
            if (text == statusText) return;
            statusText = text;
            try { statusBar?.Dispose(); } catch { /* */ }
            statusBar = null;
            if (n > 0)
                statusBar = PluginContext.Operations.AddStatusBarInfo(text, false, 200);
        }

        private static void Beep()
        {
            try { SystemSounds.Exclamation.Play(); Thread.Sleep(700); SystemSounds.Exclamation.Play(); } catch { /* без звука */ }
        }

        /// <summary>Показать окно следующей заявки, которую пора показать (не отложенную).</summary>
        private void ShowNextDue()
        {
            if (Interlocked.Exchange(ref showing, 1) == 1) return;
            try
            {
                while (true)
                {
                    Request next;
                    lock (sync)
                    {
                        next = pending.Values
                            .Where(r => !showAfter.TryGetValue(r.Id, out var t) || t <= DateTime.Now)
                            .OrderBy(r => r.CreatedAt).FirstOrDefault();
                    }
                    if (next == null) return;
                    var handled = false;
                    try
                    {
                        PluginContext.Operations.TryExecuteUiOperation(vm => handled = Show(vm, next));
                    }
                    catch (Exception ex) when (ex is NotSupportedException || ex is OperationCanceledException)
                    {
                        return; // экран сейчас занят (оплата, печать) — покажем при следующем опросе
                    }
                    if (!handled) Postpone(next);
                }
            }
            catch (Exception ex)
            {
                PluginContext.Log.Error("Заявки Патрики: ошибка окна заявки", ex);
            }
            finally { Interlocked.Exchange(ref showing, 0); }
        }

        /// <summary>Кнопка «Заявки из приложения» в дополнительных операциях — список ожидающих.</summary>
        private void OpenList(IViewManager vm)
        {
            try
            {
                List<Request> list;
                lock (sync) list = pending.Values.OrderBy(r => r.CreatedAt).ToList();
                if (list.Count == 0)
                {
                    vm.ShowOkPopup(Sender, "Новых заявок из приложения нет.");
                    return;
                }
                var i = vm.ShowChooserPopup("Заявки из приложения", list.Select(r => Sla.Badge(r) + r.Headline).ToList(), -1, ButtonWidth.Wide);
                if (i < 0 || i >= list.Count) return;
                if (!Show(vm, list[i])) Postpone(list[i]);
            }
            catch (Exception ex)
            {
                PluginContext.Log.Error("Заявки Патрики: ошибка списка заявок", ex);
                vm.ShowErrorPopup("Не удалось открыть заявки: " + ex.Message);
            }
        }

        /// <summary>Окно заявки. true — заявка обработана (подтверждена или отклонена).</summary>
        private bool Show(IViewManager vm, Request r)
        {
            try
            {
                return r.Kind == RequestKind.Reservation ? ShowReservation(vm, r)
                     : r.Kind == RequestKind.Event ? ShowEvent(vm, r)
                     : ShowOrder(vm, r);
            }
            catch (ApiException ex)
            {
                // сервер ответил по существу: уже обработано другим, гость отменил и т.п.
                vm.ShowOkPopup(Sender, ex.Message);
                Forget(r.Id);
                return true;
            }
            catch (Exception ex)
            {
                PluginContext.Log.Error($"Заявки Патрики: ошибка обработки {r.Headline}", ex);
                vm.ShowErrorPopup($"{r.Headline}\n\nНе получилось: {ex.Message}\n\nЗаявка останется в списке, попробуйте ещё раз.");
                return false;
            }
        }

        private void Forget(string id)
        {
            lock (sync) { pending.Remove(id); showAfter.Remove(id); overdueAnnounced.Remove(id); }
            UpdateStatusBar();
        }

        /// <summary>
        /// «Позже»: до срока — напомнить через 3 минуты, но не позже срока; после срока — каждую минуту.
        /// (2.3: всегда через 3 минуты.)
        /// </summary>
        private void Postpone(Request r)
        {
            var wait = Sla.NextReminder(r);
            lock (sync) showAfter[r.Id] = DateTime.Now + wait;
            System.Threading.Tasks.Task.Run(() => Api.InboxLog(r.KindCode, r.Id, "snooze", "", $"напомнить через {Math.Ceiling(wait.TotalMinutes)} мин"));
        }

        /// <summary>«Не дозвонился»: заявка остаётся, окно вернётся через NoAnswerMinutes. Попытка пишется в журнал.</summary>
        private bool NoAnswer(IViewManager vm, Request r)
        {
            var who = StaffName(Credentials(vm));
            r.Attempts++;
            var mins = Math.Max(1, Config.Current.NoAnswerMinutes);
            lock (sync)
            {
                showAfter[r.Id] = DateTime.Now.AddMinutes(mins);
                overdueAnnounced.Add(r.Id);   // реакция была — повторно о просрочке не кричим
            }
            System.Threading.Tasks.Task.Run(() => Api.InboxLog(r.KindCode, r.Id, "no_answer", who, $"попытка {r.Attempts}"));
            PluginContext.Operations.AddNotificationMessage($"{r.ShortName}: не дозвонились (попытка {r.Attempts}) — напомню через {mins} мин", Sender, TimeSpan.FromSeconds(15));
            UpdateStatusBar();
            return true;
        }

        /// <summary>Вторая кнопка окна: «Не дозвонился» или отказ. null — передумали.</summary>
        private static int? MoreChoice(IViewManager vm, Request r, string declineText)
        {
            var mins = Math.Max(1, Config.Current.NoAnswerMinutes);
            var options = new List<string> { $"📞 Не дозвонился — напомнить через {mins} мин", declineText };
            var i = vm.ShowChooserPopup($"{r.ShortName}: что случилось?", options, -1, ButtonWidth.Wide, "Назад");
            return i < 0 || i >= options.Count ? (int?)null : i;
        }

        private static string Intro(Request r)
        {
            var s = Sla.Line(r);
            if (r.Attempts > 0) s += $"\nУже звонили, не дозвонились: {r.Attempts} раз(а).";
            return s + "\n\n";
        }

        /* ================= бронь ================= */

        private bool ShowReservation(IViewManager vm, Request r)
        {
            var answer = vm.ShowYesNoCancelPopup(r.Title, Intro(r) + r.Details + "\n\nПозвоните гостю и подтвердите бронь.",
                "✅ Подтвердить", "📞 Не дозвонился / ❌ Отклонить", "Позже");
            if (answer == null) return false;

            if (answer == false)
            {
                var more = MoreChoice(vm, r, "❌ Отклонить бронь");
                if (more == null) return false;
                if (more == 0) return NoAnswer(vm, r);
                if (!vm.ShowYesNoPopup(r.Title, $"Отклонить бронь гостя {r.Name}?\nГость увидит в приложении, что бронь отклонена.", "Отклонить", "Назад")) return false;
                var who = StaffName(Credentials(vm));
                Api.Decide("front-reserve", r.Id, "decline", who, null, null, null);
                Forget(r.Id);
                PluginContext.Operations.AddNotificationMessage($"Бронь №{r.Number} отклонена", Sender, TimeSpan.FromSeconds(10));
                return true;
            }

            // подтвердить: выбрать стол
            var tables = PluginContext.Operations.GetHostTerminalRestaurantSections()
                .SelectMany(s => s.Tables)
                .Where(t => t.IsActive)
                .OrderBy(t => t.RestaurantSection?.Name).ThenBy(t => t.Number)
                .ToList();
            if (tables.Count == 0) throw new InvalidOperationException("на этой кассе нет столов");
            var labels = tables.Select(TableLabel).ToList();
            var idx = vm.ShowChooserPopup($"Стол для брони №{r.Number} · {r.Guests} чел.", labels, -1, ButtonWidth.Normal, "Отмена");
            if (idx < 0 || idx >= tables.Count) return false;
            var table = tables[idx];

            var creds = Credentials(vm);
            var es = PluginContext.Operations.CreateEditSession();
            var client = FindOrCreateClient(es, r.Name, r.Phone, creds);
            var activity = Cut($"Приложение, бронь №{r.Number}: {r.Guests} чел. {r.Comment}".Trim(), 160);
            Guid.TryParse(r.Id, out var externalId);
            var stub = es.CreateReserve(r.StartsAt, activity, client, new[] { table }, externalId);
            var done = PluginContext.Operations.SubmitChanges(es, creds);
            string reserveId = null;
            try { reserveId = done.Get(stub)?.Id.ToString(); } catch { /* id не обязателен */ }

            Api.Decide("front-reserve", r.Id, "confirm", StaffName(creds), TableLabel(table), reserveId, null);
            Forget(r.Id);
            vm.ShowOkPopup(r.Title, $"Бронь подтверждена.\n{r.StartsAt:dd.MM HH:mm}, {TableLabel(table)}, {r.Guests} чел.\nГость: {r.Name}, {r.Phone}");
            return true;
        }

        private static string TableLabel(ITable t)
        {
            var section = t.RestaurantSection?.Name;
            var name = string.IsNullOrWhiteSpace(t.Name) ? $"Стол {t.Number}" : t.Name;
            return (string.IsNullOrWhiteSpace(section) ? "" : section + " · ") + name + (t.SeatingCapacity > 0 ? $" ({t.SeatingCapacity} мест)" : "");
        }

        /* ================= 2.4: заявка на мероприятие (сайт) ================= */

        private static readonly string[] EventResults =
        {
            "Договорились — жду предоплату / детали",
            "Отправил меню и расчёт, жду ответ",
            "Попросил перезвонить позже",
            "Только консультация, без брони",
        };

        private bool ShowEvent(IViewManager vm, Request r)
        {
            var answer = vm.ShowYesNoCancelPopup(r.Title, Intro(r) + r.Details + "\n\nПерезвоните гостю, обсудите дату, меню и предоплату.",
                "📞 Позвонил — взял в работу", "📞 Не дозвонился / ❌ Неактуально", "Позже");
            if (answer == null) return false;

            if (answer == false)
            {
                var more = MoreChoice(vm, r, "❌ Неактуально / отказ гостя");
                if (more == null) return false;
                if (more == 0) return NoAnswer(vm, r);
                if (!vm.ShowYesNoPopup(r.Title, $"Закрыть заявку №{r.Number} ({r.Name}) как неактуальную?", "Закрыть", "Назад")) return false;
                var who0 = StaffName(Credentials(vm));
                if (!Api.InboxLog("event", r.Id, "cancel", who0, "неактуально / отказ гостя", true))
                    throw new InvalidOperationException("сервер не принял отметку — проверьте интернет");
                Forget(r.Id);
                PluginContext.Operations.AddNotificationMessage($"Заявка №{r.Number} закрыта", Sender, TimeSpan.FromSeconds(10));
                return true;
            }

            var i = vm.ShowChooserPopup($"{r.ShortName}: чем закончился звонок?", EventResults.ToList(), -1, ButtonWidth.Wide, "Назад");
            if (i < 0 || i >= EventResults.Length) return false;
            var who = StaffName(Credentials(vm));
            if (!Api.InboxLog("event", r.Id, "called", who, EventResults[i], true))
                throw new InvalidOperationException("сервер не принял отметку — проверьте интернет");
            Forget(r.Id);
            vm.ShowOkPopup(r.Title, $"Заявка №{r.Number} — в работе.\nИтог звонка: {EventResults[i]}\n\nДальше ведите её в админке приложения («Сайт» → заявки) — там же заметки.");
            return true;
        }

        /* ================= заказ на доставку ================= */

        private bool ShowOrder(IViewManager vm, Request r)
        {
            var products = ProductIndex();
            var missing = r.Lines.Where(l => !products.ContainsKey(Norm(l.Name))).Select(l => l.Name).Distinct().ToList();
            var text = Intro(r) + r.Details;
            if (missing.Count > 0)
                text += "\n\n⚠ Нет в меню iiko (добавьте вручную): " + string.Join(", ", missing);
            text += "\n\nПозвоните гостю, подтвердите заказ и оплату.";

            var answer = vm.ShowYesNoCancelPopup(r.Title, text, "✅ Принять → на кухню", "📞 Не дозвонился / ❌ Отклонить", "Позже");
            if (answer == null) return false;

            if (answer == false)
            {
                var more = MoreChoice(vm, r, "❌ Отклонить заказ");
                if (more == null) return false;
                if (more == 0) return NoAnswer(vm, r);
                var msg = r.Online ? "Деньги гостю вернутся автоматически." : "Гость увидит в приложении, что заказ отменён.";
                if (!vm.ShowYesNoPopup(r.Title, $"Отклонить заказ №{r.Number}?\n{msg}", "Отклонить", "Назад")) return false;
                var who = StaffName(Credentials(vm));
                Api.Decide("front-order", r.Id, "decline", who, null, null, null);
                Forget(r.Id);
                PluginContext.Operations.AddNotificationMessage($"Заказ №{r.Number} отклонён", Sender, TimeSpan.FromSeconds(10));
                return true;
            }

            var table = FindDeliveryTable();
            if (table == null)
            {
                var all = PluginContext.Operations.GetHostTerminalRestaurantSections().SelectMany(s => s.Tables).Where(t => t.IsActive)
                    .OrderBy(t => t.RestaurantSection?.Name).ThenBy(t => t.Number).ToList();
                var i = vm.ShowChooserPopup($"Стол «{Config.Current.DeliveryTable}» не найден. На какой стол поставить заказ?", all.Select(TableLabel).ToList(), -1, ButtonWidth.Normal, "Отмена");
                if (i < 0 || i >= all.Count) return false;
                table = all[i];
            }

            var creds = Credentials(vm);
            var es = PluginContext.Operations.CreateEditSession();
            var order = es.CreateOrder(new[] { table });
            var guest = es.AddOrderGuest(Guid.NewGuid(), Cut(r.Name, 60), order);
            var added = 0;
            foreach (var line in r.Lines)
            {
                if (!products.TryGetValue(Norm(line.Name), out var product)) continue;
                var size = product.Scale == null ? null : product.Scale.DefaultSize ?? PluginContext.Operations.GetProductScaleSizes(product.Scale).FirstOrDefault();
                var item = es.AddOrderProductItem(line.Qty, product, order, guest, size);
                AddDefaultModifiers(es, product, order, item);
                added++;
            }
            es.ChangeOrderComment(Cut(r.KitchenComment(missing), 500), order);
            var done = PluginContext.Operations.SubmitChanges(es, creds);
            var created = done.Get(order);

            // на кухню
            var kitchenNote = "";
            try
            {
                var full = PluginContext.Operations.GetOrderById(created.Id);
                var cooking = full.Items.OfType<IOrderCookingItem>().ToList();
                if (cooking.Count > 0) PluginContext.Operations.PrintOrderItems(full, cooking, creds);
            }
            catch (Exception ex)
            {
                PluginContext.Log.Error($"Заявки Патрики: заказ №{r.Number} создан, но не ушёл на кухню", ex);
                kitchenNote = "\n\n⚠ На кухню автоматически не ушёл: откройте заказ на столе и отправьте вручную.";
            }

            var res = Api.Decide("front-order", r.Id, "accept", StaffName(creds), null, created.Id.ToString(), created.Number.ToString(CultureInfo.InvariantCulture));
            Forget(r.Id);
            var payNote = r.Online ? "\nОнлайн-оплата: " + (res.TryGetValue("payment_status", out var ps) && Convert.ToString(ps) == "paid" ? "деньги списаны ✅" : Convert.ToString(ps)) : "";
            vm.ShowOkPopup(r.Title, $"Заказ принят: {TableLabel(table)}, заказ iiko №{created.Number}, позиций: {added}." + payNote
                + (missing.Count > 0 ? "\n\n⚠ Добавьте вручную: " + string.Join(", ", missing) : "") + kitchenNote);
            return true;
        }

        private static void AddDefaultModifiers(Resto.Front.Api.Editors.IEditSession es, IProduct product, Resto.Front.Api.Editors.Stubs.IOrderStub order, Resto.Front.Api.Editors.Stubs.INewOrderProductItemStub item)
        {
            try
            {
                foreach (var m in product.GetSimpleModifiers(null).Where(x => x.DefaultAmount != 0))
                    es.AddOrderModifierItem(m.DefaultAmount, m.Product, null, order, item);
                foreach (var g in product.GetGroupModifiers(null))
                    foreach (var m in g.Items.Where(x => x.DefaultAmount != 0))
                        es.AddOrderModifierItem(m.DefaultAmount, m.Product, g.ProductGroup, order, item);
            }
            catch (Exception ex)
            {
                PluginContext.Log.Warn($"Заявки Патрики: модификаторы по умолчанию для «{product.Name}» не добавлены — {ex.Message}");
            }
        }

        internal static ITable FindDeliveryTable()
        {
            var want = (Config.Current.DeliveryTable ?? "").Trim();
            if (want.Length == 0) return null;
            var tables = PluginContext.Operations.GetHostTerminalRestaurantSections().SelectMany(s => s.Tables).Where(t => t.IsActive).ToList();
            return tables.FirstOrDefault(t => string.Equals((t.Name ?? "").Trim(), want, StringComparison.OrdinalIgnoreCase))
                ?? tables.FirstOrDefault(t => t.Number.ToString(CultureInfo.InvariantCulture) == want)
                ?? tables.FirstOrDefault(t => string.Equals((t.RestaurantSection?.Name ?? "").Trim(), want, StringComparison.OrdinalIgnoreCase));
        }

        /// <summary>Блюда iiko по названию (без учёта регистра, ё/е и лишних пробелов).</summary>
        internal static Dictionary<string, IProduct> ProductIndex()
        {
            var map = new Dictionary<string, IProduct>();
            foreach (var p in PluginContext.Operations.GetActiveProducts())
            {
                if (p.Type != ProductType.Dish && p.Type != ProductType.Goods) continue;
                var k = Norm(p.Name);
                if (k.Length > 0 && !map.ContainsKey(k)) map[k] = p;
            }
            return map;
        }

        internal static string Norm(string s)
        {
            if (string.IsNullOrWhiteSpace(s)) return "";
            var t = s.Trim().ToLowerInvariant().Replace('ё', 'е').Replace('«', '"').Replace('»', '"');
            var sb = new StringBuilder();
            var space = false;
            foreach (var c in t)
            {
                if (char.IsWhiteSpace(c)) { space = true; continue; }
                if (space && sb.Length > 0) sb.Append(' ');
                space = false;
                sb.Append(c);
            }
            return sb.ToString();
        }

        /* ================= общее ================= */

        /// <summary>Права кассы: учётная запись плагина, а если её нет — PIN сотрудника.</summary>
        internal static Resto.Front.Api.Data.Security.ICredentials Credentials(IViewManager vm)
        {
            try { return PluginContext.Operations.GetDefaultCredentials(); }
            catch (Exception ex)
            {
                PluginContext.Log.Info("Заявки Патрики: нет учётной записи плагина, спрашиваем PIN — " + ex.Message);
            }
            var settings = new ExtendedInputDialogSettings { NumericInputMode = NumericInputMode.String, TabTitleNumericString = "PIN" };
            var input = vm.ShowExtendedInputDialog(Sender, "Введите ваш PIN-код iiko", settings) as StringInputDialogResult;
            if (input == null || string.IsNullOrWhiteSpace(input.Result)) throw new OperationCanceledException("PIN не введён");
            return PluginContext.Operations.AuthenticateByPin(input.Result.Trim());
        }

        private static string StaffName(Resto.Front.Api.Data.Security.ICredentials creds)
        {
            try { return PluginContext.Operations.GetUser(creds)?.Name ?? ""; } catch { return ""; }
        }

        private static Resto.Front.Api.Editors.Stubs.IClientStub FindOrCreateClient(Resto.Front.Api.Editors.IEditSession es, string name, string phone, Resto.Front.Api.Data.Security.ICredentials creds)
        {
            try
            {
                var existing = PluginContext.Operations.TryGetClientByPhone(phone, creds);
                if (existing != null) return existing;
            }
            catch (Exception ex) { PluginContext.Log.Warn("Заявки Патрики: поиск гостя по телефону — " + ex.Message); }
            var phones = new List<PhoneDto> { new PhoneDto { PhoneValue = phone, IsMain = true } };
            return es.CreateClient(Guid.NewGuid(), string.IsNullOrWhiteSpace(name) ? "Гость" : Cut(name, 60), phones, null, DateTime.Now);
        }

        internal static string Cut(string s, int max) => string.IsNullOrEmpty(s) || s.Length <= max ? s ?? "" : s.Substring(0, max - 1) + "…";
    }

    /* ================= данные заявки ================= */

    internal enum RequestKind { Reservation, Order, Event }

    internal sealed class OrderLine
    {
        public string Name;
        public int Qty;
        public int Price;
    }

    internal sealed class Request
    {
        public RequestKind Kind;
        public string Id;
        public long Number;
        public DateTime CreatedAt;
        public string Name;
        public string Phone;
        public string Comment;
        // бронь
        public DateTime StartsAt;
        public int Guests;
        // заказ
        public string Address;
        public string WhenText;
        public string PaymentText;
        public bool Online;
        public int Subtotal, DeliveryFee, Total, Points;
        public List<OrderLine> Lines = new List<OrderLine>();
        // 2.4: сколько раз не дозвонились (сервер после обновления 041 + касса)
        public int Attempts;
        // 2.4: мероприятие с сайта
        public string EventKind;      // День рождения / Корпоратив / …
        public string EventDate;      // дд.мм.гггг или пусто
        public string Format;
        public string Budget;

        public string KindCode => Kind == RequestKind.Reservation ? "reservation" : Kind == RequestKind.Event ? "event" : "order";

        public string ShortName => Kind == RequestKind.Reservation ? $"Бронь №{Number}" : Kind == RequestKind.Event ? $"Заявка №{Number}" : $"Доставка №{Number}";

        public string Title => Kind == RequestKind.Reservation ? $"📅 Новая бронь №{Number}"
            : Kind == RequestKind.Event ? $"🎉 Заявка на мероприятие №{Number}: {EventKind}"
            : $"🛵 Новый заказ на доставку №{Number}";

        public string Headline => Kind == RequestKind.Reservation
            ? $"Бронь №{Number}: {StartsAt:dd.MM HH:mm}, {Guests} чел., {Name}, {Phone}"
            : Kind == RequestKind.Event
            ? $"{EventKind} №{Number}: {(string.IsNullOrEmpty(EventDate) ? "дата не указана" : EventDate)}{(Guests > 0 ? $", {Guests} чел." : "")}, {Name}, {Phone}"
            : $"Доставка №{Number}: {Total} ₽, {Name}, {Phone}";

        public string Details
        {
            get
            {
                var sb = new StringBuilder();
                if (Kind == RequestKind.Event)
                {
                    sb.AppendLine($"Что: {EventKind}");
                    sb.AppendLine($"Дата: {(string.IsNullOrEmpty(EventDate) ? "не указана" : EventDate)}");
                    if (Guests > 0) sb.AppendLine($"Гостей: {Guests}");
                    if (!string.IsNullOrWhiteSpace(Format)) sb.AppendLine($"Формат: {Format}");
                    if (!string.IsNullOrWhiteSpace(Budget)) sb.AppendLine($"Бюджет: {Budget}");
                    sb.AppendLine($"Имя: {Name}");
                    sb.AppendLine($"Телефон: {Phone}");
                    if (!string.IsNullOrWhiteSpace(Comment)) sb.AppendLine($"Комментарий: {Comment}");
                    sb.AppendLine($"Заявка пришла: {CreatedAt:dd.MM HH:mm}");
                }
                else if (Kind == RequestKind.Reservation)
                {
                    sb.AppendLine($"Когда: {StartsAt:dddd, dd.MM} в {StartsAt:HH:mm}");
                    sb.AppendLine($"Гостей: {Guests}");
                    sb.AppendLine($"Имя: {Name}");
                    sb.AppendLine($"Телефон: {Phone}");
                    if (!string.IsNullOrWhiteSpace(Comment)) sb.AppendLine($"Комментарий: {Comment}");
                }
                else
                {
                    foreach (var l in Lines) sb.AppendLine($"• {l.Name} × {l.Qty} = {l.Price * l.Qty} ₽");
                    if (DeliveryFee > 0) sb.AppendLine($"Доставка: {DeliveryFee} ₽");
                    if (Points > 0) sb.AppendLine($"Оплачено баллами: {Points} ₽");
                    sb.AppendLine($"ИТОГО: {Total} ₽ — {PaymentText}");
                    sb.AppendLine();
                    sb.AppendLine($"Имя: {Name}");
                    sb.AppendLine($"Телефон: {Phone}");
                    sb.AppendLine($"Адрес: {Address}");
                    if (!string.IsNullOrWhiteSpace(WhenText)) sb.AppendLine($"Когда: {WhenText}");
                    if (!string.IsNullOrWhiteSpace(Comment)) sb.AppendLine($"Комментарий: {Comment}");
                }
                return sb.ToString().TrimEnd();
            }
        }

        /// <summary>Комментарий к заказу в iiko: видно на кухне и курьеру.</summary>
        public string KitchenComment(List<string> missing)
        {
            var s = $"ДОСТАВКА из приложения №{Number}. {Name}, {Phone}. {Address}.";
            if (!string.IsNullOrWhiteSpace(WhenText)) s += $" Когда: {WhenText}.";
            s += $" Оплата: {PaymentText}, итого {Total} ₽.";
            if (Points > 0) s += $" Баллами {Points} ₽.";
            if (!string.IsNullOrWhiteSpace(Comment)) s += $" Комментарий: {Comment}.";
            if (missing.Count > 0) s += " НЕ НАЙДЕНО В МЕНЮ: " + string.Join(", ", missing) + ".";
            return s;
        }

        /* --- разбор ответа сервера --- */
        public static Request FromReservation(Dictionary<string, object> d) => new Request
        {
            Kind = RequestKind.Reservation,
            Id = Str(d, "id"),
            Number = Long(d, "number"),
            CreatedAt = Time(d, "created_at"),
            StartsAt = Time(d, "starts_at"),
            Guests = (int)Long(d, "guests"),
            Name = Str(d, "name"),
            Phone = Str(d, "phone"),
            Comment = Str(d, "comment"),
            Attempts = (int)Long(d, "attempts"),
        };

        /// <summary>2.4: заявка на мероприятие (event_requests) — ключ «events» в ответе pos_inbox.</summary>
        public static Request FromEvent(Dictionary<string, object> d)
        {
            var date = Str(d, "event_date");
            if (DateTime.TryParse(date, CultureInfo.InvariantCulture, DateTimeStyles.None, out var dt)) date = dt.ToString("dd.MM.yyyy");
            var kind = Str(d, "kind_text");
            return new Request
            {
                Kind = RequestKind.Event,
                Id = Str(d, "id"),
                Number = Long(d, "number"),
                CreatedAt = Time(d, "created_at"),
                Guests = (int)Long(d, "guests"),
                Name = Str(d, "name"),
                Phone = Str(d, "phone"),
                Comment = Str(d, "comment"),
                EventKind = string.IsNullOrEmpty(kind) ? "Мероприятие" : kind,
                EventDate = date,
                Format = Str(d, "format"),
                Budget = Str(d, "budget"),
                Attempts = (int)Long(d, "attempts"),
            };
        }

        public static Request FromOrder(Dictionary<string, object> d)
        {
            var r = new Request
            {
                Kind = RequestKind.Order,
                Id = Str(d, "id"),
                Number = Long(d, "number"),
                CreatedAt = Time(d, "created_at"),
                Name = Str(d, "customer_name"),
                Phone = Str(d, "phone"),
                Address = Str(d, "address"),
                Comment = Str(d, "comment"),
                WhenText = Str(d, "when_text"),
                PaymentText = Str(d, "payment_text"),
                Online = Str(d, "payment") == "online",
                Subtotal = (int)Long(d, "subtotal"),
                DeliveryFee = (int)Long(d, "delivery_fee"),
                Total = (int)Long(d, "total"),
                Points = (int)Long(d, "points_redeemed"),
                Attempts = (int)Long(d, "attempts"),
            };
            if (d.TryGetValue("items", out var items) && items is IEnumerable list)
                foreach (var o in list)
                    if (o is Dictionary<string, object> it)
                        r.Lines.Add(new OrderLine { Name = Str(it, "name"), Qty = Math.Max(1, (int)Long(it, "qty")), Price = (int)Long(it, "price") });
            return r;
        }

        private static string Str(Dictionary<string, object> d, string k) => d.TryGetValue(k, out var v) && v != null ? Convert.ToString(v, CultureInfo.InvariantCulture) : "";
        private static long Long(Dictionary<string, object> d, string k)
        {
            if (!d.TryGetValue(k, out var v) || v == null) return 0;
            try { return Convert.ToInt64(v, CultureInfo.InvariantCulture); } catch { return 0; }
        }
        private static DateTime Time(Dictionary<string, object> d, string k)
        {
            var s = Str(d, k);
            return DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var t) ? t.LocalDateTime : DateTime.Now;
        }
    }

    /// <summary>
    /// 2.4: сроки реакции на заявки. Часы работы паба 12:00–02:00 (пт–сб до 04:00): заявка, пришедшая
    /// с 02:00 до 12:00, начинает «тикать» в 12:00. Попытка «не дозвонился» считается реакцией.
    /// </summary>
    internal static class Sla
    {
        public static int Limit(Request r) => Math.Max(1, r.Kind == RequestKind.Reservation ? Config.Current.SlaReservation
            : r.Kind == RequestKind.Event ? Config.Current.SlaEvent : Config.Current.SlaOrder);

        public static DateTime Start(DateTime created) =>
            created.Hour >= 2 && created.Hour < 12 ? created.Date.AddHours(12) : created;

        /// <summary>Сколько минут заявка ждёт (с учётом ночного перерыва).</summary>
        public static int Wait(Request r) => Math.Max(0, (int)Math.Floor((DateTime.Now - Start(r.CreatedAt)).TotalMinutes));

        public static bool Overdue(Request r) => r.Attempts == 0 && DateTime.Now >= Start(r.CreatedAt) && Wait(r) >= Limit(r);

        public static string Badge(Request r) => Overdue(r) ? "⚠ " : "";

        public static string Line(Request r)
        {
            if (DateTime.Now < Start(r.CreatedAt)) return $"🌙 Пришла ночью — срок считается с 12:00 (норматив {Limit(r)} мин).";
            var w = Wait(r);
            var lim = Limit(r);
            if (r.Attempts > 0) return $"⏱ Ждёт {w} мин.";
            return w >= lim
                ? $"⚠ ПРОСРОЧЕНО: ждёт {w} мин при нормативе {lim} мин. Об этом узнает управляющий."
                : $"⏱ Ждёт {w} мин — осталось {lim - w} мин из {lim}.";
        }

        /// <summary>Когда напомнить после «Позже»: до срока — через 3 мин, но не позже срока; после срока — через 1 мин.</summary>
        public static TimeSpan NextReminder(Request r)
        {
            if (DateTime.Now < Start(r.CreatedAt)) return Start(r.CreatedAt) - DateTime.Now + TimeSpan.FromSeconds(5);
            if (Overdue(r)) return TimeSpan.FromMinutes(1);
            if (r.Attempts > 0) return TimeSpan.FromMinutes(3);
            var left = Limit(r) - Wait(r);
            return TimeSpan.FromMinutes(Math.Max(1, Math.Min(3, left)));
        }
    }
}
