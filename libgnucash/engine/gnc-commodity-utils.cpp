/********************************************************************\
 * gnc-commodity-utils.cpp -- exchange-rate and price-list helpers   *
 *                            used by the report system.            *
 *                                                                  *
 * Ported from gnucash/report/commodity-utilities.scm               *
 * Copyright 2001 Christian Stimming <stimming@tu-harburg.de>       *
 *                                                                  *
 * This program is free software; you can redistribute it and/or    *
 * modify it under the terms of the GNU General Public License as   *
 * published by the Free Software Foundation; either version 2 of   *
 * the License, or (at your option) any later version.              *
 *                                                                  *
 * This program is distributed in the hope that it will be useful,  *
 * but WITHOUT ANY WARRANTY; without even the implied warranty of   *
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the    *
 * GNU General Public License for more details.                     *
 *                                                                  *
 * You should have received a copy of the GNU General Public License*
 * along with this program; if not, contact:                        *
 *                                                                  *
 * Free Software Foundation           Voice:  +1-617-542-5942       *
 * 51 Franklin Street, Fifth Floor    Fax:    +1-617-542-2652       *
 * Boston, MA  02110-1301,  USA       gnu@gnu.org                   *
\********************************************************************/

#include <config.h>

#include <algorithm>
#include <iterator>
#include <vector>
#include <stdexcept>
#include <string>

#include "gnc-commodity-utils.hpp"
#include "gnc-engine.h"
#include "gnc-euro.h"
#include "Split.h"
#include "Transaction.h"

static QofLogModule log_module = GNC_MOD_ENGINE;

/* Where the Scheme used assoc/equal? the identity of the commodity pointer
 * is what mattered; keep that distinct from gnc_commodity_equiv. */
static inline bool
same (const gnc_commodity* a, const gnc_commodity* b) { return a == b; }

static inline bool
equiv (const gnc_commodity* a, const gnc_commodity* b)
{
    return gnc_commodity_equiv (a, b);
}

static inline bool
is_zero (const GncRational& r) { return r.num().isZero(); }

static const GncRational zero {0, 1};

static std::string
monetary_str (const gnc_commodity* comm, const GncRational& amt)
{
    char* s = gnc_numeric_to_string (static_cast<gnc_numeric>(amt));
    std::string rv {s ? s : "?"};
    g_free (s);
    rv += ' ';
    rv += comm ? gnc_commodity_get_mnemonic (comm) : "?";
    return rv;
}

/* ------------------------------------------------------------------ */

SplitsVec
gnc_get_match_commodity_splits (const AccountVec& accounts,
                                std::optional<time64> end_date,
                                const gnc_commodity* comm, bool sort)
{
    SplitsVec rv;

    auto maybe_accumulate = [&rv, comm](Split* s)
    {
        auto txn_comm{xaccTransGetCurrency (xaccSplitGetParent (s))};
        auto acc_comm{xaccAccountGetCommodity (xaccSplitGetAccount (s))};
        if ((xaccSplitGetReconcile (s) != VREC) &&
            (txn_comm != acc_comm) &&
            (!comm || comm == txn_comm || comm == acc_comm))
            rv.push_back (s);
    };

    for (auto acc : accounts)
        gnc_account_foreach_split_between_dates (acc, {}, end_date, false,
                                                 maybe_accumulate);

    if (sort)
        std::sort (rv.begin(), rv.end(),
                   [](auto a, auto b){ return xaccSplitOrder (a, b) < 0; });
    return rv;
}

/* ------------------------------------------------------------------ */

std::optional<GncRational>
gnc_exchange_by_euro (const gnc_commodity* foreign, const GncRational& amount,
                      const gnc_commodity* domestic)
{
    if (!gnc_is_euro_currency (domestic) || !gnc_is_euro_currency (foreign))
        return {};

    /* The conversion functions take a gnc_numeric, as the Scheme did, so
     * hand over the reduced form to get identical rounding. */
    auto eur = gnc_convert_to_euro (foreign,
                                    static_cast<gnc_numeric>(amount.reduce()));
    return GncRational {gnc_convert_from_euro (domestic, eur)};
}

/* ------------------------------------------------------------------ */
/* Price lists                                                        */
/* ------------------------------------------------------------------ */

namespace
{
struct SplitInfo
{
    GncRational share;      /* |amount| */
    GncRational value;      /* |value| */
    const gnc_commodity* txn_comm;
    const gnc_commodity* acc_comm;
    time64 date;
};

SplitInfo
split_info (const Split* s)
{
    auto txn = xaccSplitGetParent (s);
    return { GncRational {xaccSplitGetAmount (s)}.abs(),
             GncRational {xaccSplitGetValue (s)}.abs(),
             xaccTransGetCurrency (txn),
             xaccAccountGetCommodity (xaccSplitGetAccount (s)),
             xaccTransGetDate (txn) };
}

void
warn_no_exchange (const char* who, const gnc_commodity* txn_comm,
                  const GncRational& value, const gnc_commodity* price_comm,
                  const GncRational& share, const gnc_commodity* report_comm)
{
    PWARN ("%s: Sorry, currency exchange not yet implemented: %s "
           "(buying %s) =? %s", who,
           monetary_str (txn_comm, value).c_str(),
           monetary_str (price_comm, share).c_str(),
           monetary_str (report_comm, zero).c_str());
}
}

GncPriceList
gnc_commodity_totalavg_prices (const SplitsVec& splits,
                               const gnc_commodity* price_commodity,
                               const gnc_commodity* report_currency,
                               bool hide_warnings)
{
    GncPriceList result;
    GncRational tot_foreign {zero}, tot_domestic {zero};

    for (auto s : splits)
    {
        auto [share, value, txn_comm, acc_comm, date] = split_info (s);

        if (is_zero (share) || is_zero (value))
            continue;

        GncRational new_foreign, new_domestic;

        if (equiv (acc_comm, report_currency))
        {
            new_foreign = tot_foreign + value;
            new_domestic = tot_domestic + share;
        }
        else if (equiv (txn_comm, report_currency))
        {
            new_foreign = tot_foreign + share;
            new_domestic = tot_domestic + value;
        }
        else if (auto amt = gnc_exchange_by_euro (txn_comm, value, report_currency))
        {
            new_foreign = tot_foreign + share;
            new_domestic = tot_domestic + *amt;
        }
        else
        {
            if (!hide_warnings)
                warn_no_exchange ("gnc:get-commodity-totalavg-prices", txn_comm,
                                  value, price_commodity, share, report_currency);
            continue;
        }

        tot_foreign = new_foreign;
        tot_domestic = new_domestic;
        result.push_back ({date, new_domestic / new_foreign});
    }
    return result;
}

GncPriceList
gnc_commodity_totalavg_prices (const AccountVec& accounts,
                               std::optional<time64> end_date,
                               const gnc_commodity* price_commodity,
                               const gnc_commodity* report_currency,
                               bool hide_warnings)
{
    return gnc_commodity_totalavg_prices (
        gnc_get_match_commodity_splits (accounts, end_date, price_commodity, true),
        price_commodity, report_currency, hide_warnings);
}

GncPriceList
gnc_commodity_inst_prices (const AccountVec& accounts,
                           std::optional<time64> end_date,
                           const gnc_commodity* price_commodity,
                           const gnc_commodity* report_currency)
{
    GncPriceList result;

    for (auto s : gnc_get_match_commodity_splits (accounts, end_date,
                                                  price_commodity, true))
    {
        auto [share, value, txn_comm, acc_comm, date] = split_info (s);

        if (is_zero (share) || is_zero (value))
            continue;

        if (equiv (acc_comm, report_currency))
            result.push_back ({date, share / value});
        else if (equiv (txn_comm, report_currency))
            result.push_back ({date, value / share});
        else if (auto amt = gnc_exchange_by_euro (txn_comm, value, report_currency))
            result.push_back ({date, *amt / share});
        else
            warn_no_exchange ("get-commodity-inst-prices", txn_comm, value,
                              price_commodity, share, report_currency);
    }
    return result;
}

std::vector<std::pair<const gnc_commodity*, GncPriceList>>
gnc_commoditylist_totalavg_prices (const AccountVec& accounts,
                                   const std::vector<const gnc_commodity*>& commodities,
                                   const gnc_commodity* report_currency,
                                   std::optional<time64> end_date,
                                   bool hide_warnings,
                                   const std::function<void(double)>& progress)
{
    auto interesting = gnc_get_match_commodity_splits (accounts, end_date,
                                                       nullptr, true);

    std::vector<const gnc_commodity*> unique;
    for (auto c : commodities)
        if (std::find (unique.begin(), unique.end(), c) == unique.end())
            unique.push_back (c);

    std::vector<std::pair<const gnc_commodity*, GncPriceList>> result;
    result.reserve (unique.size());

    for (size_t i = 0; i < unique.size(); ++i)
    {
        auto c = unique[i];
        if (progress)
            progress (static_cast<double>(i) / unique.size());

        SplitsVec relevant;
        std::copy_if (interesting.begin(), interesting.end(),
                      std::back_inserter (relevant), [c](const Split* s)
                      {
                          return equiv (c, xaccTransGetCurrency (xaccSplitGetParent (s))) ||
                                 equiv (c, xaccAccountGetCommodity (xaccSplitGetAccount (s)));
                      });

        result.emplace_back (c, gnc_commodity_totalavg_prices (relevant, c,
                                                               report_currency,
                                                               hide_warnings));
    }
    return result;
}

/* ------------------------------------------------------------------ */
/* Exchange totals                                                    */
/* ------------------------------------------------------------------ */

namespace
{
/* The lists below are stored oldest first, whereas the Scheme original
 * consed onto the front. "Newest first" is therefore reverse iteration,
 * and the Scheme's first match (assoc) is the last match here. */
using Totals = std::vector<GncExchangeTotal>;

template <typename C>
struct Reversed
{
    C& c;
    auto begin() const { return c.rbegin(); }
    auto end() const { return c.rend(); }
};
template <typename C> Reversed<C> newest_first (C& c) { return {c}; }

/* Last element satisfying pred (the first in Scheme order), or c.end(). */
template <typename C, typename Pred>
auto
rfind_if (C& c, Pred pred)
{
    auto it = std::find_if (c.rbegin(), c.rend(), pred);
    return it == c.rend() ? c.end() : std::prev (it.base());
}

auto
find_entry (GncExchangeSumList& sumlist, const gnc_commodity* key)
{
    return rfind_if (sumlist, [key](const auto& e){ return same (e.key, key); });
}

auto
find_pair (std::vector<GncExchangePair>& pairs, const gnc_commodity* other)
{
    return rfind_if (pairs, [other](const auto& p){ return same (p.other, other); });
}

auto
find_total (Totals& totals, const gnc_commodity* comm)
{
    return rfind_if (totals, [comm](const auto& t){ return same (t.commodity, comm); });
}

/* Record that @a a units of @a other equal @a b units of @a key. If there
 * is already a pair for @a other under @a key, add to it in place;
 * otherwise create it and make the entry the newest of the list. */
void
accumulate (GncExchangeSumList& sumlist, GncExchangeSumList::iterator entry,
            const gnc_commodity* other, const GncRational& a, const GncRational& b)
{
    auto pair = find_pair (entry->pairs, other);
    if (pair != entry->pairs.end())
    {
        pair->a += a;
        pair->b += b;
        return;
    }
    entry->pairs.push_back ({other, a, b});
    std::rotate (entry, std::next (entry), sumlist.end());
}

GncExchangeTotals
get_totals (const AccountVec& accounts, const gnc_commodity* report_commodity,
            std::optional<time64> end_date, bool hide_warnings, bool cost)
{
    GncExchangeSumList sumlist;
    sumlist.push_back ({report_commodity, {}});

    for (auto s : gnc_get_match_commodity_splits (accounts, end_date, nullptr, false))
    {
        auto acct = xaccSplitGetAccount (s);
        if (cost && xaccAccountGetType (acct) == ACCT_TYPE_TRADING)
            continue;

        auto txn_comm = xaccTransGetCurrency (xaccSplitGetParent (s));
        auto acc_comm = xaccAccountGetCommodity (acct);
        GncRational share {xaccSplitGetAmount (s)};
        GncRational value {xaccSplitGetValue (s)};

        if (!cost)
        {
            share = share.abs();
            value = value.abs();
            /* Without shares this is not a buy or sell; ignore it. */
            if (is_zero (share))
                continue;
        }

        if (auto e = find_entry (sumlist, txn_comm); e != sumlist.end())
            accumulate (sumlist, e, acc_comm, share, value);
        else if (auto e2 = find_entry (sumlist, acc_comm); e2 != sumlist.end())
            accumulate (sumlist, e2, txn_comm,
                        cost ? -value : value, cost ? -share : share);
        else
            sumlist.push_back ({acc_comm,
                                 {{txn_comm,
                                   cost ? -value : value,
                                   cost ? -share : share}}});
    }
    return gnc_resolve_unknown_comm (sumlist, report_commodity, hide_warnings);
}

GncRational
make_newrate_b (const GncRational& un_to_known, const GncRational& known_a,
                const GncRational& known_b)
{
    /* (un->known * known-b) / known-a, or 0 if known-a is zero */
    if (is_zero (known_a))
        return zero;
    return (un_to_known * known_b) / known_a;
}
}

GncExchangeTotals
gnc_resolve_unknown_comm (const GncExchangeSumList& sumlist,
                          const gnc_commodity* report_commodity,
                          bool hide_warnings)
{
    /* reportlist starts as the pairs recorded against the report commodity,
     * which are already in the form we want to produce. */
    auto start = std::find_if (sumlist.rbegin(), sumlist.rend(),
                               [report_commodity](const auto& e)
                               { return same (e.key, report_commodity); });
    if (start == sumlist.rend())
        throw std::invalid_argument ("gnc_resolve_unknown_comm: sumlist has no "
                                     "entry for the report commodity");

    Totals reportlist;
    for (const auto& p : start->pairs)  /* oldest first, like reportlist */
        reportlist.push_back ({p.other, p.a, p.b});

    /* Euro triangulation of K's b into the report commodity, as a "known
     * pair": b units of K are worth the converted amount. */
    struct Known { GncRational a; GncRational b; };

    for (const auto& entry : newest_first (sumlist))
    {
        auto K = entry.key;
        if (equiv (K, report_commodity))
            continue;

        for (const auto& pair : newest_first (entry.pairs))
        {
            auto O = pair.other;

            /* The report commodity showed up on the wrong side: just add the
             * mirror image to the reportlist. */
            if (equiv (O, report_commodity))
            {
                reportlist.push_back ({K, pair.b, pair.a});
                continue;
            }

            /* Can we express K, or O, in the report commodity already? */
            std::optional<Known> known_k;
            if (auto it = find_total (reportlist, K); it != reportlist.end())
                known_k = Known {it->a, it->b};
            else if (auto euro = gnc_exchange_by_euro (K, pair.b, report_commodity))
                known_k = Known {pair.b, *euro};

            std::optional<Known> known_o;
            if (auto it = find_total (reportlist, O); it != reportlist.end())
                known_o = Known {it->a, it->b};

            if (!known_k && !known_o)
            {
                if (!hide_warnings)
                    PWARN ("gnc:resolve-unknown-comm: can't calculate rate for "
                           "%s = %s to %s",
                           monetary_str (O, pair.a).c_str(),
                           monetary_str (K, pair.b).c_str(),
                           monetary_str (report_commodity, zero).c_str());
            }
            else if (known_k && known_o)
            {
                /* Both found: something went wrong upstream. */
                if (!hide_warnings)
                    PWARN ("gnc:resolve-unknown-comm: Oops - exchange rate "
                           "ambiguity error: %s = %s",
                           monetary_str (O, pair.a).c_str(),
                           monetary_str (K, pair.b).c_str());
            }
            else if (known_k)
                reportlist.push_back ({O, pair.a,
                                        make_newrate_b (pair.b, known_k->a,
                                                        known_k->b)});
            else
                reportlist.push_back ({K, pair.b,
                                        make_newrate_b (pair.a, known_o->a,
                                                        known_o->b)});
        }
    }
    /* callers see the Scheme order: newest first */
    return {reportlist.rbegin(), reportlist.rend()};
}

GncExchangeTotals
gnc_get_exchange_totals (const AccountVec& accounts,
                         const gnc_commodity* report_commodity,
                         std::optional<time64> end_date, bool hide_warnings)
{
    return get_totals (accounts, report_commodity, end_date, hide_warnings, false);
}

GncExchangeTotals
gnc_get_exchange_cost_totals (const AccountVec& accounts,
                              const gnc_commodity* report_commodity,
                              std::optional<time64> end_date, bool hide_warnings)
{
    return get_totals (accounts, report_commodity, end_date, hide_warnings, true);
}

std::vector<std::pair<const gnc_commodity*, GncRational>>
gnc_make_exchange_alist (const AccountVec& accounts,
                         const gnc_commodity* report_commodity,
                         std::optional<time64> end_date)
{
    std::vector<std::pair<const gnc_commodity*, GncRational>> rv;
    for (const auto& t : gnc_get_exchange_totals (accounts, report_commodity,
                                                  end_date))
        rv.emplace_back (t.commodity, (t.b / t.a).abs());
    return rv;
}

std::vector<std::pair<const gnc_commodity*, GncRational>>
gnc_make_exchange_cost_alist (const AccountVec& accounts,
                              const gnc_commodity* report_commodity,
                              std::optional<time64> end_date, bool hide_warnings)
{
    std::vector<std::pair<const gnc_commodity*, GncRational>> rv;
    for (const auto& t : gnc_get_exchange_cost_totals (accounts, report_commodity,
                                                       end_date, hide_warnings))
        rv.emplace_back (t.commodity,
                         is_zero (t.a) ? zero : (t.b / t.a).abs());
    return rv;
}
