using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Web.Script.Serialization;
using Resto.Front.Api.Data.Orders;

namespace Resto.Front.Api.Patriki
{
    /// <summary>Ошибка по существу от сервера лояльности (текст показывается бармену).</summary>
    internal sealed class ApiException : Exception
    {
        public ApiException(string message) : base(message) { }
    }

    internal sealed class GuestInfo
    {
        public string Name;
        public string CardNo;
        public int Balance;
        public string TierText;
        public bool Legacy;
        public int MaxRedeemPct;
        public LunchInfo Lunch = new LunchInfo();
    }

    /// <summary>Ланч-карта гостя (2.0): goal−1 оплаченных ланчей → goal-й в подарок.</summary>
    internal sealed class LunchInfo
    {
        public bool Enabled;
        public int Stamps;
        public int Goal;
        public bool Ready;
        public int Left;
        public HashSet<string> ProductIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        public string Text => !Enabled ? "" : Ready
            ? $"Ланч-карта: {Stamps} из {Goal - 1} — ЭТОТ ЛАНЧ В ПОДАРОК!"
            : $"Ланч-карта: {Stamps} из {Goal - 1}, бесплатный ланч через {Left}";

        internal static LunchInfo From(object o)
        {
            var d = o as Dictionary<string, object>;
            var l = new LunchInfo();
            if (d == null) return l;
            l.Enabled = d.TryGetValue("enabled", out var e) && e is bool eb && eb;
            l.Ready = d.TryGetValue("ready", out var r) && r is bool rb && rb;
            l.Stamps = Api.IntOf(d, "stamps"); l.Goal = Api.IntOf(d, "goal"); l.Left = Api.IntOf(d, "left");
            if (d.TryGetValue("product_ids", out var p) && p is System.Collections.IEnumerable list && !(p is string))
                foreach (var x in list) if (x != null) l.ProductIds.Add(Convert.ToString(x));
            return l;
        }
    }

    internal sealed class RedeemResult
    {
        public string Id;
        public int Points;
        public int Balance;
    }

    internal sealed class CloseResult
    {
        public int Points;
        public int DelayDays;
        public string Name;
        public string Note;
    }

    /// <summary>Данные закрытого чека для front-close (сериализуются в JSON и в очередь).</summary>
    public sealed class CloseRequest
    {
        public string Code { get; set; }
        public string Venue { get; set; }
        public string OrderId { get; set; }
        public int Number { get; set; }
        public decimal Sum { get; set; }
        public List<CloseItem> Items { get; set; } = new List<CloseItem>();
        // "done" — заказ доставки из приложения закрыт (в очередь, если нет связи)
        public string Kind { get; set; }
        // 2.0: в заказе осталась скидка «Ланч в подарок» (null — подарка не было)
        public bool? LunchGift { get; set; }
        // 2.1: номера карт дополнительных гостей с ланч-картой
        public List<string> LunchGuests { get; set; } = new List<string>();

        public static CloseRequest FromOrder(IOrder order, string code, string venue)
        {
            var r = new CloseRequest { Code = code, Venue = venue, OrderId = order.Id.ToString(), Number = order.Number, Sum = order.ResultSum };
            foreach (var item in order.Items)
            {
                if (item.Deleted) continue;
                switch (item)
                {
                    case IOrderProductItem p:
                        r.Items.Add(CloseItem.Of(p.Product, p.Amount, p.ResultSum));
                        break;
                    case IOrderCompoundItem c:
                        if (c.PrimaryComponent != null) r.Items.Add(CloseItem.Of(c.PrimaryComponent.Product, c.Amount, c.PrimaryComponent.ResultSum));
                        if (c.SecondaryComponent != null) r.Items.Add(CloseItem.Of(c.SecondaryComponent.Product, c.Amount, c.SecondaryComponent.ResultSum));
                        break;
                }
            }
            return r;
        }
    }

    public sealed class CloseItem
    {
        public string ProductId { get; set; }
        public string ProductGroupId { get; set; }
        public string Name { get; set; }
        public decimal Amount { get; set; }
        public decimal Sum { get; set; }

        public static CloseItem Of(Resto.Front.Api.Data.Assortment.IProduct product, decimal amount, decimal sum)
        {
            string groupId = null;
            try { groupId = PluginContext.Operations.TryGetParentByProduct(product)?.Id.ToString(); } catch { /* группа не обязательна */ }
            return new CloseItem { ProductId = product?.Id.ToString(), ProductGroupId = groupId, Name = product?.Name, Amount = amount, Sum = sum };
        }
    }

    internal static class Api
    {
        private static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        private static readonly HttpClient Http;

        static Api()
        {
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            Http = new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
        }

        public static GuestInfo Lookup(string code)
        {
            var d = Post(new Dictionary<string, object> { ["action"] = "front-lookup", ["code"] = code, ["lunch"] = true });
            var tier = d.TryGetValue("tier", out var t) ? t as Dictionary<string, object> : null;
            var tierName = tier != null && tier.TryGetValue("name", out var tn) ? Convert.ToString(tn) : "";
            var tierPct = tier != null && tier.TryGetValue("pct", out var tp) ? Convert.ToString(tp, CultureInfo.InvariantCulture) : "";
            return new GuestInfo
            {
                Name = Str(d, "name") ?? "Гость",
                CardNo = Str(d, "card_no"),
                Balance = Int(d, "balance"),
                TierText = string.IsNullOrEmpty(tierName) ? "" : $"{tierName} {tierPct}%",
                Legacy = d.TryGetValue("legacy", out var l) && l is bool b && b,
                MaxRedeemPct = Int(d, "max_redeem_pct"),
                Lunch = LunchInfo.From(d.TryGetValue("lunch", out var lu) ? lu : null),
            };
        }

        /// <summary>«Ланч в подарок»: сервер списывает штампы по свежему QR и держит подарок за заказом.</summary>
        public static string LunchGift(string qr, Guid orderId)
        {
            var d = Post(new Dictionary<string, object>
            {
                ["action"] = "front-lunch-gift", ["code"] = qr, ["venue"] = Config.Current.Venue, ["order_id"] = orderId.ToString(),
            });
            return Str(d, "id");
        }

        /// <summary>Вернуть штампы (скидку «Ланч в подарок» убрали или заказ удалён).</summary>
        public static bool LunchGiftCancel(string id)
        {
            var d = Post(new Dictionary<string, object> { ["action"] = "front-lunch-gift-cancel", ["id"] = id });
            return d.TryGetValue("returned", out var r) && r is bool b && b;
        }

        /// <summary>Оплата баллами: сервер сразу списывает баллы по свежему QR и держит их за заказом iiko.</summary>
        public static RedeemResult Redeem(string qr, Guid orderId, int points, decimal sumBefore)
        {
            var d = Post(new Dictionary<string, object>
            {
                ["action"] = "front-redeem", ["code"] = qr, ["venue"] = Config.Current.Venue,
                ["order_id"] = orderId.ToString(), ["points"] = points, ["sum"] = (int)Math.Floor(sumBefore),
            });
            return new RedeemResult { Id = Str(d, "id"), Points = Int(d, "points"), Balance = Int(d, "balance") };
        }

        /// <summary>
        /// Заказ со скидкой «Баллы Патрики» закрыт на другой кассе (гость привязан не здесь):
        /// фиксируем списание без начисления — пустой чек, сервер только закрывает удержания.
        /// </summary>
        public static void RedeemFinalize(Guid orderId, int number)
        {
            Post(new Dictionary<string, object>
            {
                ["action"] = "front-close", ["code"] = "-", ["venue"] = Config.Current.Venue,
                ["order"] = new Dictionary<string, object> { ["id"] = orderId.ToString(), ["number"] = number, ["sum"] = 0, ["items"] = new List<object>() },
            });
        }

        /// <summary>Вернуть гостю баллы (скидку убрали или заказ удалён).</summary>
        public static int RedeemCancel(string id)
        {
            var d = Post(new Dictionary<string, object> { ["action"] = "front-redeem-cancel", ["id"] = id });
            return Int(d, "returned");
        }

        /// <summary>Заказ доставки из приложения закрыт на кассе — отметить выполненным (гостю начислятся баллы).</summary>
        public static bool DeliveryDone(Guid iikoOrderId)
        {
            var d = Post(new Dictionary<string, object> { ["action"] = "front-done", ["venue"] = Config.Current.Venue, ["iiko_id"] = iikoOrderId.ToString() });
            return d.TryGetValue("found", out var f) && f is bool b && b;
        }

        public static CloseResult Close(CloseRequest r)
        {
            var body = new Dictionary<string, object>
            {
                ["action"] = "front-close",
                ["code"] = r.Code,
                ["venue"] = r.Venue,
                ["order"] = new Dictionary<string, object>
                {
                    ["id"] = r.OrderId,
                    ["number"] = r.Number,
                    ["sum"] = r.Sum,
                    ["lunchGift"] = r.LunchGift,
                    ["lunchGuests"] = r.LunchGuests ?? new List<string>(),
                    ["items"] = r.Items.Select(i => new Dictionary<string, object>
                    {
                        ["productId"] = i.ProductId,
                        ["productGroupId"] = i.ProductGroupId,
                        ["name"] = i.Name,
                        ["amount"] = i.Amount,
                        ["sum"] = i.Sum,
                    }).ToList(),
                },
            };
            var d = Post(body);
            return new CloseResult { Points = Int(d, "points"), DelayDays = Int(d, "delay_days"), Name = Str(d, "name"), Note = Str(d, "note") };
        }

        /// <summary>Новые брони и заказы из приложения для своей точки.</summary>
        public static List<Request> Inbox(string venue)
        {
            // 2.2: сначала напрямую у базы (не расходует лимит серверных функций), при сбое — по-старому
            var d = RpcOr("pos_inbox", new Dictionary<string, object> { ["p_key"] = Config.Current.PosKey, ["p_venue"] = venue },
                () => Post(new Dictionary<string, object> { ["action"] = "front-inbox", ["venue"] = venue }));
            var list = new List<Request>();
            if (d.TryGetValue("reservations", out var rs) && rs is System.Collections.IEnumerable r1)
                foreach (var x in r1) if (x is Dictionary<string, object> r) list.Add(Request.FromReservation(r));
            if (d.TryGetValue("orders", out var os) && os is System.Collections.IEnumerable o1)
                foreach (var x in o1) if (x is Dictionary<string, object> o) list.Add(Request.FromOrder(o));
            return list.Where(r => !string.IsNullOrEmpty(r.Id)).ToList();
        }

        /// <summary>2.4: брони из Яндекса — уже подтверждены сервером, кассе нужно показать их сотрудникам.</summary>
        public static List<Request> YandexNotices(string venue)
        {
            var list = new List<Request>();
            if (string.IsNullOrWhiteSpace(Config.Current.AnonKey)) return list;
            object raw;
            try
            {
                raw = RpcRaw("pos_ya_notices", new Dictionary<string, object> { ["p_key"] = Config.Current.PosKey, ["p_venue"] = venue });
            }
            catch (ApiException) { throw; }
            catch (Exception ex)
            {
                // база ещё без обновления 042 — молча работаем без броней Яндекса
                PluginContext.Log.Warn("Карта Патрики: брони Яндекса недоступны — " + ex.Message);
                return list;
            }
            if (raw is System.Collections.IEnumerable items && !(raw is string))
                foreach (var x in items) if (x is Dictionary<string, object> r) list.Add(Request.FromYandex(r));
            return list.Where(r => !string.IsNullOrEmpty(r.Id)).ToList();
        }

        /// <summary>2.4: «сотрудники видели» (резерв iiko поставлен) или «отклонить» бронь Яндекса.</summary>
        public static void YandexAck(string id, string decision, string staff, string iikoReserveId)
        {
            RpcRaw("pos_ya_ack", new Dictionary<string, object>
            {
                ["p_key"] = Config.Current.PosKey, ["p_venue"] = Config.Current.Venue, ["p_id"] = id,
                ["p_decision"] = decision, ["p_staff"] = staff ?? "", ["p_iiko_reserve_id"] = iikoReserveId,
            });
        }

        /// <summary>2.5: брони из Яндекса, по которым пора спросить сотрудника «гость пришёл?».</summary>
        public static List<Request> YandexCheckins(string venue)
        {
            var list = new List<Request>();
            if (string.IsNullOrWhiteSpace(Config.Current.AnonKey)) return list;
            object raw;
            try
            {
                raw = RpcRaw("pos_ya_checkins", new Dictionary<string, object> { ["p_key"] = Config.Current.PosKey, ["p_venue"] = venue });
            }
            catch (ApiException) { throw; }
            catch (Exception ex)
            {
                // база ещё без обновления 043 — работаем без опроса «пришёл?»
                PluginContext.Log.Warn("Карта Патрики: опрос «гость пришёл?» недоступен — " + ex.Message);
                return list;
            }
            if (raw is System.Collections.IEnumerable items && !(raw is string))
                foreach (var x in items) if (x is Dictionary<string, object> r) list.Add(Request.FromYandexCheckin(r));
            return list.Where(r => !string.IsNullOrEmpty(r.Id)).ToList();
        }

        /// <summary>2.5: ответ сотрудника по брони Яндекса: came | noshow | late.</summary>
        public static void YandexCheckin(string reservationId, string answer, string staff)
        {
            RpcRaw("pos_ya_checkin", new Dictionary<string, object>
            {
                ["p_key"] = Config.Current.PosKey, ["p_venue"] = Config.Current.Venue, ["p_id"] = reservationId,
                ["p_answer"] = answer, ["p_staff"] = staff ?? "",
            });
        }

        /// <summary>Решение официанта: action = front-reserve | front-order, decision = confirm/decline | accept/decline.</summary>
        public static Dictionary<string, object> Decide(string action, string id, string decision, string staff, string table, string iikoId, string iikoNumber, string tableId = null)
        {
            var body = new Dictionary<string, object>
            {
                ["action"] = action, ["venue"] = Config.Current.Venue, ["id"] = id, ["decision"] = decision, ["staff"] = staff ?? "",
            };
            if (!string.IsNullOrEmpty(table)) body["table"] = table;
            if (!string.IsNullOrEmpty(tableId)) body["table_id"] = tableId; // 2.4: стол занят — Яндекс его не предложит
            if (!string.IsNullOrEmpty(iikoId)) body["iiko_id"] = iikoId;
            if (!string.IsNullOrEmpty(iikoNumber)) body["iiko_number"] = iikoNumber;
            return Post(body);
        }

        /* ---------- заказы официантов (функция waiter рядом с iiko) ---------- */
        private static string WaiterUrl => System.Text.RegularExpressions.Regex.Replace(Config.Current.ApiUrl ?? "", @"/iiko/?$", "/waiter");

        internal static string Serialize(object o) => Json.Serialize(o);

        /// <summary>Пульс кассы + снимок столов (если изменился); в ответ — новые заказы официантов.</summary>
        public static List<WaiterOrder> WaiterPoll(string venue, Dictionary<string, object> tables, object menu = null)
        {
            var version = typeof(Api).Assembly.GetName().Version?.ToString();
            var args = new Dictionary<string, object> { ["p_key"] = Config.Current.PosKey, ["p_venue"] = venue, ["p_version"] = version };
            if (tables != null) args["p_tables"] = tables;
            if (menu != null) args["p_menu"] = menu; // меню кассы — приложение официантов показывает его один в один
            var d = RpcOr("pos_poll", args, () =>
            {
                var body = new Dictionary<string, object> { ["action"] = "pos_poll", ["venue"] = venue, ["version"] = version };
                if (tables != null) body["tables"] = tables;
                if (menu != null) body["menu"] = menu;
                return Post(body, WaiterUrl);
            });
            var list = new List<WaiterOrder>();
            if (d.TryGetValue("orders", out var os) && os is System.Collections.IEnumerable items)
                foreach (var x in items) if (x is Dictionary<string, object> o) list.Add(WaiterOrder.From(o));
            return list.Where(o => !string.IsNullOrEmpty(o.Id)).ToList();
        }

        public static void WaiterResult(string id, bool ok, string error, Guid? orderId, int number, string kind)
        {
            var body = new Dictionary<string, object> { ["action"] = "pos_result", ["venue"] = Config.Current.Venue, ["id"] = id, ["ok"] = ok };
            if (!string.IsNullOrEmpty(error)) body["error"] = error;
            if (orderId.HasValue) body["iikoOrderId"] = orderId.Value.ToString();
            if (number > 0) body["number"] = number;
            if (!string.IsNullOrEmpty(kind)) body["kind"] = kind;
            Post(body, WaiterUrl);
        }

        /* ---------- 2.2: прямые запросы к базе (RPC) — не входят в лимит вызовов функций Supabase ---------- */
        // https://api.patrikipab.ru/functions/v1/iiko → https://api.patrikipab.ru
        private static string RestBase => System.Text.RegularExpressions.Regex.Replace(Config.Current.ApiUrl ?? "", @"(/functions/v1/.*)?/*$", "");
        private static DateTime rpcOffUntil = DateTime.MinValue;

        /// <summary>RPC в базе; если его нет или база не ответила понятно — запасной путь через серверную функцию.</summary>
        private static Dictionary<string, object> RpcOr(string fn, Dictionary<string, object> args, Func<Dictionary<string, object>> fallback)
        {
            if (DateTime.Now < rpcOffUntil || string.IsNullOrWhiteSpace(Config.Current.AnonKey)) return fallback();
            try { return Rpc(fn, args); }
            catch (ApiException) { throw; }                 // ошибка по существу (неверный ключ и т.п.) — как раньше
            catch (Exception ex)
            {
                // RPC недоступен (старая база, сеть) — 10 минут работаем по-старому
                rpcOffUntil = DateTime.Now.AddMinutes(10);
                PluginContext.Log.Warn($"Карта Патрики: запрос к базе {fn} не прошёл ({ex.Message}) — 10 минут через серверную функцию");
                return fallback();
            }
        }

        /// <summary>2.4: RPC, который возвращает не объект (массив, строку) — ответ как есть.</summary>
        internal static object RpcRaw(string fn, Dictionary<string, object> args)
        {
            var cfg = Config.Current;
            var payload = Json.Serialize(args);
            using (var res = SendWithFallback(RestBase + "/rest/v1/rpc/" + fn, u =>
            {
                var req = new HttpRequestMessage(HttpMethod.Post, u) { Content = new StringContent(payload, Encoding.UTF8, "application/json") };
                req.Headers.Add("apikey", cfg.AnonKey);
                req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + cfg.AnonKey);
                return req;
            }, null))
            {
                var text = res.Content.ReadAsStringAsync().GetAwaiter().GetResult();
                object d;
                try { d = Json.Deserialize<object>(text); }
                catch { throw new HttpRequestException($"База ответила {(int)res.StatusCode}"); }
                if (res.IsSuccessStatusCode) return d;
                var err = d as Dictionary<string, object> ?? new Dictionary<string, object>();
                if (err.TryGetValue("code", out var code) && Convert.ToString(code) == "P0001")
                    throw new ApiException(Str(err, "message") ?? "Ошибка сервера");
                throw new HttpRequestException($"База ответила {(int)res.StatusCode}: {Str(err, "message")}");
            }
        }

        internal static Dictionary<string, object> Rpc(string fn, Dictionary<string, object> args)
        {
            var cfg = Config.Current;
            var payload = Json.Serialize(args);
            using (var res = SendWithFallback(RestBase + "/rest/v1/rpc/" + fn, u =>
            {
                var req = new HttpRequestMessage(HttpMethod.Post, u) { Content = new StringContent(payload, Encoding.UTF8, "application/json") };
                req.Headers.Add("apikey", cfg.AnonKey);
                req.Headers.TryAddWithoutValidation("Authorization", "Bearer " + cfg.AnonKey);
                return req;
            }, null))
            {
                var text = res.Content.ReadAsStringAsync().GetAwaiter().GetResult();
                Dictionary<string, object> d;
                try { d = Json.Deserialize<Dictionary<string, object>>(text) ?? new Dictionary<string, object>(); }
                catch { throw new HttpRequestException($"База ответила {(int)res.StatusCode}"); }
                if (res.IsSuccessStatusCode) return d;
                // ошибка из самой функции в базе (raise exception) — код P0001
                if (d.TryGetValue("code", out var code) && Convert.ToString(code) == "P0001")
                    throw new ApiException(Str(d, "message") ?? "Ошибка сервера");
                throw new HttpRequestException($"База ответила {(int)res.StatusCode}: {Str(d, "message")}");
            }
        }

        /* ---------- 2.3: запасной адрес сервера ----------
           Основной адрес — российский (api.patrikipab.ru, пересылка на хостинге Reg.ru). Если до него нет
           соединения или пересылка ответила 502 (до Supabase запрос не дошёл) — повторяем напрямую в Supabase
           и 5 минут ходим туда сразу. Тайм-аут без ответа не повторяем: запрос мог дойти, операцию не задваиваем. */
        internal const string FallbackBase = "https://db.patrikipab.ru";
        private static DateTime directUntil = DateTime.MinValue;

        private static string Direct(string url, string action)
        {
            var path = System.Text.RegularExpressions.Regex.Replace(url ?? "", @"^https?://[^/]+", "");
            if (path == "" || path == "/")   // старая настройка «на корень»: пересылка сама выбирала функцию
                path = (action ?? "").StartsWith("pos_") ? "/functions/v1/waiter" : "/functions/v1/iiko";
            return FallbackBase + path;
        }

        private static HttpResponseMessage SendWithFallback(string url, Func<string, HttpRequestMessage> make, string action)
        {
            var isDirect = (url ?? "").StartsWith(FallbackBase, StringComparison.OrdinalIgnoreCase);
            if (!isDirect && DateTime.Now < directUntil) return Http.SendAsync(make(Direct(url, action))).GetAwaiter().GetResult();
            HttpResponseMessage res;
            try { res = Http.SendAsync(make(url)).GetAwaiter().GetResult(); }
            catch (HttpRequestException ex) when (!isDirect)
            {
                directUntil = DateTime.Now.AddMinutes(5);
                PluginContext.Log.Warn($"Карта Патрики: нет связи с {url} ({ex.Message}) — 5 минут напрямую через Supabase");
                return Http.SendAsync(make(Direct(url, action))).GetAwaiter().GetResult();
            }
            if (!isDirect && (int)res.StatusCode == 502)
            {
                res.Dispose();
                directUntil = DateTime.Now.AddMinutes(5);
                PluginContext.Log.Warn($"Карта Патрики: пересылка {url} ответила 502 — 5 минут напрямую через Supabase");
                return Http.SendAsync(make(Direct(url, action))).GetAwaiter().GetResult();
            }
            return res;
        }

        internal static Dictionary<string, object> Post(Dictionary<string, object> body, string url = null)
        {
            var cfg = Config.Current;
            var payload = Json.Serialize(body);
            var action = body.TryGetValue("action", out var a) ? Convert.ToString(a) : "";
            using (var res = SendWithFallback(url ?? cfg.ApiUrl, u =>
            {
                var req = new HttpRequestMessage(HttpMethod.Post, u) { Content = new StringContent(payload, Encoding.UTF8, "application/json") };
                req.Headers.Add("x-pos-key", cfg.PosKey);
                return req;
            }, action))
            {
                var text = res.Content.ReadAsStringAsync().GetAwaiter().GetResult();
                Dictionary<string, object> d;
                try { d = Json.Deserialize<Dictionary<string, object>>(text) ?? new Dictionary<string, object>(); }
                catch { throw new HttpRequestException($"Сервер ответил {(int)res.StatusCode}"); }
                if (d.TryGetValue("error", out var err) && err != null) throw new ApiException(Convert.ToString(err));
                if (!res.IsSuccessStatusCode) throw new HttpRequestException($"Сервер ответил {(int)res.StatusCode}");
                return d;
            }
        }

        private static string Str(Dictionary<string, object> d, string k) => d.TryGetValue(k, out var v) && v != null ? Convert.ToString(v) : null;
        internal static int IntOf(Dictionary<string, object> d, string k) => Int(d, k);
        private static int Int(Dictionary<string, object> d, string k)
        {
            if (!d.TryGetValue(k, out var v) || v == null) return 0;
            try { return Convert.ToInt32(v, CultureInfo.InvariantCulture); } catch { return 0; }
        }
    }

    /// <summary>Настройки: patriki.json в папке настроек плагинов iikoFront.</summary>
    public sealed class Config
    {
        public string ApiUrl { get; set; } = "https://api.patrikipab.ru/functions/v1/iiko";
        public string PosKey { get; set; } = "";
        // 2.2: публичный ключ приложения (тот же, что в приложении гостей) — для прямых запросов к базе
        public string AnonKey { get; set; } = "sb_publishable_PhI0d9qM0Hp7KrERGKHQfg_668fWJMv";
        public string Venue { get; set; } = "petrogradka";

        // Заявки из приложения (брони и доставка) — включать ТОЛЬКО на главной кассе точки
        public bool Inbox { get; set; } = false;
        // Стол, на который ставятся заказы доставки из приложения (название или номер стола в iiko)
        public string DeliveryTable { get; set; } = "Доставка";
        // Как часто спрашивать сервер о новых заявках, секунд
        public int PollSeconds { get; set; } = 15;
        // Скидка iiko для оплаты баллами: тип скидки «на произвольную сумму» с таким названием (пусто — оплата баллами выключена)
        public string RedeemDiscount { get; set; } = "Баллы Патрики";
        // Тип оплаты iiko для оплаты баллами (1.7): если такой тип оплаты есть — баллы проводятся ОПЛАТОЙ
        // (видно отдельной строкой в отчёте 48 «Итого по смене»), иначе — по-старому скидкой RedeemDiscount
        public string RedeemPayment { get; set; } = "Баллы Патрики";
        // 2.0: скидка iiko «на произвольную сумму» для бесплатного ланча (ланч-карта)
        public string LunchGiftDiscount { get; set; } = "Ланч в подарок";

        public bool IsReady => !string.IsNullOrWhiteSpace(PosKey) && !string.IsNullOrWhiteSpace(ApiUrl);

        private static Config current;
        public static Config Current => current ?? (current = Load());

        // Файл настроек ищем сначала рядом с плагином (Plugins\Resto.Front.Api.Patriki\patriki.json),
        // затем в папке настроек плагинов iikoFront.
        private static string LocalPath => System.IO.Path.Combine(System.IO.Path.GetDirectoryName(typeof(Config).Assembly.Location) ?? "", "patriki.json");
        public static string Path => File.Exists(LocalPath) ? LocalPath : System.IO.Path.Combine(PluginContext.Integration.GetConfigsDirectoryPath(), "patriki.json");

        private static Config Load()
        {
            var json = new JavaScriptSerializer();
            try
            {
                if (File.Exists(Path))
                {
                    var c = json.Deserialize<Config>(File.ReadAllText(Path, Encoding.UTF8)) ?? new Config();
                    PluginContext.Log.Info($"Карта Патрики: настройки из {Path}, заведение {c.Venue}, ключ {(c.IsReady ? "указан" : "НЕ указан")}, заявки из приложения: {(c.Inbox ? "ВКЛ (главная касса)" : "выкл")}, оплата баллами: тип оплаты «{c.RedeemPayment}», запасной вариант — скидка «{c.RedeemDiscount}»");
                    return c;
                }
                var def = new Config();
                Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path));
                File.WriteAllText(Path, json.Serialize(def), Encoding.UTF8);
                PluginContext.Log.Warn($"Карта Патрики: создан файл настроек {Path} — впишите posKey и перезапустите iikoFront");
                return def;
            }
            catch (Exception ex)
            {
                PluginContext.Log.Error("Карта Патрики: не удалось прочитать настройки", ex);
                return new Config();
            }
        }
    }
}
