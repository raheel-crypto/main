/**
 * Re-derives the ARR of existing extractions with the current rules - credit
 * commitments are always ARR; a multi-year deal's ARR is its terminal ARR -
 * WITHOUT re-reading: each candidate's stored reply (Raw_Response__c) is run
 * through the current code (OrderFormExtractionJob.rebuildFromReply, no API call)
 * and only Annual_Recurring_Revenue__c, Incremental_ARR__c, Resulting_ARR__c and
 * Base_ARR__c are compared and (write = true) copied back, with their derivation
 * notes. A human override (Human_Overrides__c) still wins. Candidates: current,
 * readable extractions with a term over 12 months or a credit commitment.
 * Writes a CSV report to Files (title starting REPORT_TITLE); started and read by
 * scripts/apex/rederiveArr.apex.
 */
public with sharing class OrderFormArrRederiveBatch implements Database.Batchable<SObject>, Database.Stateful {

    public static final String REPORT_TITLE = 'ARR re-derivation report';
    private static final List<String> FIELDS = new List<String>{
        'Annual_Recurring_Revenue__c', 'Incremental_ARR__c', 'Resulting_ARR__c', 'Base_ARR__c'
    };
    private static final Set<String> READABLE = new Set<String>{ 'Success', 'Incomplete' };

    private final Boolean write;
    private final List<String> lines = new List<String>{ 'extraction,deal,type,field,saved,rederived' };
    public Integer checked = 0;
    public Integer changed = 0;
    public Integer unreadable = 0;

    public OrderFormArrRederiveBatch(Boolean write) {
        this.write = write == true;
    }

    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id FROM Order_Form_Extraction__c
            WHERE Is_Current__c = true AND Extraction_Status__c IN :READABLE
              AND (Contract_Length_Months__c > 12 OR Credit_Commit_Fee__c > 0)
            ORDER BY Id
        ]);
    }

    public void execute(Database.BatchableContext bc, List<Order_Form_Extraction__c> scope) {
        List<Order_Form_Extraction__c> updates = new List<Order_Form_Extraction__c>();
        for (Order_Form_Extraction__c r : [
            SELECT Id, Name, Opportunity__c, Opportunity__r.Name, Opportunity__r.Type, Raw_Response__c,
                   Annual_Recurring_Revenue__c, Incremental_ARR__c, Resulting_ARR__c, Base_ARR__c,
                   Derived_Fields__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Id IN :scope
        ]) {
            checked++;
            Order_Form_Extraction__c fresh;
            try {
                fresh = String.isBlank(r.Raw_Response__c) ? null
                    : OrderFormExtractionJob.rebuildFromReply(r.Opportunity__c, new List<Id>(), r.Raw_Response__c);
            } catch (Exception e) {
                fresh = null;
            }
            if (fresh == null || !READABLE.contains(fresh.Extraction_Status__c)) {
                unreadable++;
                continue;
            }
            Order_Form_Extraction__c upd = new Order_Form_Extraction__c(Id = r.Id);
            Boolean differs = false;
            for (String f : FIELDS) {
                Decimal saved = (Decimal) r.get(f);
                Decimal now = (Decimal) fresh.get(f);
                if (saved == now || (saved != null && now != null && (saved - now).abs() <= 1)) continue;
                differs = true;
                upd.put(f, now);
                lines.add(String.join(new List<String>{ r.Name, csv(r.Opportunity__r == null ? null : r.Opportunity__r.Name),
                    csv(r.Opportunity__r == null ? null : r.Opportunity__r.Type), f.removeEnd('__c'),
                    saved == null ? '' : String.valueOf(saved), now == null ? '' : String.valueOf(now) }, ','));
            }
            if (!differs) continue;
            changed++;
            if (write) {
                upd.Extract_Evidence__c = mergeEvidence(r.Extract_Evidence__c, fresh.Extract_Evidence__c);
                upd.Derived_Fields__c = mergeTags(r.Derived_Fields__c, fresh.Derived_Fields__c);
                updates.add(upd);
            }
        }
        if (!updates.isEmpty()) Database.update(updates, false);
    }

    public void finish(Database.BatchableContext bc) {
        lines.add('');
        lines.add('# ' + (write ? 'Written' : 'Dry run (nothing written)') + ': ' + checked + ' checked, ' + changed
            + ' with a different ARR, ' + unreadable + ' whose stored reply could not be re-read.');
        insert new ContentVersion(
            Title = REPORT_TITLE + (write ? ' (written) ' : ' (dry run) ') + System.now().format('yyyy-MM-dd HH:mm'),
            PathOnClient = 'arr-rederivation.csv',
            VersionData = Blob.valueOf(String.join(lines, '\n'))
        );
    }

    // The ARR fields' derivation notes from the fresh read, on top of the saved evidence.
    private static String mergeEvidence(String saved, String fresh) {
        Map<String, Object> out;
        try {
            out = String.isBlank(saved) ? new Map<String, Object>() : (Map<String, Object>) JSON.deserializeUntyped(saved);
            Map<String, Object> f = String.isBlank(fresh) ? new Map<String, Object>()
                : (Map<String, Object>) JSON.deserializeUntyped(fresh);
            for (String k : new List<String>{ 'Annual_Recurring_Revenue', 'Incremental_ARR', 'Resulting_ARR', 'Base_ARR' }) {
                if (f.containsKey(k)) out.put(k, f.get(k));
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
