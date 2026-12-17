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
// each. A re-read that finds no lines leaves the lines already there.
//
// EXTRACTIONS: the extractions to re-read, by name. At most 25 a run.
// DRY_RUN = true (default) lists them and their lines as they stand.
//
// Run: sf apex run --target-org rogo --file scripts/apex/rereadOrderFormLines.apex
// =============================================================================

Boolean DRY_RUN = true;   // <-- false to start the re-read
List<String> EXTRACTIONS = new List<String>{
    // Read on 17 Dec 2026 when a line's dates meant the period charged; they mean access.
    'OFE-05306',  // TD | CIB - Post Pilot Expansion
    // Lines left without dates: they name a "Year" that is not a whole contract year.
    'OFE-04246',  // Truist | CIB Expansion | 500 Seats
    'OFE-04315',  // Leerink Partners // 2-Year Flat Renewal
    'OFE-04683',  // Catalyst Strategic Advisors | Upsell
    'OFE-04866',  // Catalyst Strategic Advisors | Contract Replacement
    'OFE-04719',  // Stifel | Expansion | IB + ER + FI Division-Wide
    'OFE-04722',  // Arma | Expansion | 40 Seats
    'OFE-04742',  // Baird | Research Division ELA
    'OFE-04789',  // Stifel Bank | Expansion | Venture Banking
    'OFE-04942',  // Rothschild | Global Advisory ELA
    'OFE-05111',  // Nomura | Japan | 1100 Users
    // A ramp inside the term: 450 licenses from 30 June 2026; seats stepped up in 2025.
    'OFE-04227',  // Nomura // Expand (+151 Seats)
    'OFE-04229',  // Nomura // Expand (+350 Seats)
    'OFE-04832',  // Nomura // 2028 Contract Extension (749 Seats)
    'OFE-04598'   // Wells Fargo | IB Land | 2000 Users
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
