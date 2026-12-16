/**
 * Renewal and upsell closing together: the expansion counts on the upsell.
 *
 * A renewal and an upsell on the same account that close within WINDOW_DAYS are
 * usually sold on one paper that states the new total. Sales books the renewal
 * at its own amount (the renewal opportunity's ARR) and the growth on the
 * upsell, and the extractions follow that split:
 *  - the renewal's incremental ARR = what the renewal opportunity booked minus
 *    the renewal base (Base_ARR__c: Expected Renewal, else the prior ARR);
 *  - an upsell whose own paper states no increment gets the rest of the renewal
 *    paper's growth (paper total minus what the renewal booked). An increment the
 *    extractor defaulted to the paper's whole ARR (an order form of its own with
 *    no prior position, OrderFormExtractionJob.OWN_ORDER_FORM) is not a stated one.
 * An upsell that states its own increment keeps it. Nothing changes when the
 * renewal paper comes to no more than the renewal booked (separate papers).
 * Every change is marked derived in the evidence, and re-running is idempotent.
 *
 * OrderFormExtractionJob reads WINDOW_DAYS (an upsell sold with a renewal is not an
 * order form of its own), and OrderFormArrRederiveBatch setBySplit / joinTags.
 */
public with sharing class RenewalUpsellSplit {

    public static final Integer WINDOW_DAYS = 14;
    public static final String MARK = 'Incremental_ARR(renewal+upsell)';
    // Only the split writes a tag that starts like this (the extractor's own are
    // "Incremental_ARR", and "Incremental_ARR(rounded)" / "(clamped)" / "(truncated)").
    // Boxwood (OFE-04337): a tag list cut at the field's 255 characters left the mark as
    // "Incremental_ARR(renewal+", and the increment was no longer known to be the split's.
    private static final String MARK_STEM = 'Incremental_ARR(re';
    private static final Integer TAGS_MAX = 255;   // Derived_Fields__c

    // What each planned change does, by extraction Id (for dry runs).
    public static Map<Id, String> notes = new Map<Id, String>();

    /** Figures about to be written to an extraction: null = as saved. For planning a dry run. */
    public class Unsaved {
        public Decimal arr;
        public Decimal baseArr;
        public Decimal incrementalArr;
        public Unsaved(Decimal arr, Decimal baseArr, Decimal incrementalArr) {
            this.arr = arr;
            this.baseArr = baseArr;
            this.incrementalArr = incrementalArr;
        }
    }

    /** Did the split set this row's increment? True for a mark that was cut short, too. */
    public static Boolean setBySplit(String derivedFields) {
        return derivedFields != null && derivedFields.contains(MARK_STEM);
    }

    /**
     * Derived_Fields__c from these tag lists: each tag once, whole tags only within the
     * field's length, and the split's mark first when any list carries it - so it is
     * never the tag that is cut.
     */
    public static String joinTags(List<String> tagLists) {
        Boolean bySplit = false;
        Set<String> seen = new Set<String>();
        List<String> tags = new List<String>();
        for (String tagList : tagLists) {
            if (String.isBlank(tagList)) continue;
            for (String raw : tagList.split(';')) {
                String tag = raw.trim();
                if (tag == '') continue;
                if (tag.startsWith(MARK_STEM)) bySplit = true;
                else if (seen.add(tag)) tags.add(tag);
            }
        }
        String joined = bySplit ? MARK : '';
        for (String whole : tags) {
            if (joined.length() + whole.length() + 1 > TAGS_MAX) continue;
            joined += (joined == '' ? '' : ';') + whole;
        }
        return joined == '' ? null : joined;
    }

    /** Plan and save the split for the pairs on these opportunities' accounts. */
    public static void applyForOpportunities(Set<Id> oppIds) {
        List<Order_Form_Extraction__c> changes = planForOpportunities(oppIds);
        if (!changes.isEmpty()) Database.update(changes, false);
    }

    public static List<Order_Form_Extraction__c> planForOpportunities(Set<Id> oppIds) {
        return planForOpportunities(oppIds, null);
    }

    /**
     * The plan with unsaved figures laid over the saved rows: what the split would do
     * once they are written (a dry run of OrderFormArrRederiveBatch). pending is by
     * extraction Id; its figures replace the saved ones where set.
     */
    public static List<Order_Form_Extraction__c> planForOpportunities(Set<Id> oppIds, Map<Id, Unsaved> pending) {
        Set<Id> accounts = new Set<Id>();
        if (oppIds == null || oppIds.isEmpty()) {
            notes.clear();
            return new List<Order_Form_Extraction__c>();
        }
        for (Opportunity o : [SELECT AccountId FROM Opportunity WHERE Id IN :oppIds AND AccountId != null]) {
            accounts.add(o.AccountId);
        }
        return planForAccounts(accounts, pending);
    }

    /** The changes for every renewal + upsell pair on these accounts, unsaved. */
    public static List<Order_Form_Extraction__c> planForAccounts(Set<Id> accountIds) {
        return planForAccounts(accountIds, null);
    }

    public static List<Order_Form_Extraction__c> planForAccounts(Set<Id> accountIds, Map<Id, Unsaved> pending) {
        notes.clear();
        List<Order_Form_Extraction__c> out = new List<Order_Form_Extraction__c>();
        if (accountIds == null || accountIds.isEmpty()) return out;

        Map<Id, List<Order_Form_Extraction__c>> renewalsByAccount = new Map<Id, List<Order_Form_Extraction__c>>();
        Map<Id, List<Order_Form_Extraction__c>> upsellsByAccount = new Map<Id, List<Order_Form_Extraction__c>>();
        for (Order_Form_Extraction__c r : [
            SELECT Id, Opportunity__c, Opportunity__r.Name, Opportunity__r.Type, Opportunity__r.AccountId,
                   Opportunity__r.CloseDate, Opportunity__r.Annual_Recurring_Revenue__c,
                   Annual_Recurring_Revenue__c, Base_ARR__c, Incremental_ARR__c,
                   Derived_Fields__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c
            WHERE Is_Current__c = true AND Opportunity__r.AccountId IN :accountIds
              AND Opportunity__r.Type IN ('Renewal', 'Upsell') AND Opportunity__r.CloseDate != null
        ]) {
            Unsaved figures = pending == null ? null : pending.get(r.Id);
            if (figures != null) {
                if (figures.arr != null) r.Annual_Recurring_Revenue__c = figures.arr;
                if (figures.baseArr != null) r.Base_ARR__c = figures.baseArr;
                if (figures.incrementalArr != null) r.Incremental_ARR__c = figures.incrementalArr;
            }
            Map<Id, List<Order_Form_Extraction__c>> bucket =
                r.Opportunity__r.Type == 'Renewal' ? renewalsByAccount : upsellsByAccount;
            if (!bucket.containsKey(r.Opportunity__r.AccountId)) {
                bucket.put(r.Opportunity__r.AccountId, new List<Order_Form_Extraction__c>());
            }
            bucket.get(r.Opportunity__r.AccountId).add(r);
        }

        for (Id acct : renewalsByAccount.keySet()) {
            if (!upsellsByAccount.containsKey(acct)) continue;
            for (Order_Form_Extraction__c ren : renewalsByAccount.get(acct)) {
                Decimal total = ren.Annual_Recurring_Revenue__c;
                Decimal booked = ren.Opportunity__r.Annual_Recurring_Revenue__c;
                if (total == null || booked == null) continue;
                List<Order_Form_Extraction__c> companions = new List<Order_Form_Extraction__c>();
                for (Order_Form_Extraction__c up : upsellsByAccount.get(acct)) {
                    Integer gap = Math.abs(ren.Opportunity__r.CloseDate.daysBetween(up.Opportunity__r.CloseDate));
                    if (gap <= WINDOW_DAYS) companions.add(up);
                }
                if (companions.isEmpty()) continue;
                Decimal extra = total - booked;
                if (extra <= Math.max((Decimal) 1, total.abs() * 0.005)) continue;   // separate papers

                String names = '';
                for (Order_Form_Extraction__c up : companions) {
                    names += (names == '' ? '' : '; ') + up.Opportunity__r.Name;
                }
                // The renewal: its own change only.
                if (ren.Base_ARR__c != null) {
                    Decimal own = booked - ren.Base_ARR__c;
                    if (ren.Incremental_ARR__c != own) {
                        out.add(marked(ren, own, 'Renewal paper ' + total + ' includes ' + extra
                            + ' of expansion sold on [' + names + ']; it counts there. Renewal booked ' + booked
                            + ' minus base ' + ren.Base_ARR__c + ' = ' + own + '.'));
                    }
                }
                // Upsells: one that states no increment of its own takes the rest.
                List<Order_Form_Extraction__c> open = new List<Order_Form_Extraction__c>();
                Decimal stated = 0;
                for (Order_Form_Extraction__c up : companions) {
                    Boolean ours = setBySplit(up.Derived_Fields__c);
                    Boolean defaulted = up.Extract_Evidence__c != null
                        && up.Extract_Evidence__c.contains(OrderFormExtractionJob.OWN_ORDER_FORM);
                    if (ours || defaulted || up.Incremental_ARR__c == null || up.Incremental_ARR__c == 0) open.add(up);
                    else stated += up.Incremental_ARR__c;
                }
                if (open.size() == 1) {
                    Order_Form_Extraction__c up = open[0];
                    Decimal rest = extra - stated;
                    if (rest > 0 && up.Incremental_ARR__c != rest) {
                        out.add(marked(up, rest, 'Sold with [' + ren.Opportunity__r.Name + ']: renewal paper ' + total
                            + ' minus the renewal\'s booked ' + booked
                            + (stated == 0 ? '' : ' minus ' + stated + ' stated on the other upsell(s)')
                            + ' = ' + rest + ' of expansion, counted here.'));
                    }
                }
            }
        }
        return out;
    }

    private static Order_Form_Extraction__c marked(Order_Form_Extraction__c src, Decimal inc, String note) {
        Order_Form_Extraction__c c = new Order_Form_Extraction__c(Id = src.Id, Incremental_ARR__c = inc);
        c.Derived_Fields__c = joinTags(new List<String>{ MARK, src.Derived_Fields__c });
        try {
            Map<String, Object> ev = String.isBlank(src.Extract_Evidence__c)
                ? new Map<String, Object>()
                : (Map<String, Object>) JSON.deserializeUntyped(src.Extract_Evidence__c);
            ev.put('Incremental_ARR', new Map<String, Object>{ 'clause' => 'Computed by extractor', 'derived' => note });
            c.Extract_Evidence__c = JSON.serialize(ev).left(32768);
        } catch (Exception e) {
            // Evidence that is not a JSON object is left as it is.
        }
        notes.put(src.Id, src.Opportunity__r.Name + ' | incremental ' + src.Incremental_ARR__c + ' -> ' + inc + ' | ' + note);
        return c;
    }
}
