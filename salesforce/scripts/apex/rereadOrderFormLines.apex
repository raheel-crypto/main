// =============================================================================
// Re-read the product lines of chosen extractions (for a ramp's dates)
// =============================================================================
// A ramp inside the term - users who start in April, a fee charged for nine of
// twelve months - is dated only on the paper. New extractions read each line's
// own start and end date; lines read before that have the contract year their
// wording names, or the contract term (scripts/apex/dateOrderFormLines.apex).
// A line's dates are when the customer has it (access), not when it is billed.
//
// This re-reads the files of the extractions named below with the FOCUSED
// lines prompt and replaces only their lines (and the line totals). Nothing
// else on the extraction changes. One API call per extraction, about a minute
// each. A re-read that finds no lines, or prices no recurring line where the
// stored lines do, leaves the lines already there.
//
// EXTRACTIONS: the extractions to re-read, by name. At most 25 a run.
// DRY_RUN = true (default) lists them and their lines as they stand.
//
// Run: sf apex run --target-org rogo --file scripts/apex/rereadOrderFormLines.apex
// =============================================================================

Boolean DRY_RUN = true;   // <-- false to start the re-read
List<String> EXTRACTIONS = new List<String>{
    // Re-read on 17 Dec 2026 and came back worse: one hosting line where the paper has seven.
    'OFE-04227',  // Nomura // Expand (+151 Seats)
    // Its Year 1 hosting fee was filed as Rogo Seats (2,450 seats on a $100,000 hosting line).
    'OFE-04832'   // Nomura // 2028 Contract Extension (749 Seats)
};

Map<Id, Order_Form_Extraction__c> rows = new Map<Id, Order_Form_Extraction__c>([
    SELECT Id, Name, Opportunity__r.Name, Contract_Start_Date__c, Contract_End_Date__c, Lines_Read_At__c
    FROM Order_Form_Extraction__c
    WHERE Name IN :EXTRACTIONS AND Extraction_Status__c IN ('Success', 'Incomplete')
]);
if (rows.size() > 25) {
    System.debug('--- ' + rows.size() + ' extractions named: at most 25 a run. Nothing started.');
} else {
    for (Order_Form_Extraction__c r : rows.values()) {
        System.debug('--- ' + r.Name + ' | ' + r.Opportunity__r.Name + ' | term '
            + (r.Contract_Start_Date__c == null ? '?' : String.valueOf(r.Contract_Start_Date__c).left(10)) + ' to '
            + (r.Contract_End_Date__c == null ? '?' : String.valueOf(r.Contract_End_Date__c).left(10))
            + ' | lines read ' + r.Lines_Read_At__c);
    }
    for (Order_Form_Line__c l : [
        SELECT Extraction__r.Name, Line_Number__c, Product__c, Label__c, Quantity__c, Amount__c, Start_Date__c,
               End_Date__c, Dates_From__c
        FROM Order_Form_Line__c WHERE Extraction__c IN :rows.keySet() ORDER BY Extraction__r.Name, Line_Number__c
    ]) {
        System.debug('   ' + l.Extraction__r.Name + ' line ' + l.Line_Number__c + ' | ' + l.Product__c + ' | ' + l.Label__c
            + ' | qty ' + l.Quantity__c + ' | amount ' + l.Amount__c + ' | '
            + (l.Dates_From__c == null ? 'no dates'
                : (l.Start_Date__c == null ? '?' : String.valueOf(l.Start_Date__c).left(10)) + ' to '
                    + (l.End_Date__c == null ? '?' : String.valueOf(l.End_Date__c).left(10)) + ' (' + l.Dates_From__c + ')'));
    }
    if (rows.isEmpty()) {
        System.debug('--- No readable extraction with those names.');
    } else if (DRY_RUN) {
        System.debug('--- DRY RUN: nothing started. Set DRY_RUN = false to re-read ' + rows.size() + ' extraction(s).');
    } else {
        Id jobId = Database.executeBatch(new OrderFormLinesBackfillBatch(new Set<Id>(rows.keySet())), 1);
        System.debug('--- Started the lines re-read (' + jobId + ') for ' + rows.size() + ' extraction(s). Watch it under '
            + 'Setup > Apex Jobs, then run this again with DRY_RUN = true to see the new lines.');
    }
}
