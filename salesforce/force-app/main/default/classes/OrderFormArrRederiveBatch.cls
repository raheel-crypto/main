/**
 * Re-derives the money fields of existing extractions with the current rules,
 * WITHOUT re-reading: each candidate's stored reply (Raw_Response__c) is run
 * through the current code (OrderFormExtractionJob.rebuildFromReply, no API call)
 * and what the rules change is reported and (write = true) copied back with its
 * derivation notes. A human override (Human_Overrides__c) still wins.
 *
 * It changes only what the rules change, not what the org has done since:
 *  - the prior ARR is pinned to the one the extraction was saved against
 *    (Base_ARR__c), so an increment moves only when the paper's own ARR does;
 *  - an increment set by the renewal + upsell split is left to the split, which is
 *    run again after a write;
 *  - a row saved with no prior ARR, for which one is findable today, is listed for
 *    a re-extract and not written;
 *  - a saved number is never blanked.
 * Compared: ARR, Incremental ARR, Resulting ARR, Base ARR; the Type (when the
 * opportunity's has changed since); a hosting fee the stated fees include; the
 * seats of a paper that restates its contract or is an order form of its own; and
 * the lines check. Candidates: current, readable extractions with a term over 12
 * months, a credit commitment, or an Upsell on an order form of its own.
 * Writes a CSV report to Files (title starting REPORT_TITLE); started and read by
 * scripts/apex/rederiveArr.apex.
 */
public with sharing class OrderFormArrRederiveBatch implements Database.Batchable<SObject>, Database.Stateful {

    public static final String REPORT_TITLE = 'ARR re-derivation report';
    private static final List<String> ARR_FIELDS = new List<String>{
        'Annual_Recurring_Revenue__c', 'Incremental_ARR__c', 'Resulting_ARR__c', 'Base_ARR__c'
    };
    private static final List<String> SEAT_FIELDS = new List<String>{ 'Seats_Added__c', 'Resulting_Seats__c' };
    private static final Set<String> READABLE = new Set<String>{ 'Success', 'Incomplete' };
    private static final Set<String> AMEND_TYPES = new Set<String>{ 'Upsell', 'Downsell', 'Contract Restructure' };
    // RenewalUpsellSplit's tag on an increment it set.
    private static final String SPLIT_MARK = 'Incremental_ARR(renewal+upsell)';
    private static final String COMPUTED = 'Computed by extractor';

    private final Boolean write;
    private final List<String> lines = new List<String>{ 'extraction,deal,type,field,saved,rederived' };
    public Integer checked = 0;
    public Integer changed = 0;
    public Integer unreadable = 0;
    public Integer forReExtract = 0;
    public Integer notSaved = 0;

    public OrderFormArrRederiveBatch(Boolean write) {
        this.write = write == true;
    }

    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id FROM Order_Form_Extraction__c
            WHERE Is_Current__c = true AND Extraction_Status__c IN :READABLE
              AND (Contract_Length_Months__c > 12 OR Credit_Commit_Fee__c > 0
                   OR (Type__c = 'Upsell' AND Is_Amendment__c = false))
            ORDER BY Id
        ]);
    }

    public void execute(Database.BatchableContext bc, List<Order_Form_Extraction__c> scope) {
        List<Order_Form_Extraction__c> updates = new List<Order_Form_Extraction__c>();
        Set<Id> changedOpps = new Set<Id>();
        for (Order_Form_Extraction__c r : [
            SELECT Id, Name, Opportunity__c, Opportunity__r.Name, Opportunity__r.Type, Raw_Response__c,
                   Type__c, Model_Type__c, Annual_Recurring_Revenue__c, Incremental_ARR__c, Resulting_ARR__c,
                   Base_ARR__c, Platform_Connection_Fee__c, Seats_Added__c, Resulting_Seats__c,
                   Lines_Mismatch__c, Line_Items__c, Derived_Fields__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Id IN :scope
        ]) {
            checked++;
            Order_Form_Extraction__c fresh = rederive(r);
            if (fresh == null || !READABLE.contains(fresh.Extraction_Status__c)) {
                unreadable++;
                continue;
            }
            // The Type is rewritten only to follow the opportunity's, which has changed since
            // (Oppenheimer: New Business when read, Upsell eight minutes later). A paper the
            // current rules type differently for another reason (a Pilot reading now stands)
            // is a re-extract, not a re-derivation.
            Boolean typeMoved = fresh.Type__c != null && fresh.Type__c != r.Type__c;
            if (typeMoved && r.Type__c != null
                    && (r.Opportunity__r == null || fresh.Type__c != r.Opportunity__r.Type)) {
                forReExtract++;
                report(r, 'Type', r.Type__c, '(not written: the current rules type this paper ' + fresh.Type__c
                    + ' - re-extract to apply)');
                continue;
            }
            Order_Form_Extraction__c upd = new Order_Form_Extraction__c(Id = r.Id);
            Set<String> evidenceKeys = new Set<String>();
            String freshEvidence = fresh.Extract_Evidence__c == null ? '' : fresh.Extract_Evidence__c;
            Boolean differs = false;

            // A prior ARR that is findable today but was not when the row was saved is the
            // org moving on, not a rule: the deal is listed for a re-extract.
            if (r.Base_ARR__c == null && fresh.Base_ARR__c != null) {
                if (anyDiffers(r, fresh, ARR_FIELDS)) {
                    forReExtract++;
                    report(r, 'ARR fields', 'saved with no prior ARR',
                        '(not written: a prior ARR of ' + fresh.Base_ARR__c + ' is findable today - re-extract to apply)');
                }
            } else {
                Boolean bySplit = r.Derived_Fields__c != null && r.Derived_Fields__c.contains(SPLIT_MARK);
                Boolean kept = false;
                for (String f : ARR_FIELDS) {
                    if (f == 'Incremental_ARR__c' && bySplit) continue;
                    Decimal saved = (Decimal) r.get(f);
                    Decimal now = (Decimal) fresh.get(f);
                    if (same(saved, now)) continue;
                    if (now == null) {
                        kept = true;
                        report(r, f.removeEnd('__c'), String.valueOf(saved), '(blank - the saved value is kept)');
                        continue;
                    }
                    differs = true;
                    upd.put(f, now);
                    evidenceKeys.add(f.removeEnd('__c'));
                    report(r, f.removeEnd('__c'), saved == null ? '' : String.valueOf(saved), String.valueOf(now));
                }
                if (typeMoved) {
                    differs = true;
                    upd.Type__c = fresh.Type__c;
                    report(r, 'Type', r.Type__c == null ? '' : r.Type__c, fresh.Type__c);
                }
                // Seats, only where one of the two seat rules applies.
                Boolean restates = freshEvidence.contains(OrderFormExtractionJob.RESTATES_SEATS);
                if (restates || freshEvidence.contains(OrderFormExtractionJob.OWN_ORDER_FORM)) {
                    for (String f : SEAT_FIELDS) {
                        Decimal saved = (Decimal) r.get(f);
                        Decimal now = (Decimal) fresh.get(f);
                        if (same(saved, now) || (now == null && !restates)) continue;
                        differs = true;
                        upd.put(f, now);
                        evidenceKeys.add(f.removeEnd('__c'));
                        report(r, f.removeEnd('__c'), saved == null ? '' : String.valueOf(saved),
                            now == null ? '(blank - not derived)' : String.valueOf(now));
                    }
                }
                // The lines check, where it was run against the figures now on the row.
                Boolean splitIncrement = bySplit && AMEND_TYPES.contains(fresh.Type__c);
                if (!kept && !splitIncrement && fresh.Lines_Mismatch__c != null
                        && fresh.Lines_Mismatch__c != (r.Lines_Mismatch__c == true)) {
                    differs = true;
                    upd.Lines_Mismatch__c = fresh.Lines_Mismatch__c;
                    evidenceKeys.add('Lines_Recurring_Annual');
                    report(r, 'Lines_Mismatch', String.valueOf(r.Lines_Mismatch__c == true),
                        String.valueOf(fresh.Lines_Mismatch__c));
                }
            }
            // A hosting fee the stated fees include (it changes no other figure).
            if (r.Platform_Connection_Fee__c == null && fresh.Platform_Connection_Fee__c != null) {
                differs = true;
                upd.Platform_Connection_Fee__c = fresh.Platform_Connection_Fee__c;
                evidenceKeys.add('Platform_Connection_Fee');
                evidenceKeys.add('Credit_Commit_Fee');   // the split check ran with the hosting fee
                report(r, 'Platform_Connection_Fee', '', String.valueOf(fresh.Platform_Connection_Fee__c));
            }
            if (!differs) continue;
            changed++;
            if (write) {
                if (String.isBlank(r.Model_Type__c) && fresh.Model_Type__c != null) upd.Model_Type__c = fresh.Model_Type__c;
                upd.Extract_Evidence__c = mergeEvidence(r.Extract_Evidence__c, fresh.Extract_Evidence__c, evidenceKeys);
                upd.Derived_Fields__c = mergeTags(r.Derived_Fields__c, fresh.Derived_Fields__c);
                updates.add(upd);
                if (r.Opportunity__c != null) changedOpps.add(r.Opportunity__c);
            }
        }
        if (!updates.isEmpty()) {
            List<Database.SaveResult> saves = Database.update(updates, false);
            for (Integer i = 0; i < saves.size(); i++) {
                if (saves[i].isSuccess()) continue;
                notSaved++;
                lines.add(String.join(new List<String>{ String.valueOf(updates[i].Id), '', '', 'NOT SAVED', '',
                    csv(saves[i].getErrors().isEmpty() ? 'the update failed' : saves[i].getErrors()[0].getMessage()) }, ','));
            }
            // The paper totals moved: the renewal + upsell pairs are split again.
            RenewalUpsellSplit.applyForOpportunities(changedOpps);
        }
    }

    public void finish(Database.BatchableContext bc) {
        lines.add('');
        lines.add('# ' + (write ? 'Written' : 'Dry run (nothing written)') + ': ' + checked + ' checked, ' + changed
            + ' with a change, ' + forReExtract + ' to re-extract (listed, not written), ' + unreadable
            + ' whose stored reply could not be re-read.'
            + (notSaved > 0 ? ' ' + notSaved + ' could NOT be saved (see the NOT SAVED lines).' : '')
            + (write ? ' Renewal + upsell pairs were split again.'
                     : ' Increments set by the renewal + upsell split are not listed: they are split again on a write.'));
        insert new ContentVersion(
            Title = REPORT_TITLE + (write ? ' (written) ' : ' (dry run) ') + System.now().format('yyyy-MM-dd HH:mm'),
            PathOnClient = 'arr-rederivation.csv',
            VersionData = Blob.valueOf(String.join(lines, '\n'))
        );
    }

    // The stored reply through the current code, against the prior ARR the row was
    // saved with and its saved lines. Null when it cannot be re-read.
    private static Order_Form_Extraction__c rederive(Order_Form_Extraction__c r) {
        if (String.isBlank(r.Raw_Response__c)) return null;
        OrderFormExtractionJob.pinnedPrior = r.Base_ARR__c == null
            ? null : new OrderFormExtractionJob.PriorPosition(r.Base_ARR__c);
        OrderFormExtractionJob.savedLines = r.Line_Items__c;
        try {
            return OrderFormExtractionJob.rebuildFromReply(r.Opportunity__c, new List<Id>(), r.Raw_Response__c);
        } catch (Exception e) {
            return null;
        } finally {
            OrderFormExtractionJob.pinnedPrior = null;
            OrderFormExtractionJob.savedLines = null;
        }
    }

    private static Boolean same(Decimal saved, Decimal now) {
        return saved == now || (saved != null && now != null && (saved - now).abs() <= 1);
    }

    private static Boolean anyDiffers(Order_Form_Extraction__c r, Order_Form_Extraction__c fresh, List<String> fields) {
        for (String f : fields) {
            if (!same((Decimal) r.get(f), (Decimal) fresh.get(f))) return true;
        }
        return false;
    }

    private void report(Order_Form_Extraction__c r, String field, String saved, String now) {
        lines.add(String.join(new List<String>{ r.Name, csv(r.Opportunity__r == null ? null : r.Opportunity__r.Name),
            csv(r.Opportunity__r == null ? null : r.Opportunity__r.Type), field, csv(saved), csv(now) }, ','));
    }

    // The rewritten fields' notes from the fresh read, on top of the saved evidence. A
    // saved note the fresh read no longer makes (a computed one) is dropped with it.
    @TestVisible
    private static String mergeEvidence(String saved, String fresh, Set<String> keys) {
        Map<String, Object> out;
        try {
            out = String.isBlank(saved) ? new Map<String, Object>() : (Map<String, Object>) JSON.deserializeUntyped(saved);
            Map<String, Object> f = String.isBlank(fresh) ? new Map<String, Object>()
                : (Map<String, Object>) JSON.deserializeUntyped(fresh);
            for (String k : keys) {
                if (f.containsKey(k)) {
                    out.put(k, f.get(k));
                } else if (out.get(k) instanceof Map<String, Object>) {
                    Map<String, Object> entry = (Map<String, Object>) out.get(k);
                    if (String.valueOf(entry.get('clause')) == COMPUTED) out.remove(k);
                    else entry.remove('derived');
                }
            }
        } catch (Exception e) {
            return saved;
        }
        return JSON.serialize(out).left(32768);
    }

    private static String mergeTags(String saved, String fresh) {
        Set<String> tags = new Set<String>();
        List<String> out = new List<String>();
        for (String s : new List<String>{ saved, fresh }) {
            if (String.isBlank(s)) continue;
            for (String t : s.split(';')) {
                if (String.isNotBlank(t) && tags.add(t.trim())) out.add(t.trim());
            }
        }
        return out.isEmpty() ? null : String.join(out, ';').left(255);
    }

    private static String csv(String v) {
        if (v == null) return '';
        return v.contains(',') || v.contains('"') ? '"' + v.replace('"', '""') + '"' : v;
    }
}
