@isTest
private class OrderFormVerificationTest {

    @testSetup
    static void grantValidationBypass() {
        List<CustomPermission> perms = [
            SELECT Id FROM CustomPermission WHERE DeveloperName = 'Bypass_Validations' LIMIT 1
        ];
        if (perms.isEmpty()) return;
        PermissionSet ps = new PermissionSet(Name = 'OFV_Test_Bypass', Label = 'OFV Test Bypass');
        insert ps;
        insert new SetupEntityAccess(ParentId = ps.Id, SetupEntityId = perms[0].Id);
        insert new PermissionSetAssignment(AssigneeId = UserInfo.getUserId(), PermissionSetId = ps.Id);
    }

    private static void reviewerOff() {
        OrderFormReviewer.settingsOverride = new Order_Form_Review_Setting__mdt(Mode__c = 'Off');
    }

    // Opportunity with read-only fields (IsWon) for the pure comparison.
    private static Opportunity opp(String json) {
        return (Opportunity) System.JSON.deserialize(json, Opportunity.class);
    }

    private static Opportunity insertWonOpp(String type, Decimal arr, Decimal tcv) {
        Account a = new Account(Name = 'Verification Co');
        insert a;
        Opportunity o = new Opportunity(Name = 'Verification Deal', StageName = 'Closed Won', CloseDate = Date.today(),
            AccountId = a.Id, Type = type, Annual_Recurring_Revenue__c = arr, Total_Contract_Value__c = tcv);
        if (FeatureManagement.checkPermission('Bypass_Validations')) {
            insert o;
        } else {
            o.StageName = '4 - Proposal';
            insert o;
            o.StageName = 'Closed Won';
            update o;
        }
        return [SELECT Id, Annual_Recurring_Revenue__c, Total_Contract_Value__c, IsWon FROM Opportunity WHERE Id = :o.Id];
    }

    // ===================================================================== the comparison

    @isTest
    static void compare_upsellUsesIncrementalArr() {
        // Oppenheimer as an upsell: the Opportunity's ARR is the increment.
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Incremental_ARR__c = 1138831.58,
            Annual_Recurring_Revenue__c = 1392615.58, Total_Contract_Value__c = 901575, Seats_Added__c = 230);
        r.Opportunity__r = opp('{"Name":"IBD","Type":"Upsell","Annual_Recurring_Revenue__c":973450,'
            + '"Total_Contract_Value__c":901575,"Seat_Licenses__c":230,"Deal_Products_Incremental_ARR__c":0}');
        List<String> notes = new List<String>();
        List<OrderFormVerification.Discrepancy> out = OrderFormVerification.compare(r, notes);
        System.assertEquals(1, out.size(), JSON.serialize(out));
        System.assertEquals('ARR Mismatch', out[0].kind);
        System.assertEquals('High', out[0].severity);
        System.assertEquals('Incremental_ARR__c', out[0].field);
        System.assertEquals(165381.58, out[0].difference);
        System.assert(out[0].message.contains('incremental ARR is $1,138,831.58; the Opportunity ARR is $973,450 (+$165,381.58)'),
            out[0].message);
        System.assertEquals(3, notes.size(), notes);   // ARR, TCV, seats
    }

    @isTest
    static void compare_newBusinessMatchesAndDealProductsAreASecondReading() {
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Annual_Recurring_Revenue__c = 100000.4,
            Total_Contract_Value__c = 100000, Seat_Licenses__c = 20);
        r.Opportunity__r = opp('{"Name":"NB","Type":"New Business","Annual_Recurring_Revenue__c":100000,'
            + '"Total_Contract_Value__c":100000,"Seat_Licenses__c":20,"Deal_Products_ARR__c":90000}');
        List<String> notes = new List<String>();
        List<OrderFormVerification.Discrepancy> out = OrderFormVerification.compare(r, notes);
        System.assertEquals(1, out.size(), JSON.serialize(out));
        System.assertEquals('Deal Products ARR', out[0].comparedWith);
        System.assert(notes[0].endsWith('- match.'), notes);
    }

    @isTest
    static void compare_pilotSkipsArr_seatsAndLinesAreMedium() {
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Annual_Recurring_Revenue__c = null,
            Total_Contract_Value__c = 500, Seat_Licenses__c = 3, Lines_Mismatch__c = true,
            Lines_Recurring_Annual__c = 600);
        r.Opportunity__r = opp('{"Name":"P","Type":"Pilot","Annual_Recurring_Revenue__c":0,'
            + '"Total_Contract_Value__c":500,"Seat_Licenses__c":5}');
        List<OrderFormVerification.Discrepancy> out = OrderFormVerification.compare(r, new List<String>());
        Set<String> kinds = new Set<String>();
        for (OrderFormVerification.Discrepancy d : out) {
            kinds.add(d.kind);
            System.assertEquals('Medium', d.severity);
        }
        System.assertEquals(new Set<String>{ 'Seats Mismatch', 'Lines Mismatch' }, kinds);
    }

    @isTest
    static void compare_missingArrOnThePaper() {
        Order_Form_Extraction__c r = new Order_Form_Extraction__c();
        r.Opportunity__r = opp('{"Name":"X","Type":"New Business","Annual_Recurring_Revenue__c":5000}');
        List<OrderFormVerification.Discrepancy> out = OrderFormVerification.compare(r, new List<String>());
        System.assertEquals(1, out.size());
        System.assert(out[0].message.contains('gives no ARR'), out[0].message);
    }

    @isTest
    static void fmt_money() {
        System.assertEquals('$1,138,831.58', OrderFormVerification.fmt(1138831.58));
        System.assertEquals('$973,450', OrderFormVerification.fmt(973450));
        System.assertEquals('-$1,782', OrderFormVerification.fmt(-1782));
        System.assertEquals('$0.05', OrderFormVerification.fmt(0.05));
        System.assertEquals('none', OrderFormVerification.fmt(null));
    }

    // ===================================================================== alerts and status

    @isTest
    static void alerts_createdOnce_resolvedWhenTheValuesAgree() {
        reviewerOff();
        OrderFormVerification.strict = true;
        Opportunity o = insertWonOpp('New Business', 100000, 100000);
        // Org automation may own these Opportunity fields: compare against what was saved.
        String expectKind = o.Annual_Recurring_Revenue__c != null ? 'ARR Mismatch'
            : (o.Total_Contract_Value__c != null ? 'TCV Mismatch' : null);
        Decimal arr = o.Annual_Recurring_Revenue__c == null ? 100000 : o.Annual_Recurring_Revenue__c;
        Decimal tcv = o.Total_Contract_Value__c == null ? 100000 : o.Total_Contract_Value__c;

        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(),
            Annual_Recurring_Revenue__c = arr + 50000, Total_Contract_Value__c = tcv + 50000);
        insert r;   // the trigger checks it

        List<Order_Form_Alert__c> alerts = [SELECT Kind__c, Status__c, Severity__c, Message__c, Key__c, Record_Link__c
                                            FROM Order_Form_Alert__c WHERE Opportunity__c = :o.Id];
        Order_Form_Extraction__c saved = [SELECT Verification_Status__c, Reconciliation_Status__c, Verification_Notes__c,
                                          Reconciliation_Notes__c FROM Order_Form_Extraction__c WHERE Id = :r.Id];
        if (expectKind == null) {
            System.assertEquals(0, alerts.size(), alerts);
            return;
        }
        System.assert(!alerts.isEmpty(), saved.Reconciliation_Notes__c);
        Boolean found = false;
        for (Order_Form_Alert__c a : alerts) {
            if (a.Kind__c == expectKind) found = true;
            System.assertEquals('New', a.Status__c);
            System.assert(a.Record_Link__c.endsWith(r.Id), a.Record_Link__c);
        }
        System.assert(found, alerts);
        System.assertEquals('Needs Review', saved.Verification_Status__c);
        System.assertEquals('Differs', saved.Reconciliation_Status__c);

        // Checked again with the same values: no second alert.
        OrderFormVerification.refresh(new Set<Id>{ r.Id });
        System.assertEquals(alerts.size(), [SELECT COUNT() FROM Order_Form_Alert__c WHERE Opportunity__c = :o.Id]);

        // The paper now agrees: the alerts are resolved and the deal is verified.
        update new Order_Form_Extraction__c(Id = r.Id, Annual_Recurring_Revenue__c = arr, Total_Contract_Value__c = tcv);
        for (Order_Form_Alert__c a : [SELECT Status__c, Resolved_At__c FROM Order_Form_Alert__c WHERE Opportunity__c = :o.Id]) {
            System.assertEquals('Resolved', a.Status__c);
            System.assertNotEquals(null, a.Resolved_At__c);
        }
        saved = [SELECT Verification_Status__c, Reconciliation_Status__c FROM Order_Form_Extraction__c WHERE Id = :r.Id];
        System.assertEquals('Verified', saved.Verification_Status__c);
        System.assertEquals('Matches', saved.Reconciliation_Status__c);
    }

    @isTest
    static void failedRead_isAnAlert_andUnverified() {
        reviewerOff();
        OrderFormVerification.strict = true;
        Opportunity o = insertWonOpp('New Business', null, null);
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'Parse Failed', Extracted_At__c = System.now(),
            Error_Message__c = 'The reply was cut off at the 16000-token output limit.\nmore');
        insert r;
        Order_Form_Alert__c a = [SELECT Kind__c, Severity__c, Message__c FROM Order_Form_Alert__c WHERE Opportunity__c = :o.Id];
        System.assertEquals('Extraction Failed', a.Kind__c);
        System.assertEquals('High', a.Severity__c);
        System.assert(a.Message__c.contains('cut off'), a.Message__c);
        System.assertEquals('Unverified', [SELECT Verification_Status__c FROM Order_Form_Extraction__c WHERE Id = :r.Id]
            .Verification_Status__c);
    }

    @isTest
    static void reviewerOn_noReviewIsUnverified_aClearReviewVerifies() {
        OrderFormReviewer.settingsOverride = new Order_Form_Review_Setting__mdt(Mode__c = 'Shadow');
        OrderFormVerification.strict = true;
        Opportunity o = insertWonOpp('New Business', null, null);
        // The paper agrees with whatever the Opportunity holds (org automation may set it).
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(),
            Annual_Recurring_Revenue__c = o.Annual_Recurring_Revenue__c == null ? 1000 : o.Annual_Recurring_Revenue__c,
            Total_Contract_Value__c = o.Total_Contract_Value__c);
        insert r;
        System.assertEquals('Unverified', [SELECT Verification_Status__c FROM Order_Form_Extraction__c WHERE Id = :r.Id]
            .Verification_Status__c);
        Order_Form_Review__c rv = new Order_Form_Review__c(Extraction__c = r.Id, Status__c = 'Findings', Is_Current__c = true);
        insert rv;
        insert new Order_Form_Review_Finding__c(Review__c = rv.Id, Extraction__c = r.Id, Severity__c = 'High',
            Origin__c = 'Model', Status__c = 'Open', Field__c = 'Annual_Recurring_Revenue',
            Correction_Action__c = 'Set Value', Proposed_Value__c = '1,500');
        OrderFormVerification.refresh(new Set<Id>{ r.Id });
        Order_Form_Extraction__c saved = [SELECT Verification_Status__c, Verification_Notes__c FROM Order_Form_Extraction__c
                                          WHERE Id = :r.Id];
        System.assertEquals('Needs Review', saved.Verification_Status__c);
        System.assert(saved.Verification_Notes__c.contains('1 open high-severity'), saved.Verification_Notes__c);
    }

    // ===================================================================== decisions and overrides

    @isTest
    static void accept_writesTheValue_andARereadKeepsIt() {
        reviewerOff();
        OrderFormVerification.strict = true;
        Opportunity o = insertWonOpp('New Business', null, null);
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Annual_Recurring_Revenue__c = 1000);
        insert r;
        Order_Form_Review__c rv = new Order_Form_Review__c(Extraction__c = r.Id, Status__c = 'Findings', Is_Current__c = true);
        insert rv;
        Order_Form_Review_Finding__c f = new Order_Form_Review_Finding__c(Review__c = rv.Id, Extraction__c = r.Id,
            Severity__c = 'High', Origin__c = 'Model', Status__c = 'Open', Field__c = 'Annual_Recurring_Revenue',
            Correction_Action__c = 'Set Value', Proposed_Value__c = '$1,500');
        Order_Form_Review_Finding__c line = new Order_Form_Review_Finding__c(Review__c = rv.Id, Extraction__c = r.Id,
            Severity__c = 'Medium', Origin__c = 'Model', Status__c = 'Open', Product_Ref__c = '1',
            Correction_Action__c = 'Set Value', Proposed_Value__c = '10');
        insert new List<Order_Form_Review_Finding__c>{ f, line };

        OrderFormFindingActions.Screen s = OrderFormFindingActions.load(r.Id);
        System.assertEquals(2, s.findings.size());

        s = OrderFormFindingActions.accept(f.Id, null, 'Checked the order form');
        Order_Form_Extraction__c saved = [SELECT Annual_Recurring_Revenue__c, Human_Overrides__c FROM Order_Form_Extraction__c
                                          WHERE Id = :r.Id];
        System.assertEquals(1500, saved.Annual_Recurring_Revenue__c);
        Map<String, OrderFormOverrides.Entry> entries = OrderFormOverrides.parse(saved.Human_Overrides__c);
        System.assertEquals(1000, Decimal.valueOf(entries.get('Annual_Recurring_Revenue__c').was));
        Order_Form_Review_Finding__c decided = [SELECT Status__c, Applied__c, Decided_By__c, Disposition_Note__c
                                                FROM Order_Form_Review_Finding__c WHERE Id = :f.Id];
        System.assertEquals('Accepted', decided.Status__c);
        System.assertEquals(true, decided.Applied__c);
        System.assertEquals(UserInfo.getUserId(), decided.Decided_By__c);
        System.assertEquals(1, s.decided);

        // A re-read in place writes the model's value again: the correction stays.
        update new Order_Form_Extraction__c(Id = r.Id, Annual_Recurring_Revenue__c = 1000);
        System.assertEquals(1500, [SELECT Annual_Recurring_Revenue__c FROM Order_Form_Extraction__c WHERE Id = :r.Id]
            .Annual_Recurring_Revenue__c);
        // A new version of the deal takes it too.
        Order_Form_Extraction__c next = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = false,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Annual_Recurring_Revenue__c = 1000);
        insert next;
        System.assertEquals(1500, [SELECT Annual_Recurring_Revenue__c FROM Order_Form_Extraction__c WHERE Id = :next.Id]
            .Annual_Recurring_Revenue__c);

        // A product-line finding is accepted without writing anything.
        OrderFormFindingActions.accept(line.Id, null, null);
        System.assertEquals(false, [SELECT Applied__c FROM Order_Form_Review_Finding__c WHERE Id = :line.Id].Applied__c);
    }

    @isTest
    static void dismiss_needsAReason_badValuesAreRefused() {
        reviewerOff();
        Opportunity o = insertWonOpp('New Business', null, null);
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now());
        insert r;
        Order_Form_Review__c rv = new Order_Form_Review__c(Extraction__c = r.Id, Status__c = 'Findings', Is_Current__c = true);
        insert rv;
        Order_Form_Review_Finding__c f = new Order_Form_Review_Finding__c(Review__c = rv.Id, Extraction__c = r.Id,
            Severity__c = 'High', Origin__c = 'Model', Status__c = 'Open', Field__c = 'Type',
            Correction_Action__c = 'Set Value', Proposed_Value__c = 'Not a type');
        insert f;
        Boolean refused = false;
        try {
            OrderFormFindingActions.dismiss(f.Id, ' ');
        } catch (AuraHandledException e) {
            refused = true;
        }
        System.assert(refused, 'a dismissal needs a reason');
        refused = false;
        try {
            OrderFormFindingActions.accept(f.Id, null, null);
        } catch (AuraHandledException e) {
            refused = e.getMessage().contains('is not a value of');
        }
        System.assert(refused, 'a value outside the picklist is refused');
        OrderFormFindingActions.accept(f.Id, 'pilot', null);
        System.assertEquals('Pilot', [SELECT Type__c FROM Order_Form_Extraction__c WHERE Id = :r.Id].Type__c);
        OrderFormFindingActions.dismiss(f.Id, 'Changed my mind');
        System.assertEquals('Dismissed', [SELECT Status__c FROM Order_Form_Review_Finding__c WHERE Id = :f.Id].Status__c);
    }

    @isTest
    static void typed_values() {
        Schema.DescribeFieldResult money = OrderFormOverrides.describe('Annual_Recurring_Revenue__c');
        System.assertEquals(1138831.58, OrderFormOverrides.typed(money, '$1,138,831.58'));
        System.assertEquals(null, OrderFormOverrides.typed(money, ' '));
        System.assertEquals(Date.newInstance(2027, 9, 28),
            OrderFormOverrides.typed(OrderFormOverrides.describe('Contract_End_Date__c'), '2027-09-28'));
        System.assertEquals(true, OrderFormOverrides.typed(OrderFormOverrides.describe('Is_Amendment__c'), 'Yes'));
        Boolean refused = false;
        try {
            OrderFormOverrides.typed(money, 'about a million');
        } catch (OrderFormOverrides.OverrideException e) {
            refused = true;
        }
        System.assert(refused);
    }

    @isTest
    static void muteAndRereview() {
        reviewerOff();
        Opportunity o = insertWonOpp('New Business', null, null);
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'API Failed', Extracted_At__c = System.now());
        insert r;
        Order_Form_Alert__c a = [SELECT Id FROM Order_Form_Alert__c WHERE Opportunity__c = :o.Id];
        OrderFormFindingActions.Screen s = OrderFormFindingActions.muteAlert(a.Id, r.Id);
        System.assertEquals('Muted', [SELECT Status__c FROM Order_Form_Alert__c WHERE Id = :a.Id].Status__c);
        System.assertEquals(0, s.alerts.size(), 'a muted alert leaves the screen');
        // Re-checking keeps it muted.
        OrderFormVerification.refresh(new Set<Id>{ r.Id });
        System.assertEquals('Muted', [SELECT Status__c FROM Order_Form_Alert__c WHERE Id = :a.Id].Status__c);
        Boolean refused = false;
        try {
            OrderFormFindingActions.rereview(r.Id);
        } catch (AuraHandledException e) {
            refused = e.getMessage().contains('reviewer is off');
        }
        System.assert(refused, 'Re-review says so when the reviewer is off');
    }

    // ===================================================================== schedules

    @isTest
    static void hourlyAndDigest() {
        reviewerOff();
        Opportunity o = insertWonOpp('New Business', null, null);
        Order_Form_Extraction__c r = new Order_Form_Extraction__c(Opportunity__c = o.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now());
        insert r;
        update new Order_Form_Extraction__c(Id = r.Id, Verification_Checked_At__c = null);
        Test.startTest();
        Object message = new OrderFormScheduledWork().call('hourly', null);
        Test.stopTest();
        System.assertEquals('Started: verification.', message);
        System.assertNotEquals(null, [SELECT Verification_Checked_At__c FROM Order_Form_Extraction__c WHERE Id = :r.Id]
            .Verification_Checked_At__c);

        new OrderFormJobsScheduler('digest').execute(null);
        new OrderFormJobsScheduler('digest').execute(null);
        Order_Form_Alert__c digest = [SELECT Kind__c, Status__c, Message__c FROM Order_Form_Alert__c
                                      WHERE Kind__c = 'Daily Digest'];
        System.assertEquals('New', digest.Status__c);
        System.assert(digest.Message__c.contains('Current extractions:'), digest.Message__c);
    }

    @isTest
    static void fullBatchAndUnknownAction() {
        reviewerOff();
        Test.startTest();
        Database.executeBatch(new OrderFormVerificationBatch(false), 200);
        Test.stopTest();
        Boolean refused = false;
        try {
            new OrderFormScheduledWork().call('nope', null);
        } catch (IllegalArgumentException e) {
            refused = true;
        }
        System.assert(refused);
    }
}
