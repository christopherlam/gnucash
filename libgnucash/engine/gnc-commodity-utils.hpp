/********************************************************************\
 * gnc-commodity-utils.hpp -- exchange-rate and price-list helpers   *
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

/** @file gnc-commodity-utils.hpp
 *  @brief Derive exchange rates and price histories from the splits
 *  that already exist in a book.
 *
 *  All arithmetic is carried out with GncRational (128-bit numerator and
 *  denominator) and is exact: no rounding is performed except where the
 *  Euro conversion rules require it. Exceeding 128 bits raises
 *  std::overflow_error, division by zero raises std::underflow_error.
 *
 *  Commodities are compared by pointer identity wherever the original
 *  Scheme used assoc/equal?, and with gnc_commodity_equiv() wherever it
 *  used gnc-commodity-equiv; the two are not interchangeable.
 */

#ifndef GNC_COMMODITY_UTILS_HPP
#define GNC_COMMODITY_UTILS_HPP

#include <functional>
#include <optional>
#include <utility>
#include <vector>

#include "Account.hpp"          /* AccountVec, SplitsVec */
#include "gnc-commodity.h"
#include "gnc-rational.hpp"
#include "qof.h"

/* ------------------------------------------------------------------ *
 * Splits involving two different commodities
 * ------------------------------------------------------------------ */

/** All non-voided splits in @a accounts, posted on or before @a end_date
 *  (no limit if empty), whose transaction currency differs from the
 *  account commodity. If @a comm is not null at least one of the two
 *  must be @a comm. Sorted with xaccSplitOrder() if @a sort.
 */
SplitsVec gnc_get_match_commodity_splits (const AccountVec& accounts,
                                          std::optional<time64> end_date,
                                          const gnc_commodity* comm,
                                          bool sort);

/* ------------------------------------------------------------------ *
 * Euro
 * ------------------------------------------------------------------ */

/** Convert @a amount of @a foreign to @a domestic through the Euro
 *  (triangulation as mandated by EC Regulation 1103/97).
 *  @return empty unless both are Euro-zone currencies.
 */
std::optional<GncRational>
gnc_exchange_by_euro (const gnc_commodity* foreign, const GncRational& amount,
                      const gnc_commodity* domestic);

/* ------------------------------------------------------------------ *
 * Price lists
 * ------------------------------------------------------------------ */

struct GncPricePoint
{
    time64 date;
    GncRational price;
};
using GncPriceList = std::vector<GncPricePoint>;

/** Running (total-average) price of @a price_commodity measured in
 *  @a report_currency, one point per usable split in @a splits, which
 *  must already be sorted by date. Splits that cannot be converted are
 *  skipped with a warning unless @a hide_warnings.
 */
GncPriceList
gnc_commodity_totalavg_prices (const SplitsVec& splits,
                               const gnc_commodity* price_commodity,
                               const gnc_commodity* report_currency,
                               bool hide_warnings);

/** As above, collecting the splits itself from @a accounts. */
GncPriceList
gnc_commodity_totalavg_prices (const AccountVec& accounts,
                               std::optional<time64> end_date,
                               const gnc_commodity* price_commodity,
                               const gnc_commodity* report_currency,
                               bool hide_warnings);

/** The instantaneous price implied by each usable split (not averaged). */
GncPriceList
gnc_commodity_inst_prices (const AccountVec& accounts,
                           std::optional<time64> end_date,
                           const gnc_commodity* price_commodity,
                           const gnc_commodity* report_currency);

/** Total-average price lists for every commodity in @a commodities
 *  (duplicates ignored, first occurrence wins), sharing one pass over the
 *  book. @a progress, if set, is called with the fraction of commodities
 *  already done before each commodity is processed.
 */
std::vector<std::pair<const gnc_commodity*, GncPriceList>>
gnc_commoditylist_totalavg_prices (const AccountVec& accounts,
                                   const std::vector<const gnc_commodity*>& commodities,
                                   const gnc_commodity* report_currency,
                                   std::optional<time64> end_date,
                                   bool hide_warnings,
                                   const std::function<void(double)>& progress = {});

/* ------------------------------------------------------------------ *
 * Exchange totals
 * ------------------------------------------------------------------ */

/** One pair of an exchange sum list: @a a units of @a other are worth
 *  @a b units of the key of the enclosing GncExchangeEntry. */
struct GncExchangePair
{
    const gnc_commodity* other;
    GncRational a;
    GncRational b;
};

/** All the pairs recorded against one commodity. Stored oldest first; the
 *  Scheme original consed onto the front of a list, so its order is the
 *  reverse of this one. */
struct GncExchangeEntry
{
    const gnc_commodity* key;
    std::vector<GncExchangePair> pairs;
};

/** The intermediate result of scanning a book, entries stored oldest first
 *  (the reverse of the Scheme list order). gnc_resolve_unknown_comm visits
 *  entries and pairs newest first, so the order is significant. */
using GncExchangeSumList = std::vector<GncExchangeEntry>;

/** @a a units of @a commodity are worth @a b units of the report commodity. */
struct GncExchangeTotal
{
    const gnc_commodity* commodity;
    GncRational a;
    GncRational b;
};
using GncExchangeTotals = std::vector<GncExchangeTotal>;

/** Resolve every exchange in @a sumlist into the report commodity,
 *  chaining through already-known rates (and Euro triangulation) where the
 *  report commodity is not directly involved. Unresolvable or ambiguous
 *  entries are dropped with a warning unless @a hide_warnings.
 *  @throws std::invalid_argument if @a sumlist has no entry whose key is
 *  @a report_commodity (pointer identity).
 */
GncExchangeTotals
gnc_resolve_unknown_comm (const GncExchangeSumList& sumlist,
                          const gnc_commodity* report_commodity,
                          bool hide_warnings);

/** Sum, per commodity, the absolute amounts and values of all exchanges,
 *  ignoring gain/loss splits (those with zero amount), resolved into
 *  @a report_commodity. */
GncExchangeTotals
gnc_get_exchange_totals (const AccountVec& accounts,
                         const gnc_commodity* report_commodity,
                         std::optional<time64> end_date,
                         bool hide_warnings = false);

/** As gnc_get_exchange_totals() but with signed amounts so that booked
 *  gains and losses are included; splits in trading accounts are skipped. */
GncExchangeTotals
gnc_get_exchange_cost_totals (const AccountVec& accounts,
                              const gnc_commodity* report_commodity,
                              std::optional<time64> end_date,
                              bool hide_warnings = false);

/** The rates, |b / a|, of gnc_get_exchange_totals(). A zero @a a raises
 *  std::underflow_error. */
std::vector<std::pair<const gnc_commodity*, GncRational>>
gnc_make_exchange_alist (const AccountVec& accounts,
                         const gnc_commodity* report_commodity,
                         std::optional<time64> end_date);

/** The rates, |b / a|, of gnc_get_exchange_cost_totals(); 0 where @a a is
 *  zero. */
std::vector<std::pair<const gnc_commodity*, GncRational>>
gnc_make_exchange_cost_alist (const AccountVec& accounts,
                              const gnc_commodity* report_commodity,
                              std::optional<time64> end_date,
                              bool hide_warnings = false);

#endif /* GNC_COMMODITY_UTILS_HPP */
