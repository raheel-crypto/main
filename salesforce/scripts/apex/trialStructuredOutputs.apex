// =============================================================================
// Structured outputs for the extraction call: side-by-side trial
// =============================================================================
// Before turning on Extraction_Structured_Output__c (Setup > Custom Metadata
// Types > Order Form Review Setting > Default), read a few real deals twice -
// free JSON (today) and the enforced format - and compare.
//
// Each deal costs two reads (about $1 for a large deal, less for a small one);
// one read per background job. Both reads are saved as NON-current versions of
// the deal (Model "... [trial: free JSON]" / "... [trial: structured]"):
// nothing current changes, no contract or review is touched.
//
// ACTION
//   'START'   - read OPP_IDS plus PICK_RECENT recent Closed Won deals (a mix of
//               types). Takes a minute or two per read; run REPORT when done.
//   'REPORT'  (default) - for each deal: did both reads parse, the key fields
//               that differ, output tokens and stop reason. Changes nothing.
//   'CLEANUP' - delete the trial rows.
//
// Run: sf apex run --target-org rogo --file scripts/apex/trialStructuredOutputs.apex
// =============================================================================

String ACTION = 'REPORT';    // <-- 'START', 'REPORT' or 'CLEANUP'
Integer PICK_RECENT = 6;     // recent Closed Won deals added to OPP_IDS
List<Id> OPP_IDS = new List<Id>{
    '006V400000OJgaPIAT',    // Oppenheimer // Wall to wall IBD (platform fee + term credit commitment)
    '006V400000KecavIAB',    // TD | CIB expansion (large, two-year ramp)
    '006cv000013WDj5AAG',    // Wells Fargo | 2027 Renewal (large)
    '006cv00000tYcXsAAK'     // Serent Capital | Pilot
};

String FREE = OrderFormStructuredTrial.TAG_FREE;
String STRUCT = OrderFormStructuredTrial.TAG_STRUCTURED;

if (ACTION == 'CLEANUP') {
    List<Order_Form_Extraction__c> rows = [SELECT Id FROM Order_Form_Extraction__c
                                           WHERE Model__c LIKE '%[trial:%' AND Is_Current__c = false LIMIT 500];
    delete rows;
    System.debug('--- Deleted ' + rows.size() + ' trial row(s).');
    return;
}

if (ACTION == 'START') {
    List<Id> ids = new List<Id>(OPP_IDS);
    Map<String, Integer> perType = new Map<String, Integer>();
    for (Order_Form_Extraction__c r : [
        SELECT Opportunity__c, Opportunity__r.Type FROM Order_Form_Extraction__c
        WHERE Is_Current__c = true AND Extraction_Status__c = 'Success' AND Opportunity__r.IsWon = true
          AND Opportunity__r.CloseDate = LAST_N_DAYS:90 AND Opportunity__c NOT IN :OPP_IDS
        ORDER BY Opportunity__r.CloseDate DESC LIMIT 60
    ]) {
        if (ids.size() >= OPP_IDS.size() + PICK_RECENT) break;
        // A mix: at most two of each type.
        String t = r.Opportunity__r.Type == null ? 'none' : r.Opportunity__r.Type;
        Integer n = perType.containsKey(t) ? perType.get(t) : 0;
        if (n >= 2) continue;
        perType.put(t, n + 1);
        ids.add(r.Opportunity__c);
    }
    Id jobId = System.enqueueJob(new OrderFormStructuredTrial(ids));
    System.debug('--- Started (job ' + jobId + '): ' + ids.size() + ' deal(s), ' + (ids.size() * 2) + ' reads, roughly $'
        + ids.size() + ' at most. Run REPORT when Setup > Apex Jobs shows OrderFormStructuredTrial finished.');
    return;
}

// REPORT
List<String> FIELDS = new List<String>{
    'Extraction_Status__c', 'Type__c', 'Contract_Start_Date__c', 'Contract_End_Date__c', 'Contract_Length_Months__c',
    'Seat_Licenses__c', 'Seats_Added__c', 'Value_Basis__c', 'License_Fees__c', 'Platform_Connection_Fee__c',
    'Credit_Commit_Fee__c', 'Annual_Recurring_Revenue__c', 'Incremental_ARR__c', 'Total_Contract_Value__c',
    'Credits_Purchased__c', 'Credit_Rate__c', 'Overage_Rate__c', 'Renewal_Terms__c', 'Payment_Terms__c',
    'Credit_Terms__c', 'Logo_Publicity_Rights__c', 'Subprocessor_Gate_Type__c', 'Model_Change_Requirement__c',
    'Non_Cancellable__c', 'Termination_For_Convenience__c', 'User_Reduction_Right__c', 'Billing_Entity_Name__c',
    'Lines_Recurring_Annual__c', 'Lines_Mismatch__c'
};
String soql = 'SELECT Id, Name, Opportunity__c, Opportunity__r.Name, Model__c, Raw_Response__c, Error_Message__c, '
    + String.join(FIELDS, ', ')
    + ' FROM Order_Form_Extraction__c WHERE Model__c LIKE \'%[trial:%\' AND Is_Current__c = false ORDER BY CreatedDate DESC';
Map<Id, Order_Form_Extraction__c> freeByOpp = new Map<Id, Order_Form_Extraction__c>();
Map<Id, Order_Form_Extraction__c> structByOpp = new Map<Id, Order_Form_Extraction__c>();
for (Order_Form_Extraction__c r : (List<Order_Form_Extraction__c>) Database.query(soql)) {
    Map<Id, Order_Form_Extraction__c> bucket = r.Model__c.contains(STRUCT) ? structByOpp : freeByOpp;
    if (!bucket.containsKey(r.Opportunity__c)) bucket.put(r.Opportunity__c, r);
}
Set<Id> opps = new Set<Id>(freeByOpp.keySet());
opps.addAll(structByOpp.keySet());
if (opps.isEmpty()) {
    System.debug('--- No trial reads yet. Set ACTION = \'START\'.');
    return;
}

Integer okFree = 0, okStruct = 0, pairs = 0, differing = 0;
Decimal outFree = 0, outStruct = 0;
for (Id oppId : opps) {
    Order_Form_Extraction__c f = freeByOpp.get(oppId);
    Order_Form_Extraction__c s = structByOpp.get(oppId);
    String name = (f != null ? f : s).Opportunity__r.Name;
    List<String> lines = new List<String>();
    List<Order_Form_Extraction__c> pair = new List<Order_Form_Extraction__c>{ f, s };
    for (Integer i = 0; i < 2; i++) {
        Order_Form_Extraction__c r = pair[i];
        if (r == null) continue;
        Boolean isFree = i == 0;
        String tag = isFree ? 'free JSON ' : 'structured';
        String stop = '?';
        Decimal outTokens = null;
        try {
            Map<String, Object> env = (Map<String, Object>) JSON.deserializeUntyped(r.Raw_Response__c);
            stop = String.valueOf(env.get('stop_reason'));
            Map<String, Object> usage = (Map<String, Object>) env.get('usage');
            if (usage != null && usage.get('output_tokens') != null) {
                outTokens = Decimal.valueOf(String.valueOf(usage.get('output_tokens')));
            }
        } catch (Exception e) {
            stop = 'no reply';
        }
        Boolean ok = r.Extraction_Status__c == 'Success' || r.Extraction_Status__c == 'Incomplete';
        if (ok && isFree) okFree++;
        if (ok && !isFree) okStruct++;
        if (outTokens != null) {
            if (isFree) outFree += outTokens;
            else outStruct += outTokens;
        }
        lines.add('   ' + tag + ': ' + r.Name + ' ' + r.Extraction_Status__c + ', stop ' + stop + ', '
            + (outTokens == null ? '?' : String.valueOf(outTokens)) + ' output tokens'
            + (ok ? '' : ' - ' + (r.Error_Message__c == null ? '' : r.Error_Message__c.left(200))));
    }
    if (f != null && s != null) {
        pairs++;
        List<String> diffs = new List<String>();
        for (String fld : FIELDS) {
            Object a = f.get(fld);
            Object b = s.get(fld);
            if (a instanceof Decimal && b instanceof Decimal
                    && ((Decimal) a).setScale(4, RoundingMode.HALF_UP) == ((Decimal) b).setScale(4, RoundingMode.HALF_UP)) continue;
            if (a == b) continue;
            diffs.add(fld.removeEnd('__c') + ': ' + a + ' -> ' + b);
        }
        if (!diffs.isEmpty()) differing++;
        lines.add('   ' + (diffs.isEmpty() ? 'same key fields' : diffs.size() + ' difference(s) (free -> structured): '
            + String.join(diffs, '; ')));
    } else {
        lines.add('   (the other read is not in yet)');
    }
    System.debug('--- ' + name + '\n' + String.join(lines, '\n'));
}
System.debug('--- Summary: ' + opps.size() + ' deal(s), ' + pairs + ' with both reads. Readable: free JSON ' + okFree
    + ', structured ' + okStruct + '. Deals with differing key fields: ' + differing + '. Output tokens: free JSON '
    + outFree + ', structured ' + outStruct + '.');
System.debug('--- A difference is not necessarily an error: the model reads a long contract a little differently '
    + 'each time. Look for misreads that only one format makes, and for failures.');
