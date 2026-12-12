/********************************************************************\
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
 *                                                                  *
\********************************************************************/

%module sw_engine
%{
/* Includes the header in the wrapper code */
#include <glib.h>

#include <config.h>
#include "qof.h"
#include "qoflog.h"
#include "Query.h"
#include "gnc-budget.h"
#include "gnc-commodity.h"
#include "gnc-date.h"
#include "gnc-engine.h"
#include "gnc-filepath-utils.h"
#include "gnc-pricedb.h"
#include "gnc-lot.h"
#include "gnc-session.h"
#include "engine-helpers.h"
#include "gnc-engine-guile.h"
#include "policy.h"
#include "SX-book.h"
#include "gnc-kvp-guile.h"
#include "glib-guile.h"

#include "Account.hpp"
#include "gncAddress.h"
#include "gncBillTerm.h"
#include "gncCustomer.h"
#include "gncEmployee.h"
#include "gncEntry.h"
#include "gncInvoice.h"
#include "gncJob.h"
#include "gncOrder.h"
#include "gncOwner.h"
#include "gncTaxTable.h"
#include "gncVendor.h"

#include <numeric>
#include <unordered_set>
#include <libguile/deprecation.h>
%}
#if defined(SWIGGUILE) //Always C++
%{

using SplitsVec = std::vector<Split*>;
using AccountVec = std::vector<Account*>;

#include <algorithm>
#include <string>
#include "gnc-commodity-utils.hpp"

/* ---- helpers for the gnc-commodity-utils wrappers below ---- */

static SCM
int128_to_scm (const GncInt128& n)
{
    if (!n.isBig ())
        return scm_from_int64 (static_cast<int64_t>(n));
    char buf[41];
    n.asCharBufR (buf, sizeof buf);
    return scm_string_to_number (scm_from_utf8_string (buf), scm_from_int (10));
}

/* Exact Scheme rational equal to r. */
static SCM
rational_to_scm (const GncRational& r)
{
    auto rr = r.reduce ();
    return scm_divide (int128_to_scm (rr.num ()), int128_to_scm (rr.denom ()));
}

static GncInt128
scm_to_int128 (SCM x)
{
    if (scm_is_signed_integer (x, INT64_MIN, INT64_MAX))
        return GncInt128 (scm_to_int64 (x));

    char* cstr = scm_to_utf8_string (scm_number_to_string (x, scm_from_int (10)));
    std::string str {cstr};
    free (cstr);

    bool neg = !str.empty () && str[0] == '-';
    GncInt128 rv {0};
    for (auto c : str)
    {
        if (c < '0' || c > '9')
            continue;
        rv = rv * GncInt128 (10) + GncInt128 (c - '0');
        if (!rv.valid ())
            throw std::overflow_error ("number too large for 128 bits");
    }
    return neg ? -rv : rv;
}

static GncRational
scm_to_rational (SCM n)
{
    if (!scm_is_true (scm_exact_p (n)) || !scm_is_true (scm_rational_p (n)))
        throw std::invalid_argument ("expected an exact rational number");
    return GncRational (scm_to_int128 (scm_numerator (n)),
                        scm_to_int128 (scm_denominator (n)));
}

static std::optional<time64>
scm_to_opt_time64 (SCM d)
{
    if (scm_is_false (d))
        return {};
    if (!scm_is_exact_integer (d))
        throw std::invalid_argument ("date must be #f or an exact integer");
    return scm_to_int64 (d);
}

/* Run fn, which returns an SCM; turn any C++ exception into a Scheme
 * error. The error is raised outside the try block so that no C++ objects
 * with destructors are alive when scm_misc_error unwinds. */
template <typename Fn> static SCM
scm_guarded (const char* who, Fn&& fn)
{
    SCM msg = SCM_BOOL_F;
    try
    {
        return fn ();
    }
    catch (const std::exception& e)
    {
        msg = scm_from_utf8_string (e.what ());
    }
    scm_misc_error (who, "~a", scm_list_1 (msg));
    return SCM_UNSPECIFIED;
}

/* SWIG wraps a null pointer as '(); the original Scheme saw '() for a
 * null commodity, and assoc/equal? lookups depend on it. */
static SCM
comm_to_scm (const gnc_commodity* c)
{
    return c ? gnc_commodity_to_scm (c) : SCM_EOL;
}

static SCM
totals_to_scm (const GncExchangeTotals& totals)
{
    SCM rv = SCM_EOL;
    for (auto it = totals.rbegin (); it != totals.rend (); ++it)
        rv = scm_cons (scm_list_3 (comm_to_scm (it->commodity),
                                   rational_to_scm (it->a),
                                   rational_to_scm (it->b)), rv);
    return rv;
}

static SCM
rates_to_scm (const std::vector<std::pair<const gnc_commodity*, GncRational>>& rates)
{
    SCM rv = SCM_EOL;
    for (auto it = rates.rbegin (); it != rates.rend (); ++it)
        rv = scm_cons (scm_list_2 (comm_to_scm (it->first),
                                   rational_to_scm (it->second)), rv);
    return rv;
}

static SCM
pricelist_to_scm (const GncPriceList& prices)
{
    SCM rv = SCM_EOL;
    for (auto it = prices.rbegin (); it != prices.rend (); ++it)
        rv = scm_cons (scm_list_2 (scm_from_int64 (it->date),
                                   rational_to_scm (it->price)), rv);
    return rv;
}

/* (commodity (other a b) ...) entries, as built by the Scheme caller. */
static GncExchangeSumList
scm_to_sumlist (SCM sumlist)
{
    auto bad = [](const char* what){ throw std::invalid_argument (what); };
    GncExchangeSumList rv;
    for (SCM l = sumlist; scm_is_pair (l); l = scm_cdr (l))
    {
        SCM entry = scm_car (l);
        if (!scm_is_pair (entry) || !scm_is_pair (scm_cdr (entry)))
            bad ("sumlist entry must be (commodity pairs)");
        GncExchangeEntry e {gnc_scm_to_commodity (scm_car (entry)), {}};
        for (SCM p = scm_cadr (entry); scm_is_pair (p); p = scm_cdr (p))
        {
            SCM pair = scm_car (p);
            if (!scm_is_true (scm_list_p (pair)) ||
                scm_to_size_t (scm_length (pair)) != 3)
                bad ("sumlist pair must be (commodity amount value)");
            e.pairs.push_back ({gnc_scm_to_commodity (scm_car (pair)),
                                scm_to_rational (scm_cadr (pair)),
                                scm_to_rational (scm_caddr (pair))});
        }
        std::reverse (e.pairs.begin(), e.pairs.end());
        rv.push_back (std::move (e));
    }
    /* the Scheme list is newest first; GncExchangeSumList is oldest first */
    std::reverse (rv.begin(), rv.end());
    return rv;
}


gchar* gnc_html_string_sanitize (const char* str);

SplitsVec gnc_get_match_commodity_splits (AccountVec accounts, bool use_end_date,
                                          time64 end_date, gnc_commodity *comm, bool sort);

/* scans account splits, in posted date order, calling split_fn(split)
   at each split and accumulate the result at each date in the SCM
   list dates into a new SCM list. Parameters are:

   acc            the account
   dates          the SCM list of posted dates, assumed to be in chronological order
   init           the result to be pushed into the result for dates prior to first split date
   split_fn       the split->elt procedure whose result of (split_fn split) will be pushed
                  into the returned SCM list */
SCM gnc_account_accumulate_to_dates (const Account *acc, SCM dates,
                                     SCM split_fn, SCM init);

/* as above, but the split_to_date function to use a different date order. */
SCM gnc_account_accumulate_to_dates (const Account *acc, SCM dates,
                                     SCM split_fn, SCM init, SCM split_to_date);

AccountVec gnc_accounts_and_all_descendants (AccountVec accounts);

SCM gnc_get_exchange_totals (AccountVec accounts, gnc_commodity* report_commodity,
                             SCM end_date, bool hide_warnings);
SCM gnc_get_exchange_cost_totals (AccountVec accounts, gnc_commodity* report_commodity,
                                  SCM end_date, bool hide_warnings);
SCM gnc_resolve_unknown_comm (SCM sumlist, gnc_commodity* report_commodity,
                              bool hide_warnings);
SCM gnc_make_exchange_alist (AccountVec accounts, gnc_commodity* report_commodity,
                             SCM end_date);
SCM gnc_make_exchange_cost_alist (AccountVec accounts, gnc_commodity* report_commodity,
                                  SCM end_date, bool hide_warnings);
SCM gnc_get_commodity_totalavg_prices (AccountVec accounts, SCM end_date,
                                       gnc_commodity* price_commodity,
                                       gnc_commodity* report_currency,
                                       bool hide_warnings);
SCM gnc_get_commodity_inst_prices (AccountVec accounts, SCM end_date,
                                   gnc_commodity* price_commodity,
                                   gnc_commodity* report_currency);
SCM gnc_get_commoditylist_totalavg_prices (AccountVec accounts, SCM commodity_list,
                                           gnc_commodity* report_currency,
                                           SCM end_date, bool hide_warnings,
                                           SCM progress);
SCM gnc_pricelist_price_find_nearest (SCM pricelist, SCM date);

void gnc_account_foreach_split_between_dates (const Account* account,
                                              SCM start_date, SCM end_date,
                                              bool include_children, SCM scm_cb);

extern "C"
{
SCM scm_init_sw_engine_module (void);
}
%}
%include "gnc-optiondb.i"
#endif

%import "base-typemaps.i"
%apply struct tm* { tm* };
GLIST_HELPER_INOUT(SplitList, SWIGTYPE_p_Split);
GLIST_HELPER_INOUT(TransList, SWIGTYPE_p_Transaction);
GLIST_HELPER_INOUT(LotList, SWIGTYPE_p_GNCLot);
GLIST_HELPER_INOUT(AccountList, SWIGTYPE_p_Account);
GLIST_HELPER_INOUT(PriceList, SWIGTYPE_p_GNCPrice);
// TODO: free PriceList?
GLIST_HELPER_INOUT(CommodityList, SWIGTYPE_p_gnc_commodity);
VECTOR_HELPER_INOUT(SplitsVec, SWIGTYPE_p_Split, Split);
VECTORREF_HELPER_INOUT(SplitsVec&, SWIGTYPE_p_Split, Split);
VECTOR_HELPER_INOUT(AccountVec, SWIGTYPE_p_Account, Account);

%typemap(newfree) char * "g_free($1);"

%newobject gnc_date_interval_format;
gchar* gnc_date_interval_format (time64 from_date, time64 to_date);

%include "engine-common.i"

#if defined(SWIGGUILE)
%ignore QofLogModule;
%typemap(in) QofLogModule {
     $1 = (const char *)SWIG_scm2str($input);
 }

%typemap(freearg) QofLogModule {
    SWIG_free((char*)$1);
 }

#endif

%include "qoflog.h"

%inline %{
static void gnc_log_warn(const char *msg)
{ g_log("gnc.scm", G_LOG_LEVEL_WARNING, "%s", msg); }
static void gnc_log_error(const char *msg)
{ g_log("gnc.scm", G_LOG_LEVEL_CRITICAL, "%s", msg); }
static void gnc_log_msg(const char *msg)
{ g_log("gnc.scm", G_LOG_LEVEL_MESSAGE, "%s", msg); }
static void gnc_log_debug(const char *msg)
{ g_log("gnc.scm", G_LOG_LEVEL_DEBUG, "%s", msg); }

static const GncGUID * gncPriceGetGUID(GNCPrice *x)
{ return qof_instance_get_guid(QOF_INSTANCE(x)); }
static const GncGUID * gncBudgetGetGUID(GncBudget *x)
{ return qof_instance_get_guid(QOF_INSTANCE(x)); }


gchar*
gnc_html_string_sanitize (const char* str)
{
    return g_markup_escape_text (str, -1);
}

SplitsVec gnc_get_match_commodity_splits (AccountVec accounts, bool use_end_date,
                                          time64 end_date, gnc_commodity *comm, bool sort)
{
    std::optional<time64> end;
    if (use_end_date) end = end_date;
    return gnc_get_match_commodity_splits (accounts, end, comm, sort);
}

static SCM
accumulate_splits_by_dates (const SplitsVec& splits, SCM dates, SCM result,
                            std::function<bool(Split*,SCM)> no_later_than_date,
                            std::function<SCM(Split*)> get_result)
{
    SCM rv = SCM_EOL;
    auto splits_it = splits.begin();
    for (; !scm_is_null(dates); dates = scm_cdr (dates))
    {
        while (splits_it != splits.end() && no_later_than_date (*splits_it, scm_car (dates)))
            result = get_result (*splits_it++);

        rv = scm_cons (result, rv);
    }
    return scm_reverse_x (rv, SCM_EOL);
}

SCM
gnc_account_accumulate_to_dates (const Account *acc, SCM dates,
                                 SCM split_fn, SCM init)
{
    const auto& splits = xaccAccountGetSplits(acc);
    auto get_result = [&](Split* s) -> SCM { return scm_call_1(split_fn, gnc_split_to_scm(s)); };
    auto no_later_than_date = [&](Split* s, SCM date) -> bool
        { return xaccTransGetDate (xaccSplitGetParent (s)) <= scm_to_int64 (date); };

    return accumulate_splits_by_dates (splits, dates, init, no_later_than_date, get_result);
}

SCM
gnc_account_accumulate_to_dates (const Account *acc, SCM dates,
                                 SCM split_fn, SCM init, SCM split_to_date)
{
    auto splits = xaccAccountGetSplits(acc);
    auto less_scm = [](SCM a, SCM b) -> bool { return scm_is_true(scm_less_p(a, b)); };
    auto get_date = [&](Split* s) -> SCM { return scm_call_1(split_to_date, gnc_split_to_scm(s)); };
    auto get_result = [&](Split* s) -> SCM { return scm_call_1(split_fn, gnc_split_to_scm(s)); };
    auto no_later_than_date = [&](auto s, SCM date) -> bool { return !less_scm(date, get_date(s)); };
    std::sort(splits.begin(), splits.end(), [&](auto a, auto b) -> bool
              { return less_scm(get_date(a), get_date(b)); });

    return accumulate_splits_by_dates (splits, dates, init, no_later_than_date, get_result);
}


using AccountSet = std::unordered_set<Account*>;
static void maybe_add_descendants (Account* acc, AccountSet* accset)
{
    if (accset->insert (acc).second)
        gnc_account_foreach_child (acc, (AccountCb)maybe_add_descendants, accset);
};

AccountVec
gnc_accounts_and_all_descendants (AccountVec accounts)
{
    AccountSet accset;
    for (auto a : accounts)
        maybe_add_descendants (a, &accset);
    return AccountVec (accset.begin(), accset.end());
}

void
gnc_account_foreach_split_between_dates (const Account* account,
                                         SCM start_date, SCM end_date,
                                         bool incl_descendants, SCM scm_cb)
{
    std::optional<time64> start, end;
    if (scm_is_exact_integer (start_date)) start = scm_to_int64 (start_date);
    if (scm_is_exact_integer (end_date))   end = scm_to_int64 (end_date);

    if (start && end && *start > *end)
    {
        gchar *start_text = qof_print_date (*start);
        gchar *end_text = qof_print_date (*end);
        gchar *message = g_strdup_printf ("Start date %s is after end date %s; swapping the dates.",
                                          start_text, end_text);
        gnc_log_warn (message);
        g_free (start_text);
        g_free (end_text);
        g_free (message);
        std::swap (start, end);
    }

    auto cb = [&](auto s) { scm_call_1 (scm_cb, gnc_split_to_scm (s)); };
    gnc_account_foreach_split_between_dates (account, start, end, incl_descendants, cb);
}

/* ---- gnc-commodity-utils: see gnc-commodity-utils.hpp ----
 *
 * Numbers cross the boundary as exact Scheme rationals. Results are lists
 * of plain lists: (commodity amount value) for totals, (commodity rate)
 * for rates, (date price) for price lists. end_date is #f for no limit. */

SCM gnc_get_exchange_totals (AccountVec accounts, gnc_commodity* report_commodity,
                             SCM end_date, bool hide_warnings)
{
    return scm_guarded ("gnc-get-exchange-totals", [&]{
        return totals_to_scm (gnc_get_exchange_totals (accounts, report_commodity,
                                                       scm_to_opt_time64 (end_date),
                                                       hide_warnings));
    });
}

SCM gnc_get_exchange_cost_totals (AccountVec accounts, gnc_commodity* report_commodity,
                                  SCM end_date, bool hide_warnings)
{
    return scm_guarded ("gnc-get-exchange-cost-totals", [&]{
        return totals_to_scm (gnc_get_exchange_cost_totals (accounts, report_commodity,
                                                            scm_to_opt_time64 (end_date),
                                                            hide_warnings));
    });
}

/* sumlist is a list of (commodity ((other amount value) ...)) */
SCM gnc_resolve_unknown_comm (SCM sumlist, gnc_commodity* report_commodity,
                              bool hide_warnings)
{
    return scm_guarded ("gnc-resolve-unknown-comm", [&]{
        return totals_to_scm (gnc_resolve_unknown_comm (scm_to_sumlist (sumlist),
                                                        report_commodity,
                                                        hide_warnings));
    });
}

SCM gnc_make_exchange_alist (AccountVec accounts, gnc_commodity* report_commodity,
                             SCM end_date)
{
    return scm_guarded ("gnc-make-exchange-alist", [&]{
        return rates_to_scm (gnc_make_exchange_alist (accounts, report_commodity,
                                                      scm_to_opt_time64 (end_date)));
    });
}

SCM gnc_make_exchange_cost_alist (AccountVec accounts, gnc_commodity* report_commodity,
                                  SCM end_date, bool hide_warnings)
{
    return scm_guarded ("gnc-make-exchange-cost-alist", [&]{
        return rates_to_scm (gnc_make_exchange_cost_alist (accounts, report_commodity,
                                                           scm_to_opt_time64 (end_date),
                                                           hide_warnings));
    });
}

SCM gnc_get_commodity_totalavg_prices (AccountVec accounts, SCM end_date,
                                       gnc_commodity* price_commodity,
                                       gnc_commodity* report_currency,
                                       bool hide_warnings)
{
    return scm_guarded ("gnc-get-commodity-totalavg-prices", [&]{
        return pricelist_to_scm (gnc_commodity_totalavg_prices (
                                     accounts, scm_to_opt_time64 (end_date),
                                     price_commodity, report_currency,
                                     hide_warnings));
    });
}

SCM gnc_get_commodity_inst_prices (AccountVec accounts, SCM end_date,
                                   gnc_commodity* price_commodity,
                                   gnc_commodity* report_currency)
{
    return scm_guarded ("gnc-get-commodity-inst-prices", [&]{
        return pricelist_to_scm (gnc_commodity_inst_prices (
                                     accounts, scm_to_opt_time64 (end_date),
                                     price_commodity, report_currency));
    });
}

/* Returns an alist of (commodity . price-list). progress is #f or a
 * procedure called with the fraction (0..1) of commodities already done. */
SCM gnc_get_commoditylist_totalavg_prices (AccountVec accounts, SCM commodity_list,
                                           gnc_commodity* report_currency,
                                           SCM end_date, bool hide_warnings,
                                           SCM progress)
{
    return scm_guarded ("gnc-get-commoditylist-totalavg-prices", [&]{
        std::vector<const gnc_commodity*> commodities;
        for (SCM l = commodity_list; scm_is_pair (l); l = scm_cdr (l))
            commodities.push_back (gnc_scm_to_commodity (scm_car (l)));

        std::function<void(double)> cb;
        if (scm_is_true (scm_procedure_p (progress)))
            cb = [progress](double f){ scm_call_1 (progress, scm_from_double (f)); };

        auto result = gnc_commoditylist_totalavg_prices (
            accounts, commodities, report_currency,
            scm_to_opt_time64 (end_date), hide_warnings, cb);

        SCM rv = SCM_EOL;
        for (auto it = result.rbegin (); it != result.rend (); ++it)
            rv = scm_cons (scm_cons (comm_to_scm (it->first),
                                     pricelist_to_scm (it->second)), rv);
        return rv;
    });
}

/* pricelist is a list of (date price) sorted by date. Returns the price
 * whose date is nearest to date, or #f if the list is empty. */
SCM gnc_pricelist_price_find_nearest (SCM pricelist, SCM date)
{
    if (!scm_is_pair (pricelist))
        return SCM_BOOL_F;

    for (SCM lp = pricelist;; lp = scm_cdr (lp))
    {
        SCM first = scm_car (lp), rest = scm_cdr (lp);
        if (!scm_is_pair (rest))
            return scm_cadr (first);

        SCM second = scm_car (rest);
        if (scm_is_true (scm_less_p (scm_car (second), date)))
            continue;

        return scm_is_true (scm_less_p (scm_difference (date, scm_car (first)),
                                        scm_difference (scm_car (second), date)))
            ? scm_cadr (first) : scm_cadr (second);
    }
}

%}

/* NB: The object ownership annotations should already cover all the
functions currently used in guile, but not all the functions that are
wrapped.  So, we should contract the interface to wrap only the used
functions. */

%delobject gnc_price_list_destroy;
%newobject gnc_pricedb_lookup_latest_any_currency;

%newobject gnc_pricedb_lookup_nearest_in_time_any_currency;
%newobject gnc_pricedb_lookup_nearest_in_time_any_currency_t64;
%newobject gnc_pricedb_lookup_latest_before_any_currency;
%newobject gnc_pricedb_lookup_latest_before_any_currency_t64;
%newobject gnc_pricedb_get_prices;
%newobject gnc_pricedb_lookup_at_time;
%newobject gnc_pricedb_lookup_day;
%newobject gnc_pricedb_lookup_day_t64;

%newobject xaccQueryGetSplitsUniqueTrans;
%newobject xaccQueryGetTransactions;
%newobject xaccQueryGetLots;

%newobject xaccSplitGetCorrAccountFullName;
%newobject gnc_numeric_to_string;

%newobject gnc_localtime;
%newobject gnc_gmtime;

/* Parse the header file to generate wrappers */
%inline {
  static QofIdType QOF_ID_BOOK_SCM (void) { return QOF_ID_BOOK; }
}

/* Allow '#f' in guile to be used to represent NULL in 'C' for functions *
 * 'gnc_set_num_action', 'gnc_get_num_action' and 'gnc_get_action_num' in *
 * 'engine-helpers.c' */
%typemap(in) Transaction *trans {
  if ($input == SCM_BOOL_F)
    $1 = NULL;
  else
    $1 = (Transaction *)SWIG_MustGetPtr($input, SWIGTYPE_p_Transaction, 1, 0);
}

%typemap(in) Split *split {
  if ($input == SCM_BOOL_F)
    $1 = NULL;
  else
    $1 = (Split *)SWIG_MustGetPtr($input, SWIGTYPE_p_Split, 2, 0);
}

%typemap(in) char * num (int must_free = 0) {
  if ($input == SCM_BOOL_F)
    $1 = NULL;
  else
  {
    $1 = (char *)SWIG_scm2str($input);
    must_free3 = 1;
  }
}

%typemap(in) char * action (int must_free = 0) {
  if ($input == SCM_BOOL_F)
    $1 = NULL;
  else
  {
    $1 = (char *)SWIG_scm2str($input);
    must_free4 = 1;
  }
}

%include <engine-helpers.h>
%include <gnc-engine-guile.h>
%typemap(in) Transaction *trans;
%typemap(in) Split *split;
%typemap(in) char * num;
%typemap(in) char * action;

%include <policy.h>
%include <gnc-pricedb.h>

%feature("shadow") gnc_price_set_source_string %{
    (define (gnc_price_set_source_string price str)
      (issue-deprecation-warning
          "gnc-price-set-source-string is deprecated and will be removed in GnuCash 6."
          "Use gnc-price-set-source and the appropriate enum value instead.")
      ($action price str))
%}

QofSession * qof_session_new (QofBook* book);
QofBook * qof_session_get_book (QofSession *session);
// TODO: Unroll/remove
const char *qof_session_get_url (QofSession *session);

%ignore qof_print_date_time_buff;
%ignore gnc_tm_free;
%newobject qof_print_date;
%newobject gnc_ctime;
%newobject gnc_print_time64;
%include <gnc-date.h>
extern const char *gnc_default_strftime_date_format;

GncGUID guid_new_return(void);

%inline {
static QofQuery * qof_query_create_for_splits(void) {
  return qof_query_create_for(GNC_ID_SPLIT);
}
}

SplitList * qof_query_run (QofQuery *q);
SplitList * qof_query_last_run (QofQuery *q);
SplitList * qof_query_run_subquery (QofQuery *q, const QofQuery *q);

%typemap(in) QofQueryParamList * "$1 = gnc_query_scm2path($input);"

%include <gnc-session.h>
%include <Query.h>
%ignore qof_query_run;
%ignore qof_query_last_run;
%ignore qof_query_run_subquery;
%include <qofquery.h>
%include <qofquerycore.h>
%include <qofbookslots.h>
%include <qofbook.h>

%ignore GNC_DENOM_AUTO;
%ignore GNCNumericErrorCodes;
%ignore GNC_ERROR_OK;
%ignore GNC_ERROR_ARG;
%ignore GNC_ERROR_OVERFLOW;
%ignore GNC_ERROR_DENOM_DIFF;
%ignore GNC_ERROR_REMAINDER;
%include <gnc-numeric.h>

time64 time64CanonicalDayTime(time64 t);

%include <gnc-budget.h>
%typemap (freearg) GList * "g_list_free_full ($1, g_free);"

%include <gnc-commodity.h>

void gnc_hook_add_scm_dangler (const gchar *name, SCM proc);
void gnc_hook_run (const gchar *name, gpointer data);
%include <gnc-hooks.h>

Account * gnc_book_get_template_root(QofBook *book);

// KVP stuff
%typemap(in) KvpValue * " $1 = gnc_scm_to_kvp_value_ptr($input); "
%typemap(out) KvpValue * " $result = gnc_kvp_value_ptr_to_scm($1); "
%typemap(in) GSList *key_path " $1 = gnc_scm_to_gslist_string($input);"
%typemap(freearg) GSList *key_path "g_slist_free_full ($1, g_free);"

const SplitsVec& xaccAccountGetSplits (const Account*);

QofBook* qof_book_new (void);
void qof_book_options_delete (QofBook *book, GSList *key_path);
void qof_book_set_option (QofBook *book, KvpValue *new_value, GSList *key_path);
KvpValue* qof_book_get_option (QofBook *book, GSList *key_path);

%clear GSList *key_path;

const char* qof_book_get_string_option(const QofBook* book, const char* opt_name);
void qof_book_set_string_option(QofBook* book, const char* opt_name, const char* opt_val);

#if defined(SWIGGUILE)
%init {
  {
    char tmp[100];
    char * no_args[1] = { NULL };

#define SET_ENUM(e) snprintf(tmp, 100, "(set! %s (%s))", (e), (e));  \
    scm_c_eval_string(tmp);

    SET_ENUM("TXN-TYPE-NONE");
    SET_ENUM("TXN-TYPE-INVOICE");
    SET_ENUM("TXN-TYPE-PAYMENT");
    SET_ENUM("TXN-TYPE-LINK");

    SET_ENUM("ACCT-TYPE-INVALID");
    SET_ENUM("ACCT-TYPE-NONE");
    SET_ENUM("ACCT-TYPE-BANK");
    SET_ENUM("ACCT-TYPE-CASH");
    SET_ENUM("ACCT-TYPE-CREDIT");
    SET_ENUM("ACCT-TYPE-ASSET");
    SET_ENUM("ACCT-TYPE-LIABILITY");
    SET_ENUM("ACCT-TYPE-STOCK");
    SET_ENUM("ACCT-TYPE-MUTUAL");
    SET_ENUM("ACCT-TYPE-CURRENCY");
    SET_ENUM("ACCT-TYPE-INCOME");
    SET_ENUM("ACCT-TYPE-EXPENSE");
    SET_ENUM("ACCT-TYPE-EQUITY");
    SET_ENUM("ACCT-TYPE-RECEIVABLE");
    SET_ENUM("ACCT-TYPE-PAYABLE");
    SET_ENUM("ACCT-TYPE-ROOT");
    SET_ENUM("ACCT-TYPE-TRADING");
    SET_ENUM("NUM-ACCOUNT-TYPES");
    SET_ENUM("ACCT-TYPE-CHECKING");
    SET_ENUM("ACCT-TYPE-SAVINGS");
    SET_ENUM("ACCT-TYPE-MONEYMRKT");
    SET_ENUM("ACCT-TYPE-CREDITLINE");

    SET_ENUM("QOF-QUERY-AND");
    SET_ENUM("QOF-QUERY-OR");

    SET_ENUM("QUERY-TXN-MATCH-ALL");
    SET_ENUM("QUERY-TXN-MATCH-ANY");

    SET_ENUM("QOF-GUID-MATCH-ALL");
    SET_ENUM("QOF-GUID-MATCH-ANY");
    SET_ENUM("QOF-GUID-MATCH-NULL");
    SET_ENUM("QOF-GUID-MATCH-NONE");
    SET_ENUM("QOF-GUID-MATCH-LIST-ANY");

    SET_ENUM("QOF-COMPARE-LT");
    SET_ENUM("QOF-COMPARE-LTE");
    SET_ENUM("QOF-COMPARE-EQUAL");
    SET_ENUM("QOF-COMPARE-GT");
    SET_ENUM("QOF-COMPARE-GTE");
    SET_ENUM("QOF-COMPARE-NEQ");
    SET_ENUM("QOF-COMPARE-CONTAINS");
    SET_ENUM("QOF-COMPARE-NCONTAINS");

    SET_ENUM("QOF-LOG-DEBUG");
    SET_ENUM("QOF-LOG-FATAL");
    SET_ENUM("QOF-LOG-ERROR");
    SET_ENUM("QOF-LOG-WARNING");
    SET_ENUM("QOF-LOG-MESSAGE");
    SET_ENUM("QOF-LOG-INFO");

    SET_ENUM("QOF-NUMERIC-MATCH-ANY");
    SET_ENUM("QOF-NUMERIC-MATCH-CREDIT");
    SET_ENUM("QOF-NUMERIC-MATCH-DEBIT");

    SET_ENUM("QOF-PARAM-BOOK");
    SET_ENUM("QOF-PARAM-GUID");
    SET_ENUM("QOF-PARAM-KVP");
    SET_ENUM("QOF-PARAM-ACTIVE");
    SET_ENUM("QOF-PARAM-VERSION");

    SET_ENUM("CLEARED-NO");
    SET_ENUM("CLEARED-CLEARED");
    SET_ENUM("CLEARED-FROZEN");
    SET_ENUM("CLEARED-RECONCILED");
    SET_ENUM("CLEARED-VOIDED");
    SET_ENUM("CLEARED-ALL");

    SET_ENUM("HOOK-REPORT");
    SET_ENUM("HOOK-SAVE-OPTIONS");

    //SET_ENUM("GNC-ID-ACCOUNT");
    SET_ENUM("QOF-ID-BOOK-SCM");
    //SET_ENUM("GNC-ID-BUDGET");
    //SET_ENUM("GNC-ID-LOT");
    //SET_ENUM("GNC-ID-PRICE");
    //SET_ENUM("GNC-ID-SPLIT");
    //SET_ENUM("GNC-ID-SCHEDXACTION");
    //SET_ENUM("QOF-ID-SESSION");
    //SET_ENUM("GNC-ID-TRANS");

    SET_ENUM("QUERY-DEFAULT-SORT");
    SET_ENUM("SPLIT-LOT");
    SET_ENUM("SPLIT-TRANS");
    SET_ENUM("SPLIT-ACCOUNT");
    SET_ENUM("SPLIT-VALUE");
    SET_ENUM("SPLIT-MEMO");
    SET_ENUM("SPLIT-ACTION");
    SET_ENUM("SPLIT-DATE-RECONCILED");
    SET_ENUM("SPLIT-ACCT-FULLNAME");
    SET_ENUM("SPLIT-CORR-ACCT-NAME");
    SET_ENUM("SPLIT-CORR-ACCT-CODE");

    SET_ENUM("TRANS-DATE-POSTED");
    SET_ENUM("TRANS-DESCRIPTION");
    SET_ENUM("TRANS-NUM");

    SET_ENUM("KVP-OPTION-PATH");

    SET_ENUM("OPTION-SECTION-ACCOUNTS");
    SET_ENUM("OPTION-NAME-TRADING-ACCOUNTS");
    SET_ENUM("OPTION-NAME-AUTO-READONLY-DAYS");
    SET_ENUM("OPTION-NAME-NUM-FIELD-SOURCE");

    SET_ENUM("OPTION-SECTION-BUDGETING");
    SET_ENUM("OPTION-NAME-DEFAULT-BUDGET");

    SET_ENUM("ACCOUNT-CODE-");  /* sic */

    SET_ENUM("GNC-HOW-RND-CEIL");
    SET_ENUM("GNC-HOW-RND-TRUNC");
    SET_ENUM("GNC-HOW-RND-PROMOTE");
    SET_ENUM("GNC-HOW-RND-ROUND-HALF-DOWN");
    SET_ENUM("GNC-HOW-RND-ROUND-HALF-UP");
    SET_ENUM("GNC-HOW-RND-ROUND");
    SET_ENUM("GNC-HOW-RND-NEVER");

    SET_ENUM("PRICE-SOURCE-EDIT-DLG");
    SET_ENUM("PRICE-SOURCE-FQ");
    SET_ENUM("PRICE-SOURCE-USER-PRICE");
    SET_ENUM("PRICE-SOURCE-XFER-DLG-VAL");
    SET_ENUM("PRICE-SOURCE-SPLIT-REG");
    SET_ENUM("PRICE-SOURCE-SPLIT-IMPORT");
    SET_ENUM("PRICE-SOURCE-STOCK-SPLIT");
    SET_ENUM("PRICE-SOURCE-TEMP");
    SET_ENUM("PRICE-SOURCE-INVALID");

    SET_ENUM("QOF-DATE-FORMAT-US");
    SET_ENUM("QOF-DATE-FORMAT-UK");
    SET_ENUM("QOF-DATE-FORMAT-CE");
    SET_ENUM("QOF-DATE-FORMAT-ISO");
    SET_ENUM("QOF-DATE-FORMAT-LOCALE");
    SET_ENUM("QOF-DATE-FORMAT-UTC");
    SET_ENUM("QOF-DATE-FORMAT-CUSTOM");


#undef SET_ENUM

    gnc_engine_init(0, no_args);
  }

}
#endif

%include business-core.i

%typemap(in) GList * {
    SCM path_scm = $input;
    GList *path = NULL;
    while (!scm_is_null (path_scm))
    {
        SCM key_scm = SCM_CAR (path_scm);
        char *key;
        if (!scm_is_string (key_scm))
            break;
        key = scm_to_locale_string (key_scm);
        path = g_list_prepend (path, key);
        path_scm = SCM_CDR (path_scm);
    }
    $1 = g_list_reverse (path);
}
