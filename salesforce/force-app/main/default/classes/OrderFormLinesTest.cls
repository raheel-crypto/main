@isTest
private class OrderFormLinesTest {

    // Closed Won opportunities are inserted directly: grant the Bypass_Validations
    // custom permission in its own transaction (as the other order form tests do).
    @testSetup
    static void grantValidationBypass() {
        List<CustomPermission> perms = [
            SELECT Id FROM CustomPermission WHERE DeveloperName = 'Bypass_Validations' LIMIT 1
        ];
        if (perms.isEmpty()) return;
        PermissionSet ps = new PermissionSet(Name = 'Lines_Test_Bypass', Label = 'Lines Test Bypass');
        insert ps;
        insert new SetupEntityAccess(ParentId = ps.Id, SetupEntityId = perms[0].Id);
        insert new PermissionSetAssignment(AssigneeId = UserInfo.getUserId(), PermissionSetId = ps.Id);
    }

    private static Map<String, Object> line(String product, String label, Object quantity, Object unitPrice,
                                            Object amount, String basis) {
        return new Map<String, Object>{ 'product' => product, 'label' => label, 'quantity' => quantity,
            'unit_price' => unitPrice, 'amount' => amount, 'basis' => basis };
    }

    // RKS: "Rogo Meeting Assistant Fee" was read as "Other". It is Arvo (Rogo Notes),
    // on a fresh read and on lines already stored that way (re-align, no re-read).
    @isTest
    static void meetingAssistantIsArvo() {
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 3, null, 16500, 'Annual'),
            line('Other', 'Rogo Meeting Assistant Fee', 3, 500, 1500, 'Annual'),
            line(null, 'Rogo Notes', 2, null, 1000, 'Annual'),
            line('Other', 'Market data', null, null, 2400, 'Annual')
        }, 12);
        System.assertEquals('Rogo Seats', lines[0].product);
        System.assertEquals('Arvo Seats', lines[1].product, 'the line\'s own name beats "Other"');
        System.assertEquals(1500, lines[1].annualAmount);
        System.assertEquals('Arvo Seats', lines[2].product);
        System.assertEquals('Other', lines[3].product, 'a real catch-all stays Other');
        System.assertEquals(5, OrderFormLines.quantityOf(lines, 'Arvo Seats'));

        // Stored before the fix: product "Other". Alignment re-files it.
        OrderFormLines.Line stored = lines[1];
        stored.product = 'Other';
        List<String> notes = OrderFormLines.alignWith(new List<OrderFormLines.Line>{ lines[0], stored },
            new Order_Form_Extraction__c(Type__c = 'New Business', Seat_Licenses__c = 3, License_Fees__c = 16500,
                Value_Basis__c = 'Annual'), 12);
        System.assertEquals('Arvo Seats', stored.product);
        System.assert(String.join(notes, ' ').contains('meeting assistant'), String.join(notes, ' '));
    }

    @isTest
    static void productsAndAnnualAmounts() {
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            line('Platform Fee', null, 25, null, 69000, 'per year'),
            line(null, 'Credit Commitment', 2300000, null, 46000, 'Annual'),
            line('Hosting Fee', null, null, null, 1000, 'per quarter'),
            line(null, 'CRM Integration Cost', null, null, 4000, 'one-time'),
            line('Rogo Notes', null, 5, 100, null, 'per license per month'),
            line(null, 'Complimentary Credits', 50000, null, null, null),
            line('Other', 'Market data', null, null, 24000, 'for the Subscription Period'),
            'not a line'
        }, 24);

        System.assertEquals(7, lines.size(), 'Anything that is not a line is skipped');
        System.assertEquals('Rogo Seats', lines[0].product);
        System.assertEquals(69000, lines[0].annualAmount);
        System.assertEquals('Paid Credits', lines[1].product);
        System.assertEquals('Hosting', lines[2].product);
        System.assertEquals(4000, lines[2].annualAmount, 'per quarter x 4');
        System.assertEquals('Professional Services', lines[3].product);
        System.assertEquals(false, lines[3].recurring);
        System.assertEquals(null, lines[3].annualAmount);
        System.assertEquals('Arvo Seats', lines[4].product);
        System.assertEquals(6000, lines[4].annualAmount, '100 x 5 x 12');
        System.assertEquals('Free Credits', lines[5].product);
        System.assertEquals(null, lines[5].annualAmount, 'No price of their own');
        System.assertEquals('Other', lines[6].product);
        System.assertEquals(12000, lines[6].annualAmount, '24,000 for the 24-month term x 12/24');

        System.assertEquals(69000 + 46000 + 4000 + 6000 + 12000, OrderFormLines.recurringAnnual(lines));
        System.assertEquals(6000 + 12000, OrderFormLines.annualFor(lines, OrderFormLines.OTHER_RECURRING));
        System.assertEquals(5, OrderFormLines.seatsAt(lines, 100));
        System.assertEquals(0, OrderFormLines.parse(null, 12).size());
        System.assertEquals(0, OrderFormLines.fromJson('not json').size());
        System.assertEquals(null, OrderFormLines.toJson(new List<OrderFormLines.Line>()));
    }

    private static Order_Form_Extraction__c split(Decimal seats, Decimal seatFee, Decimal commitFee, Decimal credits,
                                                  String period, Decimal freeCredits) {
        return new Order_Form_Extraction__c(Type__c = 'New Business', Value_Basis__c = 'Annual', Seat_Licenses__c = seats,
            License_Fees__c = seatFee, Credit_Commit_Fee__c = commitFee, Credits_Purchased__c = credits,
            Credits_Period__c = period, Free_Credits__c = freeCredits);
    }

    @isTest
    static void linesFollowTheSeatFeeAndCreditSplit() {
        // Peel Hunt read as one seats line holding seats + credits.
        List<OrderFormLines.Line> bundled = OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 25, null, 115000, 'Annual') }, 12);
        List<String> notes = OrderFormLines.alignWith(bundled, split(25, 69000, 46000, 2300000, 'contract', null), 12);
        System.assertEquals(2, bundled.size());
        System.assertEquals(69000, bundled[0].amount, 'The seat fee');
        System.assertEquals('Paid Credits', bundled[1].product);
        System.assertEquals(2300000, bundled[1].quantity);
        System.assertEquals(46000, bundled[1].annualAmount, 'The credit commitment');
        System.assertEquals(115000, OrderFormLines.recurringAnnual(bundled));
        System.assertEquals(2, notes.size());

        // Credits that come with the seats: no price of their own; free credits added.
        List<OrderFormLines.Line> included = OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 30, null, 90000, 'Annual'),
            line('Paid Credits', 'Credit Allocation', 3000000, null, null, null) }, 12);
        OrderFormLines.alignWith(included, split(30, 90000, null, 3000000, 'year', 100000), 12);
        System.assertEquals('Included Credits', included[1].product);
        System.assertEquals(null, included[1].annualAmount);
        System.assertEquals('Free Credits', included[2].product);
        System.assertEquals(100000, included[2].quantity);
        System.assertEquals(90000, OrderFormLines.recurringAnnual(included));

        // Nothing listed: seats and credits come from the extraction's fields.
        List<OrderFormLines.Line> none = new List<OrderFormLines.Line>();
        OrderFormLines.alignWith(none, split(25, 69000, 46000, 2300000, 'contract', null), 12);
        System.assertEquals(2, none.size());
        System.assertEquals(115000, OrderFormLines.recurringAnnual(none));

        // An Arvo-only paper: its seats are the Arvo line, no Rogo seats are added.
        List<OrderFormLines.Line> arvo = OrderFormLines.parse(new List<Object>{
            line('Arvo Seats', 'Licenses', 20, 100, null, 'Monthly') }, 12);
        OrderFormLines.alignWith(arvo, split(20, null, null, null, null, null), 12);
        System.assertEquals(1, arvo.size());
    }

    @isTest
    static void realignFixesLinesReadBeforeTheSplit() {
        // Lines backfilled before the alignment: one seats line holding seats + credits.
        Opportunity opp = new Opportunity(Name = 'Realign', StageName = '4 - Proposal', CloseDate = Date.today());
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Type__c = 'New Business', Value_Basis__c = 'Annual', Seat_Licenses__c = 25, License_Fees__c = 69000,
            Credit_Commit_Fee__c = 46000, Credits_Purchased__c = 2300000, Credits_Period__c = 'contract',
            Annual_Recurring_Revenue__c = 115000, Contract_Length_Months__c = 12, Lines_Read_At__c = System.now(),
            Line_Items__c = OrderFormLines.toJson(OrderFormLines.parse(new List<Object>{
                line('Rogo Seats', 'Platform Fee', 25, null, 115000, 'Annual') }, 12)));
        insert row;
        System.assertEquals(1, [SELECT COUNT() FROM Order_Form_Line__c WHERE Extraction__c = :row.Id]);

        List<Order_Form_Extraction__c> changes = OrderFormExtractionJob.realignLines(new Set<Id>{ row.Id });
        System.assertEquals(1, changes.size());
        update changes;

        Order_Form_Extraction__c after = [SELECT Lines_Recurring_Annual__c, Lines_Mismatch__c, Lines_Read_At__c
                                          FROM Order_Form_Extraction__c WHERE Id = :row.Id];
        System.assertEquals(115000, after.Lines_Recurring_Annual__c);
        System.assertEquals(false, after.Lines_Mismatch__c);
        List<Order_Form_Line__c> lines = [SELECT Product__c, Amount__c FROM Order_Form_Line__c
                                          WHERE Extraction__c = :row.Id ORDER BY Line_Number__c];
        System.assertEquals(2, lines.size(), 'Replaced with the split, not added to');
        System.assertEquals(69000, lines[0].Amount__c);
        System.assertEquals('Paid Credits', lines[1].Product__c);
        System.assertEquals(0, OrderFormExtractionJob.realignLines(new Set<Id>{ row.Id }).size(), 'Nothing left to change');
    }

    @isTest
    static void triggerKeepsLineRecordsInStep() {
        Opportunity opp = new Opportunity(Name = 'Lines Sync', StageName = '4 - Proposal', CloseDate = Date.today());
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Line_Items__c = OrderFormLines.toJson(OrderFormLines.parse(new List<Object>{
                line('Rogo Seats', 'Platform Fee', 10, null, 50000, 'Annual'),
                line('Arvo Seats', 'Arvo', 20, 100, null, 'Monthly') }, 12)));
        insert row;

        List<Order_Form_Line__c> created = [
            SELECT Product__c, Quantity__c, Annual_Amount__c, Recurring__c, Line_Number__c
            FROM Order_Form_Line__c WHERE Extraction__c = :row.Id ORDER BY Line_Number__c
        ];
        System.assertEquals(2, created.size());
        System.assertEquals('Arvo Seats', created[1].Product__c);
        System.assertEquals(24000, created[1].Annual_Amount__c);

        row.Line_Items__c = OrderFormLines.toJson(OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 12, null, 60000, 'Annual') }, 12));
        update row;
        System.assertEquals(1, [SELECT COUNT() FROM Order_Form_Line__c WHERE Extraction__c = :row.Id], 'Replaced, not added');

        row.Extraction_Status__c = 'Incomplete';   // a change that leaves the lines alone
        update row;
        System.assertEquals(1, [SELECT COUNT() FROM Order_Form_Line__c WHERE Extraction__c = :row.Id]);

        row.Line_Items__c = null;
        update row;
        System.assertEquals(0, [SELECT COUNT() FROM Order_Form_Line__c WHERE Extraction__c = :row.Id]);
    }

    // TD: "Complimentary Credits included for Contract Year 1 only" was read as Included
    // Credits. A credits line whose own name leads with complimentary is free credits - on
    // a fresh read and on lines already stored; one that only mentions free credits is not.
    @isTest
    static void complimentaryCreditsAreFreeCredits() {
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            line('Included Credits', 'Complimentary Credits included for Contract Year 1', 21960000, null, null, null),
            line('Included Credits', 'Credit Allocation (incl. any free credits)', 1500000, null, null, null) }, 12);
        System.assertEquals('Free Credits', lines[0].product);
        System.assertEquals('Included Credits', lines[1].product, 'Mentions free credits; is the allocation itself');

        // Stored that way before the rule: re-aligning re-files it.
        lines[0].product = 'Included Credits';
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Type__c = 'New Business', License_Fees__c = 50000,
            Credits_Purchased__c = 1500000, Free_Credits__c = 21960000);
        List<String> notes = OrderFormLines.alignWith(lines, row, 12);
        System.assertEquals(2, lines.size(), 'Nothing added: the free credits line is there');
        System.assertEquals('Free Credits', lines[0].product);
        System.assertEquals('Included Credits', lines[1].product);
        System.assert(String.join(notes, ' ').contains('complimentary credits'), notes);
    }

    private static Map<String, Object> dated(Map<String, Object> l, String startDate, String endDate, String quote) {
        l.put('start_date', startDate);
        l.put('end_date', endDate);
        l.put('quote', quote);
        return l;
    }

    // TD's two-year order form: 873 users for contract year 1, 64 more charged for nine
    // of its twelve months, every user repriced for contract year 2, hosting throughout.
    // Each line carries the period it covers - the paper's own dates, else the contract
    // year its wording names, else the contract term.
    @isTest
    static void linesCarryThePeriodTheyCover() {
        Date termStart = Date.newInstance(2026, 12, 30);
        Date termEnd = Date.newInstance(2028, 12, 29);
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            dated(line('Rogo Seats', 'Platform Fee (Analysts)', 873, 1100, 960300, 'Annual'), null, null,
                '873 users x $1,100 per user per year = $960,300.00, 12 months Contract Year 1'),
            dated(line('Rogo Seats', 'Platform Fee (UK/Europe and APAC team)', 64, 1100, 52800, 'Annual'),
                '2027-04-01', '2027-12-29', '64 users x $1,100 per user per year x (9/12) months = $52,800.00'),
            dated(line('Rogo Seats', 'Platform Fee (All paid Authorized Users) Contract Year 2', 1429, 1144, 1634776, 'Annual'),
                '', 'TBD', '1,429 users x $1,144 per user per year = $1,634,776.00'),
            dated(line('Hosting', 'Hosting Fee', 1, null, 100000, 'Annual'), null, null,
                'Hosting Fee: USD $100,000.00 per Contract Year for a single-tenant deployment'),
            dated(line('Professional Services', 'Implementation', null, null, 25000, 'One-time'), null, null,
                'One-time implementation fee'),
            dated(line('Free Credits', 'Complimentary Credits', 21960000, null, null, null), '2026-12-30', null,
                'complimentary Credits from December 30, 2026'),
            dated(line('Rogo Seats', 'Platform Fee', 5, null, 5000, 'Annual'), '2028-01-01', '2027-01-01', null)
        }, 24);
        System.assertEquals('2027-04-01', lines[1].startDate);
        System.assertEquals('2027-12-29', lines[1].endDate);
        System.assertEquals(null, lines[2].startDate, 'An empty date is no date');
        System.assertEquals(null, lines[2].endDate, 'Not a date: ignored');
        System.assertEquals(null, lines[6].startDate, 'A start after its end is not kept');
        System.assertEquals(null, lines[6].endDate);

        OrderFormLines.Span yearOne = OrderFormLines.spanOf(lines[0], termStart, termEnd);
        System.assertEquals(termStart, yearOne.startDate);
        System.assertEquals(Date.newInstance(2027, 12, 29), yearOne.endDate);
        System.assertEquals(OrderFormLines.FROM_YEAR, yearOne.source, 'From the contract year the quote names');

        OrderFormLines.Span ramp = OrderFormLines.spanOf(lines[1], termStart, termEnd);
        System.assertEquals(Date.newInstance(2027, 4, 1), ramp.startDate);
        System.assertEquals(Date.newInstance(2027, 12, 29), ramp.endDate);
        System.assertEquals(OrderFormLines.FROM_PAPER, ramp.source);

        OrderFormLines.Span yearTwo = OrderFormLines.spanOf(lines[2], termStart, termEnd);
        System.assertEquals(Date.newInstance(2027, 12, 30), yearTwo.startDate);
        System.assertEquals(termEnd, yearTwo.endDate);
        System.assertEquals(OrderFormLines.FROM_YEAR, yearTwo.source);

        OrderFormLines.Span hosting = OrderFormLines.spanOf(lines[3], termStart, termEnd);
        System.assertEquals(termStart, hosting.startDate, '"per Contract Year" names no year: the whole term');
        System.assertEquals(termEnd, hosting.endDate);
        System.assertEquals(OrderFormLines.FROM_TERM, hosting.source);

        OrderFormLines.Span once = OrderFormLines.spanOf(lines[4], termStart, termEnd);
        System.assertEquals(null, once.startDate, 'A one-time fee has no period unless the paper gives one');
        System.assertEquals(null, once.source);

        OrderFormLines.Span openEnded = OrderFormLines.spanOf(lines[5], termStart, termEnd);
        System.assertEquals(termStart, openEnded.startDate);
        System.assertEquals(termEnd, openEnded.endDate, 'The side the paper leaves open is the contract\'s');
        System.assertEquals(OrderFormLines.FROM_PAPER, openEnded.source);

        // An amendment part-way through a contract year cannot place "Contract Year 2".
        OrderFormLines.Span midYear = OrderFormLines.spanOf(lines[2], Date.newInstance(2027, 3, 15), termEnd);
        System.assertEquals(null, midYear.startDate);
        System.assertEquals(null, midYear.source);

        // No contract dates on the extraction: no dates on the line.
        System.assertEquals(null, OrderFormLines.spanOf(lines[3], null, null).source);

        // The dates survive being stored; lines stored before they existed still load.
        List<OrderFormLines.Line> stored = OrderFormLines.fromJson(OrderFormLines.toJson(lines));
        System.assertEquals(7, stored.size());
        System.assertEquals('2027-04-01', stored[1].startDate);
        List<OrderFormLines.Line> older = OrderFormLines.fromJson('[{"unitPrice":null,"recurring":true,"quote":"Platform Fee",'
            + '"quantity":10,"product":"Rogo Seats","period":null,"note":null,"lineNo":1,"label":"Platform Fee",'
            + '"creditsPerSeat":null,"change":null,"basis":"Annual","annualAmount":50000.00,"amount":50000}]');
        System.assertEquals(1, older.size());
        System.assertEquals(null, older[0].startDate);
        System.assertEquals(OrderFormLines.FROM_TERM, OrderFormLines.spanOf(older[0], termStart, termEnd).source);

        // "per year 2 users" and a calendar year are not a contract year; two years named is none.
        OrderFormLines.Line worded = new OrderFormLines.Line();
        worded.quote = '$7,500 per user per year 2 users';
        System.assertEquals(null, OrderFormLines.contractYear(worded));
        worded.quote = 'Platform Fee for Year 2027';
        System.assertEquals(null, OrderFormLines.contractYear(worded));
        worded.quote = 'Year 1: $81,000; Year 2: $89,000';
        System.assertEquals(null, OrderFormLines.contractYear(worded));
        worded.quote = 'fees for the second contract year';
        System.assertEquals(2, OrderFormLines.contractYear(worded));
    }

    @isTest
    static void lineRecordsCarryDatesAndFollowTheContract() {
        Opportunity opp = new Opportunity(Name = 'Lines Dates', StageName = '4 - Proposal', CloseDate = Date.today());
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Contract_Start_Date__c = Date.newInstance(2026, 12, 30), Contract_End_Date__c = Date.newInstance(2028, 12, 29),
            Line_Items__c = OrderFormLines.toJson(OrderFormLines.parse(new List<Object>{
                line('Rogo Seats', 'Platform Fee Contract Year 2', 1429, 1144, 1634776, 'Annual'),
                dated(line('Rogo Seats', 'Platform Fee (UK team)', 64, 1100, 52800, 'Annual'), '2027-04-01', '2027-12-29',
                    '64 users x $1,100 per user per year x (9/12) months = $52,800.00'),
                line('Hosting', 'Hosting Fee', 1, null, 100000, 'Annual') }, 24)));
        insert row;

        List<Order_Form_Line__c> recs = [
            SELECT Start_Date__c, End_Date__c, Dates_From__c FROM Order_Form_Line__c
            WHERE Extraction__c = :row.Id ORDER BY Line_Number__c
        ];
        System.assertEquals(3, recs.size());
        System.assertEquals(Date.newInstance(2027, 12, 30), recs[0].Start_Date__c);
        System.assertEquals(Date.newInstance(2028, 12, 29), recs[0].End_Date__c);
        System.assertEquals('Contract year', recs[0].Dates_From__c);
        System.assertEquals(Date.newInstance(2027, 4, 1), recs[1].Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 12, 29), recs[1].End_Date__c);
        System.assertEquals('Order form', recs[1].Dates_From__c);
        System.assertEquals(Date.newInstance(2026, 12, 30), recs[2].Start_Date__c);
        System.assertEquals(Date.newInstance(2028, 12, 29), recs[2].End_Date__c);
        System.assertEquals('Contract term', recs[2].Dates_From__c);

        // The contract end is corrected: lines on the term follow it, the paper's dates stay.
        row.Contract_End_Date__c = Date.newInstance(2029, 12, 29);
        update row;
        recs = [
            SELECT Start_Date__c, End_Date__c, Dates_From__c FROM Order_Form_Line__c
            WHERE Extraction__c = :row.Id ORDER BY Line_Number__c
        ];
        System.assertEquals(3, recs.size(), 'Updated in place');
        System.assertEquals(Date.newInstance(2028, 12, 29), recs[0].End_Date__c, 'Contract year 2 of three');
        System.assertEquals(Date.newInstance(2027, 12, 29), recs[1].End_Date__c);
        System.assertEquals(Date.newInstance(2029, 12, 29), recs[2].End_Date__c);

        // Lines saved before they carried dates: the batch fills them from what is stored.
        for (Order_Form_Line__c rec : recs) {
            rec.Start_Date__c = null;
            rec.End_Date__c = null;
            rec.Dates_From__c = null;
        }
        update recs;
        Test.startTest();
        Database.executeBatch(new OrderFormLineDatesBatch());
        Test.stopTest();
        recs = [
            SELECT Start_Date__c, End_Date__c, Dates_From__c FROM Order_Form_Line__c
            WHERE Extraction__c = :row.Id ORDER BY Line_Number__c
        ];
        System.assertEquals('Contract year', recs[0].Dates_From__c);
        System.assertEquals(Date.newInstance(2027, 12, 30), recs[0].Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 4, 1), recs[1].Start_Date__c);
        System.assertEquals('Order form', recs[1].Dates_From__c);
        System.assertEquals(Date.newInstance(2029, 12, 29), recs[2].End_Date__c);
        System.assertEquals(0, OrderFormLines.redate(new Set<Id>{ row.Id }), 'Nothing left to change');
    }

    // Replies with the given lines and keeps the request it was sent.
    private class LinesMock implements HttpCalloutMock {
        List<Object> items;
        String requestBody;
        LinesMock(List<Object> items) { this.items = items; }
        public HttpResponse respond(HttpRequest req) {
            requestBody = req.getBody();
            HttpResponse r = new HttpResponse();
            r.setStatusCode(200);
            r.setHeader('Content-Type', 'application/json');
            r.setBody(JSON.serialize(new Map<String, Object>{
                'id' => 'msg_test', 'type' => 'message', 'role' => 'assistant', 'model' => 'claude-sonnet-5',
                'content' => new List<Object>{ new Map<String, Object>{
                    'type' => 'text', 'text' => JSON.serialize(new Map<String, Object>{ 'Line_Items' => items }) } },
                'stop_reason' => 'end_turn',
                'usage' => new Map<String, Object>{ 'input_tokens' => 100, 'output_tokens' => 50 }
            }));
            return r;
        }
    }

    @isTest
    static void backfillReadsOnlyTheLines() {
        Account a = new Account(Name = 'Lines Backfill Co');
        insert a;
        Opportunity opp = new Opportunity(Name = 'Lines Backfill', StageName = 'Closed Won', CloseDate = Date.today().addDays(-10),
            AccountId = a.Id, Type = 'New Business');
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Type__c = 'New Business', Annual_Recurring_Revenue__c = 74000, License_Fees__c = 50000,
            Contract_Length_Months__c = 12, Extracted_At__c = System.now().addDays(-5));
        insert row;
        insert new ContentVersion(Title = 'Order Form', PathOnClient = 'Order Form.pdf',
            VersionData = Blob.valueOf('%PDF-1.4 fake bytes for unit test'), FirstPublishLocationId = opp.Id);
        System.assertEquals(1, OrderFormLinesBackfillBatch.countTargets());

        LinesMock mock = new LinesMock(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 10, null, 50000, 'Annual'),
            line('Arvo Seats', 'Arvo Subscription', 20, 100, null, 'Monthly') });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        Database.executeBatch(new OrderFormLinesBackfillBatch(), 1);
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Lines_Read_At__c, Arvo_Seats__c, Lines_Recurring_Annual__c, Lines_Mismatch__c,
                                                 License_Fees__c, Annual_Recurring_Revenue__c
                                          FROM Order_Form_Extraction__c WHERE Id = :row.Id];
        System.assertNotEquals(null, after.Lines_Read_At__c);
        System.assertEquals(20, after.Arvo_Seats__c);
        System.assertEquals(74000, after.Lines_Recurring_Annual__c);
        System.assertEquals(false, after.Lines_Mismatch__c, 'The lines add up to the row\'s ARR');
        System.assertEquals(50000, after.License_Fees__c, 'Nothing else on the row changes');
        System.assertEquals(2, [SELECT COUNT() FROM Order_Form_Line__c WHERE Extraction__c = :row.Id]);
        System.assertEquals(0, OrderFormLinesBackfillBatch.countTargets(), 'Read rows are not read again');

        String systemPrompt = (String) ((Map<String, Object>) JSON.deserializeUntyped(mock.requestBody)).get('system');
        System.assert(systemPrompt.contains('LINE ITEMS:') && systemPrompt.contains('"Line_Items"'), systemPrompt);
        System.assert(!systemPrompt.contains('CREDIT ROLLOVER:'), 'A focused prompt, not the full extraction');
        System.assert(systemPrompt.contains('"start_date"') && systemPrompt.contains('start_date / end_date'),
            'The focused read asks for each line\'s own dates');
    }

    // A deal whose lines were read before lines carried dates: re-reading the chosen
    // extraction takes a ramp's dates from the paper and replaces its lines.
    @isTest
    static void rereadTakesARampsDatesFromThePaper() {
        Account a = new Account(Name = 'Lines Reread Co');
        insert a;
        Opportunity opp = new Opportunity(Name = 'Lines Reread', StageName = 'Closed Won', CloseDate = Date.today().addDays(-10),
            AccountId = a.Id, Type = 'New Business');
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Type__c = 'New Business', Annual_Recurring_Revenue__c = 1013100, License_Fees__c = 1013100,
            Contract_Length_Months__c = 12, Contract_Start_Date__c = Date.newInstance(2026, 12, 30),
            Contract_End_Date__c = Date.newInstance(2027, 12, 29), Extracted_At__c = System.now().addDays(-5),
            Lines_Read_At__c = System.now().addDays(-5),
            Line_Items__c = OrderFormLines.toJson(OrderFormLines.parse(new List<Object>{
                line('Rogo Seats', 'Platform Fee', 937, null, 1013100, 'Annual') }, 12)));
        insert row;
        insert new ContentVersion(Title = 'Order Form', PathOnClient = 'Order Form.pdf',
            VersionData = Blob.valueOf('%PDF-1.4 fake bytes for unit test'), FirstPublishLocationId = opp.Id);
        System.assertEquals(0, OrderFormLinesBackfillBatch.countTargets(), 'Already read: the backfill would skip it');
        System.assertEquals(1, [SELECT COUNT() FROM Order_Form_Line__c WHERE Extraction__c = :row.Id]);

        Test.setMock(HttpCalloutMock.class, new LinesMock(new List<Object>{
            line('Rogo Seats', 'Platform Fee (Analysts)', 873, 1100, 960300, 'Annual'),
            dated(line('Rogo Seats', 'Platform Fee (UK team)', 64, 1100, 52800, 'Annual'), '2027-04-01', '2027-12-29',
                '64 users x $1,100 per user per year x (9/12) months = $52,800.00'),
            dated(line('Free Seats', 'Free User Licenses - Interns', 100, null, null, null), '2026-12-30', '2027-06-29', null),
            dated(line('Free Seats', 'Free User Licenses - Interns', 100, null, null, null), '2027-06-30', '2027-12-29', null) }));

        Test.startTest();
        Database.executeBatch(new OrderFormLinesBackfillBatch(new Set<Id>{ row.Id }), 1);
        Test.stopTest();

        List<Order_Form_Line__c> recs = [
            SELECT Quantity__c, Start_Date__c, End_Date__c, Dates_From__c FROM Order_Form_Line__c
            WHERE Extraction__c = :row.Id ORDER BY Line_Number__c
        ];
        System.assertEquals(4, recs.size(), 'The re-read replaces the lines');
        System.assertEquals(873, recs[0].Quantity__c);
        System.assertEquals(Date.newInstance(2026, 12, 30), recs[0].Start_Date__c);
        System.assertEquals('Contract term', recs[0].Dates_From__c);
        System.assertEquals(Date.newInstance(2027, 4, 1), recs[1].Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 12, 29), recs[1].End_Date__c);
        System.assertEquals('Order form', recs[1].Dates_From__c);
        Order_Form_Extraction__c after = [SELECT License_Fees__c, Free_Seats__c FROM Order_Form_Extraction__c WHERE Id = :row.Id];
        System.assertEquals(1013100, after.License_Fees__c, 'Nothing else on the row changes');
        System.assertEquals(100, after.Free_Seats__c, 'The same 100 interns in two periods, not 200');
    }

    // Nomura: a re-read came back with one hosting line where seven priced lines were
    // stored. A re-read that prices no recurring line does not replace lines that do.
    @isTest
    static void thinRereadKeepsTheLinesAlreadyThere() {
        Account a = new Account(Name = 'Lines Thin Reread Co');
        insert a;
        Opportunity opp = new Opportunity(Name = 'Lines Thin Reread', StageName = 'Closed Won', CloseDate = Date.today().addDays(-10),
            AccountId = a.Id, Type = 'New Business');
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Type__c = 'New Business', Annual_Recurring_Revenue__c = 1013100,
            Contract_Length_Months__c = 12, Extracted_At__c = System.now().addDays(-5),
            Lines_Read_At__c = System.now().addDays(-5), Lines_Recurring_Annual__c = 1013100,
            Line_Items__c = OrderFormLines.toJson(OrderFormLines.parse(new List<Object>{
                line('Rogo Seats', 'Platform Fee', 937, null, 1013100, 'Annual') }, 12)));
        insert row;
        insert new ContentVersion(Title = 'Order Form', PathOnClient = 'Order Form.pdf',
            VersionData = Blob.valueOf('%PDF-1.4 fake bytes for unit test'), FirstPublishLocationId = opp.Id);

        Test.setMock(HttpCalloutMock.class, new LinesMock(new List<Object>{
            line('Hosting', 'Deployment & Hosting Fees - Year 1', null, null, 100000, 'One-time') }));

        Test.startTest();
        Database.executeBatch(new OrderFormLinesBackfillBatch(new Set<Id>{ row.Id }), 1);
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Lines_Recurring_Annual__c FROM Order_Form_Extraction__c WHERE Id = :row.Id];
        System.assertEquals(1013100, after.Lines_Recurring_Annual__c);
        List<Order_Form_Line__c> recs = [SELECT Product__c, Quantity__c FROM Order_Form_Line__c WHERE Extraction__c = :row.Id];
        System.assertEquals(1, recs.size());
        System.assertEquals(937, recs[0].Quantity__c, 'The stored lines stay');
    }

    // Truist: 100 intern seats in each of two periods are 100 seats, not 200. Catalyst:
    // the credits that come with the seats in year 1 and in year 2 are the larger year,
    // not both. Lines for the same period still add up.
    @isTest
    static void quantitiesForDifferentPeriodsAreNotAddedUp() {
        Date termStart = Date.newInstance(2026, 6, 30);
        Date termEnd = Date.newInstance(2027, 12, 30);
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            dated(line('Free Seats', 'Free User Licenses - Interns', 100, null, null, null), '2026-06-30', '2026-12-30', null),
            dated(line('Free Seats', 'Free User Licenses - Interns', 100, null, null, null), '2026-12-31', '2027-12-30', null),
            dated(line('Included Credits', 'Credit Allocation - prior Credits', 400000, null, null, null),
                '2026-06-30', '2026-12-30', null),
            dated(line('Included Credits', 'Credit Allocation - with added users', 641667, null, null, null),
                '2026-06-30', '2026-12-30', null),
            dated(line('Included Credits', 'Credit Allocation', 1100000, null, null, null), '2026-12-31', '2027-12-30', null),
            line('Arvo Seats', 'Arvo Subscription', 20, 100, null, 'Monthly'),
            dated(line('Arvo Seats', 'Arvo Subscription - added', 5, 100, null, 'Monthly'), '2027-01-15', null, null),
            // One period ends the day the next begins: still two periods.
            dated(line('Free Credits', 'Complimentary Credits', 10, null, null, null), '2026-06-30', '2026-12-31', null),
            dated(line('Free Credits', 'Complimentary Credits', 12, null, null, null), '2026-12-31', '2027-12-30', null),
            line('Paid Credits', 'Credit Commitment', 1000000, 0.02, null, 'Annual')
        }, 18);
        System.assertEquals(100, OrderFormLines.quantityOf(lines, 'Free Seats', termStart, termEnd));
        System.assertEquals(1100000, OrderFormLines.quantityOf(lines, 'Included Credits', termStart, termEnd),
            'Year 1 is 400,000 + 641,667; year 2 is 1,100,000');
        System.assertEquals(25, OrderFormLines.quantityOf(lines, 'Arvo Seats', termStart, termEnd),
            'Seats added part-way sit on top of the ones already there');
        System.assertEquals(12, OrderFormLines.quantityOf(lines, 'Free Credits', termStart, termEnd));
        System.assertEquals(1000000, OrderFormLines.quantityOf(lines, 'Paid Credits', termStart, termEnd));
        System.assertEquals(null, OrderFormLines.quantityOf(lines, 'Hosting', termStart, termEnd));
        // With no contract dates the paper's own dates still tell the periods apart.
        System.assertEquals(100, OrderFormLines.quantityOf(lines, 'Free Seats'));
        System.assertEquals(25, OrderFormLines.quantityOf(lines, 'Arvo Seats'));
    }

    // Nomura: "Deployment & Hosting Fees (Year 1 - JPY tenant)" came back as Rogo Seats on
    // two reads, and the alignment then put the deal's 2,450 seats on it. A line whose own
    // name says hosting, and names no seats or licences, is Hosting - on a fresh read and
    // on lines already stored that way.
    @isTest
    static void aHostingFeeReadAsSeatsIsHosting() {
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Deployment & Hosting Fees (Year 1 - JPY tenant)', null, null, 100000, 'One-time'),
            line('Rogo Seats', 'License Fees (Year 1 - 2000 licenses)', 2000, null, 1934000, 'Annual'),
            line('Rogo Seats', 'Platform & Hosting Fee', 10, null, 50000, 'Annual'),
            line('Rogo Seats', 'License Fees - Phased Deployment (Year 1, 7 users)', 7, null, 51800, 'Annual'),
            line('Hosting', 'Hosted user environment', null, null, 20000, 'Annual')
        }, 24);
        System.assertEquals('Hosting', lines[0].product);
        System.assertEquals('Rogo Seats', lines[1].product);
        System.assertEquals('Rogo Seats', lines[2].product, 'A platform fee that includes hosting stays as read');
        System.assertEquals('Rogo Seats', lines[3].product);
        System.assertEquals('Hosting', lines[4].product);

        // Stored as seats, with the extraction's seat count on it: re-aligning re-files it.
        lines[0].product = 'Rogo Seats';
        lines[0].quantity = 2450;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Type__c = 'Renewal', Seat_Licenses__c = 2450,
            License_Fees__c = 1934000);
        List<String> notes = OrderFormLines.alignWith(lines, row, 24);
        System.assertEquals(5, lines.size(), 'Nothing added: the seats line is there');
        System.assertEquals('Hosting', lines[0].product);
        System.assertEquals(null, lines[0].quantity, 'The seat count goes back off the hosting line');
        System.assertEquals(100000, lines[0].amount);
        System.assertEquals(2000, lines[1].quantity);
        System.assert(String.join(notes, ' ').contains('hosting fee'), notes);
    }

    // Lines stored before a line carried its dates lack those two keys. Re-aligning does
    // not count that as a change: only rows whose lines or totals really differ come back.
    @isTest
    static void realignLeavesLinesThatOnlyLackNewKeys() {
        Opportunity opp = new Opportunity(Name = 'Realign Old Lines', StageName = '4 - Proposal', CloseDate = Date.today());
        insert opp;
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Type__c = 'New Business', Value_Basis__c = 'Annual', Seat_Licenses__c = 10, License_Fees__c = 50000,
            Annual_Recurring_Revenue__c = 50000, Contract_Length_Months__c = 12, Lines_Read_At__c = System.now(),
            Lines_Recurring_Annual__c = 50000, Lines_Mismatch__c = false,
            Line_Items__c = '[{"unitPrice":null,"recurring":true,"quote":"Platform Fee","quantity":10,'
                + '"product":"Rogo Seats","period":null,"note":null,"lineNo":1,"label":"Platform Fee",'
                + '"creditsPerSeat":null,"change":null,"basis":"Annual","annualAmount":50000.00,"amount":50000}]');
        insert row;
        System.assertEquals(0, OrderFormExtractionJob.realignLines(new Set<Id>{ row.Id }).size(),
            'Nothing about the lines or their totals changes');

        // A real difference still comes back: the audit flag is out of date.
        update new Order_Form_Extraction__c(Id = row.Id, Lines_Mismatch__c = true);
        List<Order_Form_Extraction__c> changes = OrderFormExtractionJob.realignLines(new Set<Id>{ row.Id });
        System.assertEquals(1, changes.size());
        System.assertEquals(false, changes[0].Lines_Mismatch__c);
    }

    // A fee for the line's own period is spread over that period, not the contract term:
    // Nomura's $761,513 for 450 licences from 30 June 2026 to 30 March 2028 is $435,150 a
    // year (450 x $967), not $380,756.50 (x 12/24).
    @isTest
    static void aFeeForTheLinesOwnPeriodIsSpreadOverThatPeriod() {
        List<OrderFormLines.Line> lines = OrderFormLines.parse(new List<Object>{
            dated(line('Rogo Seats', 'License Fees - 450 new licenses', 450, null, 761513, 'for the period'),
                '2026-06-30', '2028-03-30', null),
            dated(line('Rogo Seats', 'Subscription Fee (prorated initial term)', null, null, 37500, 'Term'),
                '2025-12-31', '2026-03-30', null),
            dated(line('Rogo Seats', 'Base License Fees - Subscription Year 1', 100, null, 46875, 'Term'),
                '2026-04-13', '2026-11-29', null),
            dated(line('Rogo Seats', 'Subscription Year 2 Base License Fees', null, null, 1080000, 'Term'),
                '2026-11-30', '2027-11-29', null),
            dated(line('Hosting', 'Hosting', null, null, 24000, 'Term'), '2026-06-30', null, null),
            dated(line('Rogo Seats', 'Platform Fee (UK team)', 64, 1100, 52800, 'Annual'), '2027-04-01', '2027-12-29', null)
        }, 24);
        System.assertEquals(435150.29, lines[0].annualAmount, '761,513 for its own 21 months');
        System.assert(lines[0].note.contains('x 12/21'), lines[0].note);
        System.assertEquals(150000, lines[1].annualAmount, '37,500 for three months');
        System.assertEquals(74110.67, lines[2].annualAmount, '46,875 for 231 days (7.59 months)');
        System.assertEquals(1080000, lines[3].annualAmount, 'A twelve-month period: the amount itself');
        System.assertEquals(12000, lines[4].annualAmount, 'One side open: the contract term, as before');
        System.assertEquals(52800, lines[5].annualAmount, 'An annual price is never rescaled by its dates');

        // Stored lines pick the rule up when they are re-aligned.
        List<OrderFormLines.Line> stored = OrderFormLines.fromJson(OrderFormLines.toJson(lines));
        stored[0].annualAmount = 380756.50;
        OrderFormLines.alignWith(stored, new Order_Form_Extraction__c(Type__c = 'New Business'), 24);
        System.assertEquals(435150.29, stored[0].annualAmount);
    }

    // "TCV = ARR for mid-term credit upsells" (Deal Desk, 18 Dec 2026): a commitment bought
    // for the months left of the term is not grossed up to a year. ATLAS SP: $80,000 for
    // 4,000,000 credits over nine months is $80,000 a year, not $106,666.67. The same holds
    // for a credit purchase beside seats; the seats themselves are prorated.
    @isTest
    static void aMidTermCreditUpsellsCommitmentCountsAsItStands() {
        List<Object> paper = new List<Object>{
            line('Paid Credits', 'Credit Commitment', 4000000, null, 80000, 'Term'),
            line('Free Credits', 'Complimentary Credits', 100000, null, null, 'Term') };
        List<OrderFormLines.Line> lines = OrderFormLines.parse(paper, 9);
        System.assertEquals(106666.67, lines[0].annualAmount, 'Read on its own, a fee for the term is spread over it');
        System.assert(OrderFormLines.isCreditTopUp(lines, 'Upsell', 9));
        System.assert(OrderFormLines.hasCreditBlock(lines, 'Upsell', 9));
        OrderFormLines.countCreditBlocksAsStated(lines, 'Upsell', 9);
        System.assertEquals(80000, lines[0].annualAmount);
        System.assert(lines[0].note.contains('counted as it stands'), lines[0].note);

        // Not on a full year or on another type of deal.
        System.assert(!OrderFormLines.isCreditTopUp(lines, 'Upsell', 12));
        System.assert(!OrderFormLines.isCreditTopUp(lines, 'Upsell', null));
        System.assert(!OrderFormLines.isCreditTopUp(lines, 'New Business', 9));
        System.assert(!OrderFormLines.hasCreditBlock(lines, 'New Business', 9));
        List<OrderFormLines.Line> newDeal = OrderFormLines.parse(paper, 9);
        OrderFormLines.countCreditBlocksAsStated(newDeal, 'New Business', 9);
        System.assertEquals(106666.67, newDeal[0].annualAmount);

        // Seats with a credit purchase aside from them (Cinven: nine users at $25,500 a year,
        // $21,250 for the ten months left, and a $20,000 Additional Credit Commitment). The
        // seats are prorated - their fee for the term is a yearly fee again - and the credit
        // purchase still counts as it stands.
        List<OrderFormLines.Line> withSeats = OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 9, null, 21250, 'Term'),
            line('Paid Credits', 'Additional Credit Commitment', 1000000, null, 20000, 'Term') }, 10);
        System.assertEquals(24000, withSeats[1].annualAmount, 'Read on its own: 20,000 x 12/10');
        System.assert(!OrderFormLines.isCreditTopUp(withSeats, 'Upsell', 10), 'It prices seats too');
        System.assert(OrderFormLines.hasCreditBlock(withSeats, 'Upsell', 10));
        OrderFormLines.countCreditBlocksAsStated(withSeats, 'Upsell', 10);
        System.assertEquals(25500, withSeats[0].annualAmount, 'Seats: 21,250 x 12/10');
        System.assertEquals(20000, withSeats[1].annualAmount, 'The credit purchase as it stands');
        // A commitment written per year (it comes with the seats and is prorated with them) is
        // not a block for the term.
        System.assert(!OrderFormLines.hasCreditBlock(OrderFormLines.parse(new List<Object>{
            line('Rogo Seats', 'Platform Fee', 2, null, 11000, 'Annual'),
            line('Paid Credits', 'Credit Commitment', 350000, null, 7000, 'Annual') }, 10), 'Upsell', 10));

        // Stored lines pick the rule up when they are re-aligned.
        List<OrderFormLines.Line> stored = OrderFormLines.parse(paper, 9);
        OrderFormLines.alignWith(stored, new Order_Form_Extraction__c(Type__c = 'Upsell'), 9);
        System.assertEquals(80000, stored[0].annualAmount);
        System.assertEquals(80000, OrderFormLines.recurringAnnual(stored));
        OrderFormLines.alignWith(stored, new Order_Form_Extraction__c(Type__c = 'New Business'), 9);
        System.assertEquals(106666.67, stored[0].annualAmount, 'A new deal\'s short first term is still annualised');
    }
}
