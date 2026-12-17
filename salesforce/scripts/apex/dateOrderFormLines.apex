// =============================================================================
// Put a start and an end date on the Order Form Lines already saved
// =============================================================================
// Each Order Form Line now carries Start Date, End Date and Dates From:
//   Order form     - the paper gives the line its own period (a ramp, a
//                    contract year); read from the paper by new extractions
//   Contract year  - worked out from the contract year the line names
//                    ("12 months Contract Year 2")
//   Contract term  - the line runs the whole term
// New extractions and re-reads get them as they are saved. This fills the
// lines saved before, from what is already stored: no re-reading, no API
// calls, nothing on the extraction itself changes. Safe to run again.
//
// ACTION = 'START'  starts the batch (a few minutes).
// ACTION = 'REPORT' shows where the lines stand, and lists the deals worth
//                   re-reading for their dates (scripts/apex/rereadOrderFormLines.apex):
//                   those whose recurring lines got no dates (they name a "Year 2"
//                   that is not a whole contract year - the dates are on the paper),
//                   and those whose lines mix a named contract year with lines
//                   that name none (a ramp).
//
// Run: sf apex run --target-org rogo --file scripts/apex/dateOrderFormLines.apex
// =============================================================================

String ACTION = 'START';   // <-- 'START' or 'REPORT'

if (ACTION == 'START') {
    Id jobId = Database.executeBatch(new OrderFormLineDatesBatch(), 200);
    System.debug('--- Started OrderFormLineDatesBatch (' + jobId + '). Watch it under Setup > Apex Jobs, then run this '
        + 'again with ACTION = \'REPORT\'.');
} else {
    System.debug('--- Order Form Lines by where their dates come from:');
    for (AggregateResult ar : [
        SELECT Dates_From__c src, COUNT(Id) n FROM Order_Form_Line__c GROUP BY Dates_From__c ORDER BY COUNT(Id) DESC
    ]) {
        System.debug('   ' + (ar.get('src') == null ? '(no dates)' : (String) ar.get('src')) + ': ' + ar.get('n'));
    }
    Map<String, Integer> undated = new Map<String, Integer>();
    for (Order_Form_Line__c l : [
        SELECT Extraction__r.Name, Extraction__r.Opportunity__r.Name FROM Order_Form_Line__c
        WHERE Dates_From__c = null AND Extraction__r.Is_Current__c = true AND Basis__c != 'One-time'
          AND Product__c NOT IN ('Professional Services', 'True-Up')
        ORDER BY Extraction__r.Name
    ]) {
        String k = l.Extraction__r.Name + ' | ' + l.Extraction__r.Opportunity__r.Name;
        undated.put(k, (undated.containsKey(k) ? undated.get(k) : 0) + 1);
    }
    System.debug('--- Current deals with recurring lines left without dates (' + undated.size()
        + '): the year they name is not a whole contract year. Re-read them for the paper\'s dates.');
    for (String k : undated.keySet()) System.debug('   ' + k + ' | ' + undated.get(k) + ' line(s) without dates');
    Set<Id> named = new Set<Id>();
    for (AggregateResult ar : [
        SELECT Extraction__c ex FROM Order_Form_Line__c
        WHERE Dates_From__c = 'Contract year' AND Extraction__r.Is_Current__c = true GROUP BY Extraction__c LIMIT 2000
    ]) {
        named.add((Id) ar.get('ex'));
    }
    Map<String, Integer> mixed = new Map<String, Integer>();
    for (Order_Form_Line__c l : [
        SELECT Extraction__r.Name, Extraction__r.Opportunity__r.Name FROM Order_Form_Line__c
        WHERE Extraction__c IN :named AND Dates_From__c = 'Contract term' AND Recurring__c = true
          AND Product__c IN ('Rogo Seats', 'Arvo Seats', 'Paid Credits')
        ORDER BY Extraction__r.Name
    ]) {
        String k = l.Extraction__r.Name + ' | ' + l.Extraction__r.Opportunity__r.Name;
        mixed.put(k, (mixed.containsKey(k) ? mixed.get(k) : 0) + 1);
    }
    System.debug('--- Current deals with a named contract year beside seat or credit lines that name none ('
        + mixed.size() + '): candidates for a lines re-read.');
    for (String k : mixed.keySet()) System.debug('   ' + k + ' | ' + mixed.get(k) + ' line(s) on the contract term');
}
