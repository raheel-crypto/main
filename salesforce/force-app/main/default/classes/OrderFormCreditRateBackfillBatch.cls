/**
 * One-off clean-up for the rule "no credit rate where one fee buys the seats and
 * the credits that come with them" (17 Dec 2026).
 *
 * Extractions read before the rule hold a rate the extractor worked out as fee /
 * credits (Montgomery Street: $200,475 a year for 27 users and 7,000,000 credits
 * = $0.0286 a credit, above the paper's own $0.02 overage). Each candidate's
 * stored reply (Raw_Response__c) is run through the current code - no API call -
 * and its rate is cleared (write = true) only where the current rules leave it
 * blank for that reason. Kept, and listed:
 *  - a rate a person set by accepting a review finding (Human_Overrides__c);
 *  - a row whose stored reply cannot be re-read (re-extract the deal instead);
 *  - a rate the current rules still work out: the paper has no seats priced with
 *    its credits (a credit top-up, or a licence with no seat count).
 * A rate the paper states, or one a credit commitment prices, is not a candidate.
 *
 * Each cleared row's Contract follows in the same chunk. A Contract's
 * Credit_Rate__c is the blend ContractUsageRollup rolled up from its papers, and
 * the roll-up never clears one, so it is recomputed here without the cleared
 * rates: the blend of the papers that still price credits, or blank where none
 * does. A Contract whose rate is not the one its papers rolled up to is left
 * alone and listed for a hand check.
 *
 * Writes a CSV report to Files (title starting REPORT_TITLE); started and read by
 * scripts/apex/clearBundledCreditRates.apex.
 */
public with sharing class OrderFormCreditRateBackfillBatch implements Database.Batchable<SObject>, Database.Stateful {

    public static final String REPORT_TITLE = 'Credit rate clean-up report';
    private static final Set<String> READABLE = new Set<String>{ 'Success', 'Incomplete' };
    private static final String FIELD = 'Credit_Rate__c';
    private static final String KEY = 'Credit_Rate';
    // Rates are held to six decimals.
    private static final Decimal TOLERANCE = 0.000002;

    private final Boolean write;
    // The report's sections, in the order a reader needs them.
    private final List<String> failedLines = new List<String>();
    private final List<String> keptLines = new List<String>();
    private final List<String> clearedLines = new List<String>();
    public Integer checked = 0;
    public Integer cleared = 0;
    public Integer stillPriced = 0;
    public Integer otherReason = 0;
    public Integer byPerson = 0;
    public Integer unreadable = 0;
    public Integer notComputed = 0;
    public Integer notSaved = 0;
    // Extractions cleared so far (dry run: planned), so a later chunk sees them as blank.
    private final Set<Id> clearedIds = new Set<Id>();
    // Contracts of the cleared rows: label, the rate before the run, the rate after it
    // (dry run: planned; a null value is a blank rate), why one is kept, and its papers.
    private final Map<Id, String> contractLabel = new Map<Id, String>();
    private final Map<Id, Decimal> contractWas = new Map<Id, Decimal>();
    private final Map<Id, Decimal> contractNow = new Map<Id, Decimal>();
    private final Map<Id, String> contractKept = new Map<Id, String>();
    private final Map<Id, List<String>> contractPapers = new Map<Id, List<String>>();

    public OrderFormCreditRateBackfillBatch(Boolean write) {
        this.write = write == true;
    }

    public Database.QueryLocator start(Database.BatchableContext bc) {
        // A Contract's rows together, so its rate is recomputed in as few chunks as possible.
        return Database.getQueryLocator([
            SELECT Id FROM Order_Form_Extraction__c
            WHERE Credit_Rate__c != null AND Extraction_Status__c IN :READABLE
              AND (Credit_Commit_Fee__c = null OR Credit_Commit_Fee__c <= 0)
            ORDER BY Applied_Contract__c NULLS LAST, Id
        ]);
    }

    public void execute(Database.BatchableContext bc, List<Order_Form_Extraction__c> scope) {
        List<Order_Form_Extraction__c> toClear = new List<Order_Form_Extraction__c>();   // as saved
        List<Order_Form_Extraction__c> updates = new List<Order_Form_Extraction__c>();
        Map<Id, String> whyById = new Map<Id, String>();
        for (Order_Form_Extraction__c r : [
            SELECT Id, Name, Opportunity__c, Opportunity__r.Name, Opportunity__r.Type, Raw_Response__c,
                   Credit_Rate__c, Base_ARR__c, Seats_Added__c, Resulting_Seats__c, Line_Items__c,
                   Derived_Fields__c, Extract_Evidence__c, Human_Overrides__c, Applied_Contract__c
            FROM Order_Form_Extraction__c WHERE Id IN :scope
        ]) {
            if (r.Credit_Rate__c == null) continue;   // cleared since the job started
            checked++;
            if (!computed(r)) {
                notComputed++;   // the paper states it: not this rule's business
                continue;
            }
            if (setByPerson(r.Human_Overrides__c)) {
                byPerson++;
                keptLines.add(line(r, String.valueOf(r.Credit_Rate__c),
                    '(kept: a person set this rate by accepting a review finding)'));
                continue;
            }
            Order_Form_Extraction__c fresh = OrderFormArrRederiveBatch.rederive(r);
            if (fresh == null || !READABLE.contains(fresh.Extraction_Status__c)) {
                unreadable++;
                keptLines.add(line(r, String.valueOf(r.Credit_Rate__c),
                    '(not checked: the stored reply cannot be re-read - re-extract the deal to apply the rule)'));
                continue;
            }
            String freshEvidence = fresh.Extract_Evidence__c == null ? '' : fresh.Extract_Evidence__c;
            if (fresh.Credit_Rate__c != null) {
                stillPriced++;
                keptLines.add(line(r, String.valueOf(r.Credit_Rate__c), '(kept: the current rules still work out '
                    + fresh.Credit_Rate__c + ' - no seats are priced with these credits)'));
                continue;
            }
            if (!freshEvidence.contains(OrderFormExtractionJob.CREDITS_WITH_SEATS)) {
                otherReason++;
                keptLines.add(line(r, String.valueOf(r.Credit_Rate__c),
                    '(kept: the current rules leave it blank for another reason - re-extract the deal to apply)'));
                continue;
            }
            String note = noteFor(freshEvidence);
            String detail = note == null ? null
                : note.substringBetween(OrderFormExtractionJob.CREDITS_WITH_SEATS + ': ', ', and the paper');
            whyById.put(r.Id, '(blank: ' + (detail == null ? 'one fee buys the seats and the credits' : detail) + ')');
            toClear.add(r);
            if (write) {
                Order_Form_Extraction__c upd = new Order_Form_Extraction__c(Id = r.Id,
                    Extract_Evidence__c = OrderFormArrRederiveBatch.mergeEvidence(
                        r.Extract_Evidence__c, fresh.Extract_Evidence__c, new Set<String>{ KEY }),
                    Derived_Fields__c = RenewalUpsellSplit.joinTags(new List<String>{ r.Derived_Fields__c, KEY }));
                upd.Credit_Rate__c = null;   // assigned, so the update clears it
                updates.add(upd);
            }
        }

        Set<Id> failed = new Set<Id>();
        if (!updates.isEmpty()) {
            List<Database.SaveResult> saves = Database.update(updates, false);
            for (Integer i = 0; i < saves.size(); i++) {
                if (saves[i].isSuccess()) continue;
                failed.add(updates[i].Id);
                notSaved++;
                failedLines.add(notSavedLine(String.valueOf(updates[i].Id), saves[i]));
            }
        }
        Map<Id, Order_Form_Extraction__c> clearedNow = new Map<Id, Order_Form_Extraction__c>();
        for (Order_Form_Extraction__c r : toClear) {
            if (failed.contains(r.Id)) continue;
            cleared++;
            clearedNow.put(r.Id, r);
            clearedLines.add(line(r, String.valueOf(r.Credit_Rate__c), whyById.get(r.Id)));
        }
        followContracts(clearedNow);
        clearedIds.addAll(clearedNow.keySet());
    }

    // The Contracts of the rows this chunk cleared: each one's rate without them.
    private void followContracts(Map<Id, Order_Form_Extraction__c> clearedNow) {
        Set<Id> contractIds = new Set<Id>();
        for (Order_Form_Extraction__c r : clearedNow.values()) {
            if (r.Applied_Contract__c != null) contractIds.add(r.Applied_Contract__c);
        }
        if (contractIds.isEmpty()) return;
        Map<Id, List<Order_Form_Extraction__c>> deals = ContractUsageRollup.dealRows(contractIds);
        List<Contract> updates = new List<Contract>();
        Map<Id, Decimal> heldById = new Map<Id, Decimal>();
        for (Contract c : [
            SELECT Id, ContractNumber, Account.Name, Credit_Rate__c, Reconciliation_Notes__c
            FROM Contract WHERE Id IN :contractIds
        ]) {
            List<Order_Form_Extraction__c> rows = deals.get(c.Id);
            if (rows == null) continue;
            // The rate the Contract holds: on a dry run, the one an earlier chunk planned.
            Decimal held = (!write && contractNow.containsKey(c.Id)) ? contractNow.get(c.Id) : c.Credit_Rate__c;
            if (held == null) continue;   // already blank

            // Its papers as they were before this chunk, then without the rates it cleared.
            List<String> papers = new List<String>();
            Boolean isOnePapersRate = false;
            for (Order_Form_Extraction__c r : rows) {
                Order_Form_Extraction__c saved = clearedNow.get(r.Id);
                if (saved != null) {
                    r.Credit_Rate__c = saved.Credit_Rate__c;
                    papers.add(saved.Name);
                    if (near(held, saved.Credit_Rate__c)) isOnePapersRate = true;
                } else if (clearedIds.contains(r.Id)) {
                    r.Credit_Rate__c = null;
                }
            }
            if (papers.isEmpty()) continue;   // an old version: the deal's current row is what counts
            Decimal before = ContractUsageRollup.fold(rows).creditRate;
            for (Order_Form_Extraction__c r : rows) {
                if (clearedNow.containsKey(r.Id)) r.Credit_Rate__c = null;
            }
            Decimal after = ContractUsageRollup.fold(rows).creditRate;

            if (!contractWas.containsKey(c.Id)) {
                contractWas.put(c.Id, c.Credit_Rate__c);
                contractLabel.put(c.Id, 'Contract ' + c.ContractNumber + ','
                    + csv(c.Account == null ? null : c.Account.Name));
                contractPapers.put(c.Id, new List<String>());
            }
            contractPapers.get(c.Id).addAll(papers);
            if (contractKept.containsKey(c.Id)) continue;
            if (!near(held, before) && !isOnePapersRate) {
                // Not the roll-up of its papers, nor one paper's own rate: someone set it.
                contractKept.put(c.Id, '(kept: not the rate its papers roll up to - '
                    + (before == null ? 'none' : String.valueOf(before)) + ' - so it may be set by hand: check it)');
                continue;
            }
            if (near(held, after)) continue;
            heldById.put(c.Id, held);
            contractNow.put(c.Id, after);
            if (write) {
                String notes = (c.Reconciliation_Notes__c == null ? '' : c.Reconciliation_Notes__c + '\n')
                    + 'Credit rate (recomputed ' + String.valueOf(Date.today()) + '): ' + held + ' -> '
                    + (after == null ? 'blank' : String.valueOf(after)) + '. No rate is worked out where one fee buys '
                    + 'the seats and the credits that come with them (' + String.join(papers, ', ') + ').';
                Contract upd = new Contract(Id = c.Id,
                    Reconciliation_Notes__c = notes.length() > 32768 ? notes.substring(0, 32768) : notes);
                upd.Credit_Rate__c = after;   // assigned, so a blank clears it
                updates.add(upd);
            }
        }
        if (updates.isEmpty()) return;
        List<Database.SaveResult> saves = Database.update(updates, false);
        for (Integer i = 0; i < saves.size(); i++) {
            if (saves[i].isSuccess()) continue;
            notSaved++;
            contractNow.put(updates[i].Id, heldById.get(updates[i].Id));   // still what it was
            failedLines.add(notSavedLine(contractLabel.get(updates[i].Id).substringBefore(','), saves[i]));
        }
    }

    public void finish(Database.BatchableContext bc) {
        List<String> keptContracts = new List<String>();
        List<String> changedContracts = new List<String>();
        Integer toBlank = 0;
        for (Id contractId : contractWas.keySet()) {
            String papers = ' (' + String.join(contractPapers.get(contractId), ' ') + ')';
            Decimal was = contractWas.get(contractId);
            if (contractNow.containsKey(contractId) && !near(was, contractNow.get(contractId))) {
                Decimal now = contractNow.get(contractId);
                if (now == null) toBlank++;
                changedContracts.add(contractLabel.get(contractId) + ',,Credit_Rate (contract),' + was + ','
                    + csv((now == null ? '(blank: none of its papers prices credits on their own)'
                        : now + ' (the blend of its papers that still price credits)') + papers));
            }
            if (contractKept.containsKey(contractId)) {
                keptContracts.add(contractLabel.get(contractId) + ',,Credit_Rate (contract),' + was + ','
                    + csv(contractKept.get(contractId) + papers));
            }
        }
        List<String> lines = new List<String>{ 'record,deal or account,type,field,saved,now' };
        lines.addAll(failedLines);
        lines.addAll(keptContracts);
        lines.addAll(keptLines);
        lines.addAll(changedContracts);
        lines.addAll(clearedLines);
        lines.add('');
        lines.add('# ' + (write ? 'Written' : 'Dry run (nothing written)') + ': ' + checked
            + ' extraction(s) with a credit rate and no credit commitment checked. ' + cleared
            + (write ? ' cleared' : ' would be cleared') + ' (one fee buys the seats and the credits). Kept: '
            + stillPriced + ' the current rules still price, ' + byPerson + ' set by a person, ' + unreadable
            + ' whose stored reply could not be re-read, ' + otherReason + ' the current rules blank for another '
            + 'reason (re-extract), ' + notComputed + ' the paper states. Contracts: '
            + changedContracts.size() + (write ? ' changed' : ' would change') + ' (' + toBlank + ' to blank, '
            + (changedContracts.size() - toBlank) + ' to the blend of their other papers), ' + keptContracts.size()
            + ' kept for a hand check.'
            + (notSaved > 0 ? ' ' + notSaved + ' could NOT be saved (see the NOT SAVED lines).' : ''));
        insert new ContentVersion(
            Title = REPORT_TITLE + (write ? ' (written) ' : ' (dry run) ') + System.now().format('yyyy-MM-dd HH:mm'),
            PathOnClient = 'credit-rate-clean-up.csv',
            VersionData = Blob.valueOf(String.join(lines, '\n'))
        );
    }

    // The extractor worked the saved rate out: its tag, or a computed note, is on the row.
    @TestVisible
    private static Boolean computed(Order_Form_Extraction__c r) {
        if (String.isNotBlank(r.Derived_Fields__c)) {
            for (String tag : r.Derived_Fields__c.split(';')) {
                if (tag.trim() == KEY) return true;
            }
        }
        String saved = noteFor(r.Extract_Evidence__c);
        return saved != null && saved.startsWith('Derived:');
    }

    @TestVisible
    private static Boolean setByPerson(String overridesJson) {
        for (String f : OrderFormOverrides.parse(overridesJson).keySet()) {
            if (f.equalsIgnoreCase(FIELD)) return true;
        }
        return false;
    }

    // The computed note on the credit rate in an evidence JSON; null when there is none.
    @TestVisible
    private static String noteFor(String evidenceJson) {
        if (String.isBlank(evidenceJson)) return null;
        try {
            Object entry = ((Map<String, Object>) JSON.deserializeUntyped(evidenceJson)).get(KEY);
            if (!(entry instanceof Map<String, Object>)) return null;
            Object derived = ((Map<String, Object>) entry).get('derived');
            return derived == null ? null : String.valueOf(derived);
        } catch (Exception e) {
            return null;
        }
    }

    private static Boolean near(Decimal a, Decimal b) {
        return a == b || (a != null && b != null && (a - b).abs() <= TOLERANCE);
    }

    private static String line(Order_Form_Extraction__c r, String saved, String now) {
        return String.join(new List<String>{ r.Name, csv(r.Opportunity__r == null ? null : r.Opportunity__r.Name),
            csv(r.Opportunity__r == null ? null : r.Opportunity__r.Type), KEY, csv(saved), csv(now) }, ',');
    }

    private static String notSavedLine(String record, Database.SaveResult save) {
        return String.join(new List<String>{ record, '', '', 'NOT SAVED', '',
            csv(save.getErrors().isEmpty() ? 'the update failed' : save.getErrors()[0].getMessage()) }, ',');
    }

    private static String csv(String v) {
        if (v == null) return '';
        return v.contains(',') || v.contains('"') ? '"' + v.replace('"', '""') + '"' : v;
    }
}
