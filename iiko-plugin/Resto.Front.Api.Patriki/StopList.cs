using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using Resto.Front.Api.Data.Assortment;

namespace Resto.Front.Api.Patriki
{
    /// <summary>
    /// 2.6: стоп-лист кассы для приложения официантов. Ведут его только на кассе (iikoFront);
    /// плагин отдаёт серверу остатки и перед созданием заказа сверяется с кассой ещё раз.
    /// </summary>
    internal static class StopList
    {
        private static DateTime lastWarn = DateTime.MinValue;

        /// <summary>Снимок для сервера: [{id, sizeId, left}]. null — касса не ответила, на сервере остаётся прежний.</summary>
        public static List<object> Build()
        {
            try
            {
                return PluginContext.Operations.GetStopListProductsRemainingAmounts()
                    .Where(x => x.Key.Product != null)
                    .Select(x => new { Id = x.Key.Product.Id.ToString(), Size = x.Key.ProductSize?.Id.ToString(), Left = x.Value })
                    .OrderBy(x => x.Id, StringComparer.Ordinal).ThenBy(x => x.Size, StringComparer.Ordinal)
                    .Select(x => (object)new Dictionary<string, object> { ["id"] = x.Id, ["sizeId"] = x.Size, ["left"] = x.Left })
                    .ToList();
            }
            catch (Exception ex) { Warn(ex); return null; }
        }

        /// <summary>Остатки на эту секунду. Пусто, если касса не ответила: тогда решает сама касса при создании заказа.</summary>
        public static Left Now()
        {
            var d = new Dictionary<string, decimal>();
            try
            {
                foreach (var x in PluginContext.Operations.GetStopListProductsRemainingAmounts())
                    if (x.Key.Product != null) d[Key(x.Key.Product, x.Key.ProductSize)] = x.Value;
            }
            catch (Exception ex) { Warn(ex); }
            return new Left(d);
        }

        private static string Key(IProduct p, IProductSize s) => p.Id + "|" + (s == null ? "" : s.Id.ToString());

        private static void Warn(Exception ex)
        {
            if (DateTime.Now - lastWarn < TimeSpan.FromMinutes(10)) return;
            lastWarn = DateTime.Now;
            PluginContext.Log.Warn("Официанты Патрики: стоп-лист кассы недоступен — " + ex.Message);
        }

        internal sealed class Left
        {
            private readonly Dictionary<string, decimal> left;
            public Left(Dictionary<string, decimal> d) { left = d; }

            /// <summary>Сколько из want можно продать; взятое вычитается, чтобы две строки заказа не поделили одну порцию.</summary>
            public decimal Take(IProduct p, IProductSize size, decimal want)
            {
                // стоп может стоять на размере или на блюде целиком
                var keys = new[] { Key(p, size), Key(p, null) }.Distinct().Where(left.ContainsKey).ToList();
                if (keys.Count == 0) return want;
                var can = keys.Min(k => left[k]);
                if (can <= 0) return 0;
                // штучное блюдо — целыми порциями
                if (want == decimal.Truncate(want)) can = decimal.Truncate(can);
                var got = Math.Min(want, can);
                foreach (var k in keys) left[k] -= got;
                return got;
            }
        }

        public static string Num(decimal d) => d.ToString("0.###", CultureInfo.GetCultureInfo("ru-RU"));
    }
}
