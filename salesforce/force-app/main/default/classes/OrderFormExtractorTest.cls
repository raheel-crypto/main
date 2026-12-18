@isTest
private class OrderFormExtractorTest {

    // Builds a Messages API response whose text block is the extraction JSON.
    // Unless a test sets them, it supplies what a real order form carries - an
    // Order Form in Documents, a start date + 12-month term, and a TCV - so a test
    // about one field still yields a Success row under the Success gate. Tests of
    // the gate itself use makeAnthropicResponseRaw.
    private static String makeAnthropicResponse(Map<String, Object> extractedFields) {
        Map<String, Object> f = new Map<String, Object>(extractedFields);
        if (!f.containsKey('Documents')) {
            f.put('Documents', new List<Object>{ new Map<String, Object>{
                'file' => 'FILE 1 (CURRENT DEAL): signed__OrderForm', 'group' => 'Current', 'class' => 'Order Form' } });
        }
        if (!f.containsKey('Contract_Start_Date') && !f.containsKey('Contract_End_Date')) {
            f.put('Contract_Start_Date', '2026-01-01');
            if (!f.containsKey('Contract_Length_Months') && !f.containsKey('Contract_Length_Days')) {
                f.put('Contract_Length_Months', 12);
            }
        }
        Boolean hasEconomics = false;
        for (String k : new List<String>{ 'Annual_Recurring_Revenue', 'Recurring_Fees_Stated', 'Incremental_Recurring_Fees',
                'Total_Contract_Value', 'License_Fees', 'Platform_Connection_Fee', 'Trial_Price', 'Unit_Price' }) {
            if (f.containsKey(k)) hasEconomics = true;
        }
        if (!hasEconomics) f.put('Total_Contract_Value', 10000);
        return makeAnthropicResponseRaw(f);
    }

    private static String makeAnthropicResponseRaw(Map<String, Object> extractedFields) {
        Map<String, Object> textBlock = new Map<String, Object>{
            'type' => 'text',
            'text' => JSON.serialize(extractedFields)
        };
        return JSON.serialize(new Map<String, Object>{
            'id' => 'msg_test',
            'type' => 'message',
            'role' => 'assistant',
            'model' => 'claude-sonnet-5',
            'content' => new List<Object>{ textBlock },
            'stop_reason' => 'end_turn',
            'usage' => new Map<String, Object>{ 'input_tokens' => 100, 'output_tokens' => 200 }
        });
    }

    public class MockAnthropic implements HttpCalloutMock {
        public Integer statusCode = 200;
        public String responseBody;
        public Integer callCount = 0;
        public String lastBody;
        public HttpResponse respond(HttpRequest req) {
            callCount++;
            if (req.getMethod() == 'POST') lastBody = req.getBody();
            HttpResponse r = new HttpResponse();
            r.setStatusCode(statusCode);
            r.setHeader('Content-Type', 'application/json');
            r.setBody(responseBody);
            return r;
        }
    }

    public class GarbageMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest req) {
            HttpResponse r = new HttpResponse();
            r.setStatusCode(200);
            r.setHeader('Content-Type', 'application/json');
            r.setBody(JSON.serialize(new Map<String, Object>{
                'content' => new List<Object>{
                    new Map<String, Object>{ 'type' => 'text', 'text' => 'not valid json {{' }
                }
            }));
            return r;
        }
    }

    // The org has a validation rule that blocks creating an Opportunity at a
    // closed stage ("You cannot create a closed Won Opportunity. Start at
    // stage 1."). The rule is bypassed for holders of the Bypass_Validations
    // custom permission, so grant it to the running test user. This runs in its
    // own transaction (@testSetup), which (a) commits the assignment before each
    // test method so the permission cache reflects it, and (b) keeps the
    // setup-object DML from colliding (MIXED_DML) with the tests' record DML.
    // Defensive: if the custom permission isn't present in this org, do nothing
    // - a sandbox without the rule simply doesn't need the bypass.
    @testSetup
    static void grantValidationBypass() {
        List<CustomPermission> perms = [
            SELECT Id FROM CustomPermission WHERE DeveloperName = 'Bypass_Validations' LIMIT 1
        ];
        if (perms.isEmpty()) return;
        PermissionSet ps = new PermissionSet(Name = 'OFE_Test_Bypass', Label = 'OFE Test Bypass');
        insert ps;
        insert new SetupEntityAccess(ParentId = ps.Id, SetupEntityId = perms[0].Id);
        insert new PermissionSetAssignment(
            AssigneeId = UserInfo.getUserId(), PermissionSetId = ps.Id
        );
    }

    // Proven-open stage in this org (other tests insert opps here without
    // tripping the closed-stage rule). Only used as the intermediate hop when
    // the bypass permission isn't active.
    private static final String SAFE_OPEN_STAGE = '4 - Proposal';

    // Inserts an Opportunity even when it targets a closed stage. If the running
    // user holds Bypass_Validations the direct insert is allowed; otherwise we
    // insert at an open stage and then update to the target - the "cannot create
    // a closed Won" rule fires on create only, and this is how a deal
    // legitimately reaches Closed Won.
    private static void insertOppSafely(Opportunity o) {
        if (FeatureManagement.checkPermission('Bypass_Validations')) {
            insert o;
            return;
        }
        String target = o.StageName;
        o.StageName = SAFE_OPEN_STAGE;
        insert o;
        if (target != SAFE_OPEN_STAGE) {
            o.StageName = target;
            update o;
        }
    }

    private static void insertOppsSafely(List<Opportunity> os) {
        if (FeatureManagement.checkPermission('Bypass_Validations')) {
            insert os;
            return;
        }
        List<String> targets = new List<String>();
        for (Opportunity o : os) { targets.add(o.StageName); o.StageName = SAFE_OPEN_STAGE; }
        insert os;
        List<Opportunity> toClose = new List<Opportunity>();
        for (Integer i = 0; i < os.size(); i++) {
            if (targets[i] != SAFE_OPEN_STAGE) { os[i].StageName = targets[i]; toClose.add(os[i]); }
        }
        if (!toClose.isEmpty()) update toClose;
    }

    private static Opportunity insertOpp(String name, String stage) {
        Opportunity o = new Opportunity(Name = name, StageName = stage, CloseDate = Date.today());
        insertOppSafely(o);
        return o;
    }

    private static void attachSignedFile(Id parentId, String title) {
        attachSignedFile(parentId, title, 'pdf', Blob.valueOf('%PDF-1.4 fake pdf bytes for unit test'));
    }

    private static void attachSignedFile(Id parentId, String title, String extension, Blob data) {
        ContentVersion cv = new ContentVersion(
            Title = title,
            PathOnClient = title + '.' + extension,
            VersionData = data,
            FirstPublishLocationId = parentId
        );
        insert cv;
    }

    private static Order_Form_Extraction__c latestExtractionFor(Id oppId) {
        List<Order_Form_Extraction__c> rows = [
            SELECT Id, Extraction_Status__c, HTTP_Status_Code__c, Raw_Response__c, Error_Message__c,
                   Extracted_JSON__c, File_Name__c, Content_Document_Id__c, Model__c, Extracted_At__c,
                   Is_Amendment__c, Type__c,
                   Contract_Start_Date__c, Contract_End_Date__c, Contract_Length_Months__c,
                   Seat_Licenses__c, License_Fees__c, Platform_Connection_Fee__c, Professional_Service_Fees__c,
                   Total_Contract_Value__c, Annual_Recurring_Revenue__c,
                   Renewal_Terms__c, Subscription_Schedule__c, Payment_Terms__c, Credit_Terms__c,
                   Billing_Contact_Email__c, ELA__c, Paid_Trial__c, Trial_Price__c, Pilot_Success_Criteria__c,
                   Credits_Purchased__c, Credits_Period__c, Special_Terms__c,
                   Applied_To_Opportunity__c
            FROM Order_Form_Extraction__c
            WHERE Opportunity__c = :oppId
            ORDER BY CreatedDate DESC
            LIMIT 1
        ];
        return rows.isEmpty() ? null : rows[0];
    }

    // ===== Invocable (file lookup) =====

    @isTest
    static void noDocumentFound_returnsStatus() {
        Opportunity opp = insertOpp('No Doc Opp', '4 - Proposal');
        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.startTest();
        List<OrderFormExtractor.Result> results = OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        System.assertEquals(1, results.size());
        System.assertEquals('NoDocumentFound', results[0].status);
        System.assertEquals(0, [SELECT COUNT() FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id]);
    }

    @isTest
    static void bulk_invocablePreservesOrder() {
        List<Opportunity> opps = new List<Opportunity>();
        for (Integer i = 0; i < 4; i++) {
            opps.add(new Opportunity(Name = 'Bulk ' + i, StageName = '4 - Proposal', CloseDate = Date.today()));
        }
        insert opps;
        for (Integer i = 0; i < opps.size(); i++) {
            if (Math.mod(i, 2) == 0) attachSignedFile(opps[i].Id, 'signed__Bulk_' + i);
        }

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business', 'Seat_Licenses' => 7 });

        List<OrderFormExtractor.Request> reqs = new List<OrderFormExtractor.Request>();
        for (Opportunity o : opps) {
            OrderFormExtractor.Request r = new OrderFormExtractor.Request();
            r.opportunityId = o.Id;
            reqs.add(r);
        }

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        List<OrderFormExtractor.Result> results = OrderFormExtractor.run(reqs);
        Test.stopTest();

        System.assertEquals(4, results.size());
        for (Integer i = 0; i < results.size(); i++) {
            String expected = Math.mod(i, 2) == 0 ? 'Enqueued' : 'NoDocumentFound';
            System.assertEquals(expected, results[i].status, 'Result ' + i);
        }
    }

    // ===== Extraction Queueable =====

    @isTest
    static void extractionJob_includesPngImagesAlongsidePdfs() {
        // A PNG screenshot of a confirmation email lives alongside the PDF
        // order form. Both should be sent to Anthropic in one callout.
        Opportunity opp = insertOpp('Arcano Mixed', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');
        // Fake PNG bytes - real signature isn't required for the mock path.
        attachSignedFile(opp.Id, 'signed__email_confirmation', 'png',
            Blob.valueOf('fake png bytes for unit test'));

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Seat_Licenses' => 35,
            'License_Fees' => 100000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        List<OrderFormExtractor.Result> results = OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        System.assertEquals('Enqueued', results[0].status);
        System.assertEquals(2, results[0].documentCount, 'PDF + PNG should both be picked up');

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(35, row.Seat_Licenses__c);
        System.assertEquals(1, mock.callCount, 'Single Anthropic call carries PDF + image blocks');
        System.assert(row.File_Name__c.contains('OrderForm') && row.File_Name__c.contains('confirmation'),
            'Both file titles should appear in File_Name__c: ' + row.File_Name__c);
    }

    @isTest
    static void extractionJob_populatesPackageAndCreditFields() {
        Opportunity opp = insertOpp('Saxenhammer', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        // Credit-commit deal, no overcommit obligation, no explicit throttling,
        // no Unlimited Lite / free Max/Mid. Team package.
        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Package_Tier' => 'Team',
            'Credit_Commit' => true,
            'Credit_Overcommit_Obligation' => false,
            'Rate_Limitable_By_Rogo' => null,
            'Rate_Limit_Terms' => null,
            'Unlimited_Lite_Stated' => null,
            'Free_Max_Mid_Stated' => null,
            'Credits_Purchased' => 1400000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Package_Tier__c, Credit_Commit__c, Credit_Overcommit_Obligation__c,
                   Rate_Limitable__c, Rate_Limit_Notes__c,
                   Unlimited_Lite__c, Free_Max_Mid_Credits__c, Free_Max_Mid_Amount__c,
                   Credits_Purchased__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Team', row.Package_Tier__c);
        System.assertEquals(true, row.Credit_Commit__c);
        System.assertEquals(false, row.Credit_Overcommit_Obligation__c);
        System.assertEquals('Not specified', row.Rate_Limitable__c);
        System.assertEquals(null, row.Rate_Limit_Notes__c);
        System.assertEquals('Not specified', row.Unlimited_Lite__c, 'Non-enterprise + silent -> Not specified');
        System.assertEquals('Not specified', row.Free_Max_Mid_Credits__c);
        System.assertEquals(1400000, row.Credits_Purchased__c);
    }

    @isTest
    static void extractionJob_infersEnterpriseFreebies() {
        Opportunity opp = insertOpp('Big Bank Enterprise', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Package_Tier' => 'Enterprise',
            'Credit_Commit' => false,
            'Rate_Limitable_By_Rogo' => true,
            'Rate_Limit_Terms' => 'Unlimited requests per day but capped at 10 concurrent queries.',
            'Unlimited_Lite_Stated' => null,
            'Free_Max_Mid_Stated' => null
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Package_Tier__c, Rate_Limitable__c, Rate_Limit_Notes__c,
                   Unlimited_Lite__c, Free_Max_Mid_Credits__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Enterprise', row.Package_Tier__c);
        System.assertEquals('Yes', row.Rate_Limitable__c);
        System.assert(row.Rate_Limit_Notes__c != null && row.Rate_Limit_Notes__c.contains('concurrent'),
            'Rate_Limit_Notes__c should capture the language: ' + row.Rate_Limit_Notes__c);
        System.assertEquals('Inferred (Enterprise)', row.Unlimited_Lite__c);
        System.assertEquals('Inferred (Enterprise)', row.Free_Max_Mid_Credits__c);
    }

    @isTest
    static void derivePricingStructure_truthTable() {
        // Credit-based path (dominates throttling).
        System.assertEquals('Seats: Credit-Based Usage',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = false, Credit_Commit__c = true)));
        System.assertEquals('ELA: Credit-Based Usage',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = true, Credit_Commit__c = true)));
        // Credits_Purchased triggers credit-based even if Credit_Commit is false.
        System.assertEquals('Seats: Credit-Based Usage',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = false, Credit_Commit__c = false, Credits_Purchased__c = 100000)));

        // Unlimited paths.
        System.assertEquals('Seats: Unlimited Usage, No Throttling',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = false, Credit_Commit__c = false, Rate_Limitable__c = 'Not specified')));
        System.assertEquals('Seats: Unlimited Usage, with Throttling',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = false, Credit_Commit__c = false, Rate_Limitable__c = 'Yes')));
        System.assertEquals('ELA: Unlimited Usage, No Throttling',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = true, Credit_Commit__c = false, Rate_Limitable__c = 'No')));
        System.assertEquals('ELA: Unlimited Usage, with Throttling',
            OrderFormExtractionJob.derivePricingStructure(new Order_Form_Extraction__c(
                ELA__c = true, Credit_Commit__c = false, Rate_Limitable__c = 'Yes')));
    }

    @isTest
    static void extractionJob_emailConfirmationBasics() {
        // Type set explicitly: the opp's Type overrides the model's, and a blank
        // Type can be defaulted by the org to a non-amendment value.
        Opportunity opp = new Opportunity(Name = 'Seat Add Upsell', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'Upsell');
        insertOppSafely(opp);
        // A PNG screenshot of the confirming email, prefixed signed__.
        attachSignedFile(opp.Id, 'signed__email_add_users', 'png', Blob.valueOf('fake png'));

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Source_Document_Type' => 'Email Confirmation',
            'Type' => 'Upsell',
            'Seats_Added' => 4,
            'Seat_Licenses' => 5,
            'Named_Users' => 'Sean Kensil\nTatum McKelvey\nMike De Mayo\nAnthony Megaro\nOne User TBD',
            'Requested_By_Name' => 'Mike De Mayo',
            'Requested_By_Email' => 'mike@customer.com',
            'Billing_Entity_Name' => 'Customer Co',
            // Commercial/legal fields intentionally null on an email.
            'License_Fees' => null,
            'Annual_Recurring_Revenue' => null,
            'Payment_Terms' => null
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Source_Document_Type__c, Seats_Added__c, Seat_Licenses__c, Named_Users__c,
                   Requested_By_Name__c, Requested_By_Email__c, Billing_Entity_Name__c,
                   License_Fees__c, Annual_Recurring_Revenue__c, Payment_Terms__c,
                   Extraction_Status__c, Resulting_Seats__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        // An email confirmation states seats but no ARR/TCV: it is captured, but
        // not as a Success (Success requires dates and ARR or TCV).
        System.assertEquals('Incomplete', row.Extraction_Status__c);
        System.assertEquals(5, row.Resulting_Seats__c, 'Stated total seats -> Resulting_Seats');
        System.assertEquals('Email Confirmation', row.Source_Document_Type__c);
        System.assertEquals(4, row.Seats_Added__c);
        System.assertEquals(5, row.Seat_Licenses__c);
        System.assert(row.Named_Users__c.contains('Sean Kensil') && row.Named_Users__c.contains('One User TBD'),
            'Named users should be captured incl. placeholder: ' + row.Named_Users__c);
        System.assertEquals('Mike De Mayo', row.Requested_By_Name__c);
        System.assertEquals('mike@customer.com', row.Requested_By_Email__c);
        System.assertEquals(null, row.License_Fees__c, 'Email has no fees');
        System.assertEquals(null, row.Payment_Terms__c, 'Email has no payment terms');
    }

    @isTest
    static void extractionJob_populatesBillingEntity() {
        Opportunity opp = insertOpp('Macquarie Expansion', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__MacCap_Order');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Upsell',
            'Billing_Entity_Name' => 'Macquarie Group Services Australia Pty Ltd',
            'Billing_Entity_Reg_Id' => 'ABN 53 116 467 031',
            'Billing_Entity_Address' => '50 Martin Place, Sydney NSW 2000',
            'Billing_Entity_Jurisdiction' => 'Australia'
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Billing_Entity_Name__c, Billing_Entity_Reg_Id__c,
                   Billing_Entity_Address__c, Billing_Entity_Jurisdiction__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Macquarie Group Services Australia Pty Ltd', row.Billing_Entity_Name__c);
        System.assertEquals('ABN 53 116 467 031', row.Billing_Entity_Reg_Id__c);
        System.assertEquals('50 Martin Place, Sydney NSW 2000', row.Billing_Entity_Address__c);
        System.assertEquals('Australia', row.Billing_Entity_Jurisdiction__c);
    }

    @isTest
    static void extractionJob_populatesRenewalFeeEscalator() {
        Opportunity opp = insertOpp('IB AI Platform', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Renewal_Fee_Escalator_Percent' => 5
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Renewal_Fee_Escalator__c FROM Order_Form_Extraction__c
            WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(5, row.Renewal_Fee_Escalator__c);
    }

    @isTest
    static void extractionJob_renewalEscalatorNullWhenAbsent() {
        Opportunity opp = insertOpp('No Escalator', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Renewal_Fee_Escalator_Percent' => null
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Renewal_Fee_Escalator__c FROM Order_Form_Extraction__c
            WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(null, row.Renewal_Fee_Escalator__c, 'No escalator -> null, not 0');
    }

    @isTest
    static void extractionJob_populatesSubprocessorAndEvidence() {
        Opportunity opp = insertOpp('Cantor Pilot', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        // v2: Extract_Evidence arrives as a JSON object {field:{clause,quote}}.
        Map<String, Object> evidence = new Map<String, Object>{
            'Subprocessor_Notice_Period_Days' => new Map<String, Object>{
                'clause' => 'MSA Section 9(f)',
                'quote'  => 'Rogo shall provide Customer with no less than thirty (30) days\' prior written notice before adding, removing, or replacing any Subprocessor'
            }
        };

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Subprocessor_Notice_Period_Days' => 30,
            'Extract_Evidence' => evidence
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Subprocessor_Notice_Period__c, Subprocessor_Restrictions__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(30, row.Subprocessor_Notice_Period__c);
        System.assertEquals(null, row.Subprocessor_Restrictions__c, 'Plain 30-day notice is not a restriction');
        System.assert(row.Extract_Evidence__c != null && row.Extract_Evidence__c.contains('thirty (30)'),
            'Evidence field should carry the verbatim excerpt: ' + row.Extract_Evidence__c);
    }

    @isTest
    static void extractionJob_subprocessorNoticeStaysNullWhenAbsent() {
        // v2: a null day-count means NO notice obligation was found. We must NOT
        // fabricate a 30-day default and must NOT treat it as zero.
        Opportunity opp = insertOpp('No Subproc Clause', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Subprocessor_Notice_Period_Days' => null,
            'Subprocessor_Restrictions' => null
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Subprocessor_Notice_Period__c, Subprocessor_Restrictions__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(null, row.Subprocessor_Notice_Period__c,
            'Absent clause -> null (no obligation found), never a 30-day default');
    }

    @isTest
    static void extractionJob_subprocessorConsentRestrictionNoNotice() {
        // Truist-style: written consent required, no day count. The notice period
        // stays null (v2: not defaulted) and the restriction is captured verbatim.
        Opportunity opp = insertOpp('Consent Required', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Subprocessor_Notice_Period_Days' => null,
            'Subprocessor_Restrictions' => 'Prior written consent required before changing subprocessors (MSA 10.5)'
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Subprocessor_Notice_Period__c, Subprocessor_Restrictions__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(null, row.Subprocessor_Notice_Period__c,
            'Consent-only clause has no day count -> null, not a 30-day default');
        System.assert(row.Subprocessor_Restrictions__c.contains('consent'),
            'Consent restriction should be captured: ' + row.Subprocessor_Restrictions__c);
    }

    @isTest
    static void extractionJob_signatureDateIsLaterOfCustomerAndRogo() {
        Opportunity opp = insertOpp('Sig Date Both', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OF');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Customer_Signature_Date' => '2026-04-14',
            'Rogo_Signature_Date' => '2026-04-15',
            'Customer_Signer_Name' => 'Borja Oria Riu',
            'Customer_Signer_Title' => 'Managing Partner'
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Signature_Date__c, Customer_Signer_Name__c, Customer_Signer_Title__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(Date.newInstance(2026, 4, 15), row.Signature_Date__c,
            'Signature_Date should be the later of the two (Rogo, 4/15)');
        System.assertEquals('Borja Oria Riu', row.Customer_Signer_Name__c);
        System.assertEquals('Managing Partner', row.Customer_Signer_Title__c);
    }

    @isTest
    static void extractionJob_signatureDateFallsBackWhenOnlyOnePresent() {
        Opportunity opp = insertOpp('Sig Date One', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OF');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Customer_Signature_Date' => '2026-04-14',
            'Rogo_Signature_Date' => null
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Signature_Date__c FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(Date.newInstance(2026, 4, 14), row.Signature_Date__c,
            'Signature_Date should fall back to the one present date');
    }

    @isTest
    static void extractionJob_overridesTypeWithOppType() {
        Opportunity opp = new Opportunity(
            Name = 'Renewal-with-seats',
            StageName = 'Closed Won',
            CloseDate = Date.today(),
            Type = 'Renewal'
        );
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Renewal_Order_Form');

        // Claude misclassifies as Upsell (because the renewal adds seats).
        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Upsell',
            'Annual_Recurring_Revenue' => 100000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Type__c, Model_Type__c, Extracted_JSON__c FROM Order_Form_Extraction__c
            WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Renewal', row.Type__c, 'Opp.Type should override Claude classification');
        System.assertEquals('Upsell', row.Model_Type__c, 'the paper\'s reading is kept beside the Opp\'s Type');
        System.assert(row.Extracted_JSON__c.contains('Upsell'),
            'Claude original classification should still be preserved in Extracted_JSON__c');
    }

    @isTest
    static void extractionJob_keepsAPilotReadingOverTheOppType() {
        // A pilot order form on an Opp typed New Business (Serent Capital, OFE-05271).
        Opportunity opp = new Opportunity(
            Name = 'Pilot paper, New Business opp',
            StageName = 'Closed Won',
            CloseDate = Date.today(),
            Type = 'New Business'
        );
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Pilot_Order_Form');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Pilot',
            'Paid_Trial' => true,
            'Trial_Price' => 500
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Type__c, Model_Type__c FROM Order_Form_Extraction__c
            WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Pilot', row.Type__c, 'a Pilot reading is not overridden by the Opp\'s Type');
        System.assertEquals('Pilot', row.Model_Type__c);
    }

    @isTest
    static void overrideTypeFromOpp_onlyForNonPilotReadings() {
        // { paper's reading, Opp Type, expected Type__c }
        List<List<String>> cases = new List<List<String>>{
            new List<String>{ 'Pilot', 'New Business', 'Pilot' },          // pilot paper stands
            new List<String>{ 'Pilot', 'Renewal', 'Pilot' },
            new List<String>{ 'Pilot', 'Pilot', 'Pilot' },
            new List<String>{ 'New Business', 'Pilot', 'New Business' },   // on a Pilot Opp the paper stands
            new List<String>{ null, 'Pilot', 'Pilot' },                    // no reading: the Opp's Type
            new List<String>{ 'Upsell', 'Renewal', 'Renewal' },            // renewal vs upsell: the Opp decides
            new List<String>{ 'Renewal', 'Upsell', 'Upsell' },
            new List<String>{ 'New Business', 'Upsell', 'Upsell' },
            new List<String>{ null, 'Renewal', 'Renewal' },
            new List<String>{ 'Upsell', null, 'Upsell' }                   // no Opp Type: the reading
        };
        for (List<String> c : cases) {
            Order_Form_Extraction__c row = new Order_Form_Extraction__c(Type__c = c[0]);
            OrderFormExtractionJob.overrideTypeFromOpp(row, new Opportunity(Type = c[1]));
            System.assertEquals(c[2], row.Type__c, 'paper ' + c[0] + ', Opp ' + c[1]);
            System.assertEquals(c[0], row.Model_Type__c, 'paper ' + c[0] + ', Opp ' + c[1]);
        }
        Order_Form_Extraction__c noOpp = new Order_Form_Extraction__c(Type__c = 'Upsell');
        OrderFormExtractionJob.overrideTypeFromOpp(noOpp, null);
        System.assertEquals('Upsell', noOpp.Type__c);
        System.assertEquals('Upsell', noOpp.Model_Type__c);
    }

    @isTest
    static void extractionJob_arrIncludesACreditCommitmentTheTotalLeftOut() {
        // Oppenheimer (OFE-05297): a $345,000-a-year platform fee and a $628,450 credit
        // commitment for the 9.5-month term. The stated recurring fees were the platform
        // fee alone; ARR must include the commitment, annualised.
        Opportunity opp = new Opportunity(Name = 'Platform fee plus term credit commitment',
            StageName = 'Closed Won', CloseDate = Date.today(), Type = 'New Business');
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Order_Form');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-12-15',
            'Contract_End_Date' => '2027-09-28',
            'Contract_Length_Months' => 9.5,
            'Value_Basis' => 'Annual',
            'Seat_Licenses' => 230,
            'License_Fees' => 345000,
            'Recurring_Fees_Stated' => 345000,
            'Total_Contract_Value' => 901575,
            'Credit_Commit' => true,
            'Credits_Purchased' => 34564765,
            'Credits_Period' => 'contract',
            'Line_Items' => new List<Object>{
                new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'Platform Fee', 'quantity' => 230,
                    'amount' => 273125, 'basis' => 'Term',
                    'quote' => 'Platform Fee: USD $345,000 per year for the 230 Committed Users, prorated for the '
                        + 'Initial Subscription Period for a total of USD $273,125' },
                new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment',
                    'quantity' => 34564765, 'amount' => 628450, 'basis' => 'Term', 'period' => 'contract',
                    'quote' => 'Credit Commitment: USD $628,450 for the Initial Subscription Period' } }
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Annual_Recurring_Revenue__c, Incremental_ARR__c, Credit_Commit_Fee__c, Lines_Recurring_Annual__c,
                   Lines_Mismatch__c, Contract_Length_Months__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertNotEquals(null, row.Credit_Commit_Fee__c, 'the commitment is annualised from its line');
        System.assertEquals(345000 + row.Credit_Commit_Fee__c, row.Annual_Recurring_Revenue__c,
            'ARR = the platform fee + the annualised credit commitment');
        System.assert((row.Lines_Recurring_Annual__c - row.Annual_Recurring_Revenue__c).abs() <= 1,
            'the lines agree: ' + row.Lines_Recurring_Annual__c + ' vs ' + row.Annual_Recurring_Revenue__c);
        System.assertEquals(false, row.Lines_Mismatch__c);
        System.assertEquals(row.Annual_Recurring_Revenue__c, row.Incremental_ARR__c,
            'new business: the increase is the whole ARR');
        System.assert(row.Extract_Evidence__c.contains('which the stated fees left out'), row.Extract_Evidence__c);
        System.assert(!row.Extract_Evidence__c.contains('one component is misread'), row.Extract_Evidence__c);
        if (row.Contract_Length_Months__c == 9.5) {
            System.assertEquals(1138831.58, row.Annual_Recurring_Revenue__c);
        }
    }

    @isTest
    static void extractionJob_arrUnchangedWhenTheTotalAlreadyHasTheCommitment() {
        // Cantor-style: the stated total already includes a per-year commitment.
        Opportunity opp = new Opportunity(Name = 'Total includes the commitment',
            StageName = 'Closed Won', CloseDate = Date.today(), Type = 'New Business');
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Order_Form');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Value_Basis' => 'Annual',
            'License_Fees' => 345000,
            'Credit_Commit_Fee' => 410000,
            'Recurring_Fees_Stated' => 755000,
            'Credits_Purchased' => 20500000,
            'Credits_Period' => 'year',
            'Line_Items' => new List<Object>{
                new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'Platform Fee', 'quantity' => 230,
                    'amount' => 345000, 'basis' => 'Annual', 'quote' => 'Platform Fee: USD $345,000 per year' },
                new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment',
                    'quantity' => 20500000, 'amount' => 410000, 'basis' => 'Annual', 'period' => 'year',
                    'quote' => 'Credit Commitment: USD $410,000 per year' } }
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Annual_Recurring_Revenue__c FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(755000, row.Annual_Recurring_Revenue__c, 'the commitment is not added twice');
    }

    @isTest
    static void extractionJob_incrementalArrIsNotTheTotalOnAnUpsellOpp() {
        // A paper kept as another type (here a year-long Pilot) on an Upsell opportunity:
        // its ARR is the whole position after the deal, so it is not the increase.
        Opportunity opp = new Opportunity(Name = 'Year-long pilot on an upsell',
            StageName = 'Closed Won', CloseDate = Date.today(), Type = 'Upsell');
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Pilot_Order_Form');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Pilot',
            'Value_Basis' => 'Annual',
            'License_Fees' => 50000,
            'Recurring_Fees_Stated' => 50000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Type__c, Annual_Recurring_Revenue__c, Incremental_ARR__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Pilot', row.Type__c);
        System.assertEquals(50000, row.Annual_Recurring_Revenue__c, 'a 12-month pilot keeps its ARR');
        System.assertEquals(null, row.Incremental_ARR__c, 'not the total on an Upsell opportunity');
    }

    @isTest
    static void extractionJob_incrementIncludesACreditCommitmentItLeftOut() {
        // Oppenheimer re-read as an Upsell: the order form prices only its own 230 seats
        // and credits, so its fees are the increment - which must include the commitment.
        // On a mid-term upsell the commitment "for the Initial Subscription Period" is a
        // credit purchase aside from the seats: it counts as it stands, not x 12/9.5.
        Opportunity opp = new Opportunity(Name = 'Upsell order form with a term credit commitment',
            StageName = 'Closed Won', CloseDate = Date.today(), Type = 'Upsell');
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Order_Form');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Upsell',
            'Contract_Start_Date' => '2026-12-15',
            'Contract_End_Date' => '2027-09-28',
            'Contract_Length_Months' => 9.5,
            'Value_Basis' => 'Annual',
            'Seats_Added' => 230,
            'License_Fees' => 345000,
            'Incremental_Recurring_Fees' => 345000,
            'Total_Contract_Value' => 901575,
            'Credit_Commit' => true,
            'Credits_Purchased' => 34564765,
            'Credits_Period' => 'contract',
            'Line_Items' => new List<Object>{
                new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'Platform Fee', 'quantity' => 230,
                    'amount' => 273125, 'basis' => 'Term', 'quote' => 'Platform Fee: ... a total of USD $273,125' },
                new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment',
                    'quantity' => 34564765, 'amount' => 628450, 'basis' => 'Term', 'period' => 'contract',
                    'quote' => 'Credit Commitment: USD $628,450 for the Initial Subscription Period' } }
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Type__c, Incremental_ARR__c, Credit_Commit_Fee__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals('Upsell', row.Type__c);
        System.assertEquals(628450, row.Credit_Commit_Fee__c, 'as it stands - not 628,450 x 12/9.5 = 793,831.58');
        System.assertEquals(973450, row.Incremental_ARR__c,
            'the increment = the platform fee 345,000 + the credit commitment 628,450');
        System.assert(row.Extract_Evidence__c.contains('which the stated fees left out'), row.Extract_Evidence__c);
        System.assert(row.Extract_Evidence__c.contains('counts as it stands'), row.Extract_Evidence__c);
    }

    @isTest
    static void withCommitCounted_creditCommitmentsAreAlwaysArr() {
        // (figure, commitment a year, licence + hosting + other fees a year, lines a year, lines price credits, own paper)
        System.assertEquals(1138831.58, OrderFormExtractionJob.withCommitCounted(345000, 793831.58, 345000, 1138831.58, true, true),
            'Oppenheimer: the platform fee alone');
        System.assertEquals(1138831.58, OrderFormExtractionJob.withCommitCounted(345000, 793831.58, 345000, null, false, true),
            'no lines: still added');
        System.assertEquals(420414, OrderFormExtractionJob.withCommitCounted(100000, 320414, 100000, null, false, false),
            'an amendment\'s increment that is exactly its licence fee');
        System.assertEquals(null, OrderFormExtractionJob.withCommitCounted(755000, 410000, 345000, 755000, true, true),
            'the lines price the credits and add up to the total: already counted');
        System.assertEquals(null, OrderFormExtractionJob.withCommitCounted(184000, 840000, 100000, null, false, true),
            'a figure that does not add up is left for the split check');
        System.assertEquals(420414, OrderFormExtractionJob.withCommitCounted(100000, 320414, 0, null, false, true),
            'no licence read: a figure below the commitment cannot include it');
        System.assertEquals(null, OrderFormExtractionJob.withCommitCounted(100000, 320414, 0, null, false, false),
            'not guessed on an amendment');
        System.assertEquals(null, OrderFormExtractionJob.withCommitCounted(80000, 80000, 0, null, false, true),
            'the figure is the commitment');
        System.assertEquals(46000, OrderFormExtractionJob.withCommitCounted(null, 46000, 0, null, false, true),
            'credits only: the commitment is the recurring fee');
        System.assertEquals(null, OrderFormExtractionJob.withCommitCounted(null, 46000, 0, null, false, false));
        System.assertEquals(null, OrderFormExtractionJob.withCommitCounted(345000, null, 345000, null, false, true));
    }

    // ===== Structured outputs (OrderFormOutputSchema) =====

    @isTest
    static void extractionJob_structuredOutput_sendsTheSchemaAndReadsTheReplyBack() {
        Opportunity opp = new Opportunity(Name = 'Structured read', StageName = 'Closed Won', CloseDate = Date.today(),
            Type = 'New Business');
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Order_Form');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponseRaw(new Map<String, Object>{
            '_format' => 'structured-v1',
            '_is_amendment' => false,
            'Documents' => new List<Object>{ new Map<String, Object>{ 'file' => 'FILE 1 (CURRENT DEAL): signed__Order_Form',
                'group' => 'Current', 'class' => 'Order Form', 'components' => new List<Object>{ 'Order Form' } } },
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-01-01',
            'Contract_End_Date' => '',
            'Contract_Length_Months' => '12',
            'Value_Basis' => 'Annual',
            'Seat_Licenses' => '20',
            'License_Fees' => '120,000',
            'Recurring_Fees_Stated' => '120000',
            'Total_Contract_Value' => '120000',
            'ELA' => 'false',
            'Paid_Trial' => '',
            'Renewal_Terms' => 'Auto-renew (30-day)',
            'Special_Terms' => '',
            'Line_Items' => new List<Object>(),
            'Sub_Processor_List' => new List<Object>(),
            'Sub_Processor_List_Note' => 'By reference: https://rogo.ai/subprocessors',
            'Issues' => new List<Object>(),
            'Extract_Evidence' => new List<Object>{
                new Map<String, Object>{ 'field' => 'License_Fees', 'clause' => 'Fees',
                    'quote' => 'Platform Fee: USD $120,000 per year', 'note' => '' },
                new Map<String, Object>{ 'field' => 'Renewal_Terms', 'clause' => 'Term',
                    'quote' => 'non-renewal at least thirty (30) days', 'note' => '' }
            }
        });

        OrderFormExtractionJob.structuredOverride = true;
        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        System.assert(mock.lastBody.contains('"output_config"') && mock.lastBody.contains('"json_schema"'),
            'the schema is sent');
        System.assert(mock.lastBody.contains('The reply format is enforced by a schema'), 'and the format instruction');
        Order_Form_Extraction__c row = [
            SELECT Extraction_Status__c, License_Fees__c, Seat_Licenses__c, Annual_Recurring_Revenue__c, Renewal_Terms__c,
                   Sub_Processor_List__c, Extract_Evidence__c, Special_Terms__c, Contract_End_Date__c, Model__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(120000, row.License_Fees__c);
        System.assertEquals(20, row.Seat_Licenses__c);
        System.assertEquals(120000, row.Annual_Recurring_Revenue__c);
        System.assertEquals('Auto-renew (30-day)', row.Renewal_Terms__c);
        System.assertEquals(null, row.Special_Terms__c, '"" is null');
        System.assertNotEquals(null, row.Contract_End_Date__c, 'derived from the start and the term, as before');
        System.assert(row.Sub_Processor_List__c.contains('By reference'), row.Sub_Processor_List__c);
        System.assert(row.Extract_Evidence__c.contains('Platform Fee: USD $120,000 per year'), row.Extract_Evidence__c);
        System.assert(row.Model__c.endsWith('(structured)'), row.Model__c);
    }

    @isTest
    static void extractionJob_freeJsonByDefault() {
        Opportunity opp = insertOpp('Free JSON read', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__Order_Form');
        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business', 'License_Fees' => 1000 });
        OrderFormExtractionJob.structuredOverride = false;
        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();
        System.assert(!mock.lastBody.contains('"output_config"'), 'no schema when it is off');
        System.assertEquals(1000, [SELECT License_Fees__c FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1]
            .License_Fees__c);
    }

    @isTest
    static void structuredTrial_savesANonCurrentRead() {
        Opportunity opp = insertOpp('Trial read', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__Order_Form');
        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business', 'License_Fees' => 1000 });
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        System.enqueueJob(new OrderFormStructuredTrial(new List<Id>{ opp.Id }));
        Test.stopTest();
        Order_Form_Extraction__c row = [SELECT Is_Current__c, Model__c, License_Fees__c FROM Order_Form_Extraction__c
                                        WHERE Opportunity__c = :opp.Id];
        System.assertEquals(false, row.Is_Current__c, 'a trial read never becomes current');
        System.assert(row.Model__c.contains(OrderFormStructuredTrial.TAG_FREE), row.Model__c);
        System.assertEquals(null, OrderFormExtractionJob.structuredOverride, 'the switch is put back');
    }

    // ===== Multi-year: terminal ARR (TD's CIB expansion, OFE-05306) =====

    private static List<Object> tdRamp() {
        return new List<Object>{
            new Map<String, Object>{ 'effective_date' => '2027-12-30', 'seats' => 1429,
                'platform_fee_annual' => 1634776, 'credit_commit_annual' => 2928000 },
            new Map<String, Object>{ 'effective_date' => '2026-12-30', 'seats' => 1365,
                'platform_fee_annual' => 1571900, 'credit_commit_annual' => 2488800 },
            new Map<String, Object>{ 'effective_date' => '2027-04-01', 'seats' => 1429,
                'platform_fee_annual' => null, 'credit_commit_annual' => null }
        };
    }

    private static Map<String, Object> tdPaper() {
        return new Map<String, Object>{
            'Type' => 'New Business', 'Contract_Start_Date' => '2026-12-30', 'Contract_End_Date' => '2028-12-29',
            'Contract_Length_Months' => 24, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 1429,
            'License_Fees' => 1571900, 'Credit_Commit_Fee' => 2488800, 'Recurring_Fees_Stated' => 4160700,
            'Total_Contract_Value' => 8670576, 'Ramp_Schedule' => tdRamp()
        };
    }

    @isTest
    static void rampStepUp_yearOneToTheLastPhase() {
        List<String> how = new List<String>();
        Decimal up = OrderFormExtractionJob.rampStepUp(JSON.serialize(tdRamp()), Date.newInstance(2026, 12, 30),
            1571900, 2488800, how);
        System.assertEquals(502076, up, '(1,634,776 - 1,571,900) + (2,928,000 - 2,488,800)');
        System.assertEquals(2, how.size(), how);

        // Year one not among the phases: the licence fee given is year one.
        List<Object> laterOnly = new List<Object>{
            new Map<String, Object>{ 'effective_date' => '2026-12-30', 'seats' => 1365 },
            new Map<String, Object>{ 'effective_date' => '2027-12-30', 'platform_fee_annual' => 1634776 }
        };
        System.assertEquals(62876, OrderFormExtractionJob.rampStepUp(JSON.serialize(laterOnly),
            Date.newInstance(2026, 12, 30), 1571900, null, new List<String>()));
        // Seats only, or fees that do not change: nothing.
        List<Object> flat = new List<Object>{
            new Map<String, Object>{ 'effective_date' => '2026-01-01', 'platform_fee_annual' => 100000 },
            new Map<String, Object>{ 'effective_date' => '2027-01-01', 'platform_fee_annual' => 100000 }
        };
        System.assertEquals(null, OrderFormExtractionJob.rampStepUp(JSON.serialize(flat), Date.newInstance(2026, 1, 1),
            100000, null, new List<String>()));
        System.assertEquals(null, OrderFormExtractionJob.rampStepUp(null, null, 1, 1, new List<String>()));

        System.assert(OrderFormExtractionJob.isMultiYear(new Order_Form_Extraction__c(Contract_Length_Months__c = 24)));
        System.assert(!OrderFormExtractionJob.isMultiYear(new Order_Form_Extraction__c(Contract_Length_Months__c = 12)));
        System.assert(OrderFormExtractionJob.isMultiYear(new Order_Form_Extraction__c(
            Contract_Start_Date__c = Date.newInstance(2026, 1, 1), Contract_End_Date__c = Date.newInstance(2027, 12, 31))));
    }

    @isTest
    static void extractionJob_multiYearArrIsTerminal() {
        Opportunity opp = new Opportunity(Name = 'Two-year ramp', StageName = 'Closed Won', CloseDate = Date.today(),
            Type = 'New Business');
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__Order_Form');
        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(tdPaper());
        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();
        Order_Form_Extraction__c row = [SELECT Annual_Recurring_Revenue__c, Incremental_ARR__c, Extract_Evidence__c
                                        FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1];
        System.assertEquals(4662776, row.Annual_Recurring_Revenue__c, 'the fees in force in the last phase, not year one');
        System.assertEquals(4662776, row.Incremental_ARR__c);
        System.assert(row.Extract_Evidence__c.contains('Terminal ARR'), row.Extract_Evidence__c);
    }

    @isTest
    static void arrRederive_fromTheStoredReply() {
        Opportunity opp = new Opportunity(Name = 'Old two-year read', StageName = 'Closed Won', CloseDate = Date.today(),
            Type = 'New Business');
        insertOppSafely(opp);
        Order_Form_Extraction__c old = new Order_Form_Extraction__c(Opportunity__c = opp.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Contract_Length_Months__c = 24,
            Annual_Recurring_Revenue__c = 4160700, Incremental_ARR__c = 4160700,
            Raw_Response__c = makeAnthropicResponse(tdPaper()));
        insert old;
        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(true), 5);
        Test.stopTest();
        Order_Form_Extraction__c after = [SELECT Annual_Recurring_Revenue__c, Incremental_ARR__c, Extract_Evidence__c
                                          FROM Order_Form_Extraction__c WHERE Id = :old.Id];
        System.assertEquals(4662776, after.Annual_Recurring_Revenue__c);
        System.assertEquals(4662776, after.Incremental_ARR__c);
        System.assert(after.Extract_Evidence__c.contains('Terminal ARR'), after.Extract_Evidence__c);
        ContentVersion report = [SELECT Title, VersionData FROM ContentVersion
                                 WHERE Title LIKE 'ARR re-derivation report%' LIMIT 1];
        System.assert(report.Title.contains('(written)'), report.Title);
        System.assert(report.VersionData.toString().contains('Annual_Recurring_Revenue,4160700'), report.VersionData.toString());
    }

    // ===== The ARR the row states: TD, Oppenheimer IBD, William Blair (16 Dec 2026) =====

    // TD as it is on file (OFE-05306): an Upsell that restates the contract, with each
    // contract year on its own lines and the hosting line the stated fees include.
    private static Map<String, Object> tdUpsellPaper() {
        Map<String, Object> paper = tdPaper();
        paper.put('Type', 'Upsell');
        paper.put('Line_Items', new List<Object>{
            new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'Platform Fee Contract Year 1',
                'quantity' => 1429, 'amount' => 1571900, 'basis' => 'Annual', 'period' => 'year' },
            new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'Platform Fee Contract Year 2',
                'quantity' => 1429, 'amount' => 1634776, 'basis' => 'Annual', 'period' => 'year', 'change' => 'Total' },
            new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment Contract Year 1',
                'quantity' => 124440000, 'amount' => 2488800, 'basis' => 'Annual', 'period' => 'year' },
            new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment Contract Year 2',
                'quantity' => 146400000, 'amount' => 2928000, 'basis' => 'Annual', 'period' => 'year' },
            new Map<String, Object>{ 'product' => 'Hosting', 'label' => 'Hosting Fee', 'quantity' => 1,
                'amount' => 100000, 'basis' => 'Annual', 'period' => 'year',
                'quote' => 'Hosting Fee: USD $100,000.00 per Contract Year for a single-tenant deployment of the Platform' } });
        return paper;
    }

    // An Upsell opportunity on a base deal whose paper on file has this ARR and these seats.
    private static Opportunity upsellOn(String name, Decimal priorArr, Decimal priorSeats) {
        Opportunity baseOpp = insertOpp(name + ' base', 'Closed Won');
        insert new Order_Form_Extraction__c(Opportunity__c = baseOpp.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Extracted_At__c = System.now().addDays(-90), Type__c = 'New Business',
            Annual_Recurring_Revenue__c = priorArr, Seat_Licenses__c = priorSeats);
        Opportunity up = new Opportunity(Name = name, StageName = '5 - Contracting', CloseDate = Date.today(),
            Type = 'Upsell', Base_Opportunity__c = baseOpp.Id);
        insert up;
        return up;
    }

    @isTest
    static void terminalFrom_placesTheStatedFeesAgainstThePhases() {
        OrderFormExtractionJob.RampRead td = OrderFormExtractionJob.readRamp(JSON.serialize(tdRamp()),
            Date.newInstance(2026, 12, 30), 1571900, 2488800);
        System.assertEquals(4060700, td.startSum);
        System.assertEquals(4562776, td.endSum);
        System.assertEquals(502076, td.stepUp);
        System.assertEquals(8623476, td.phaseTotal, 'the two phases that state fees');
        System.assertEquals('2027-12-30', td.fromDate);

        // Year one with the hosting fee the phases do not list: the step-up is added.
        OrderFormExtractionJob.TerminalRead t = OrderFormExtractionJob.terminalFrom(4160700, td, 100000);
        System.assertEquals('start', t.reading);
        System.assertEquals(4662776, t.arr);
        System.assertEquals(4160700, t.yearOne);
        // Already the last phase's run rate: left as stated.
        t = OrderFormExtractionJob.terminalFrom(4662776, td, 100000);
        System.assertEquals('end', t.reading);
        System.assertEquals(4662776, t.arr);
        System.assertEquals(4160700, t.yearOne);

        // Truist: "TOTAL $2,017,942.50" is both years added together.
        OrderFormExtractionJob.RampRead truist = OrderFormExtractionJob.readRamp(JSON.serialize(new List<Object>{
            new Map<String, Object>{ 'effective_date' => '2025-12-31', 'seats' => 650, 'platform_fee_annual' => 900742.50 },
            new Map<String, Object>{ 'effective_date' => '2026-12-31', 'seats' => 650, 'platform_fee_annual' => 1116000 } }),
            Date.newInstance(2025, 12, 31), 900742.50, null);
        t = OrderFormExtractionJob.terminalFrom(2017942.50, truist, 0);
        System.assertEquals('term', t.reading);
        System.assertEquals(1116000, t.arr, 'the last year, not both years plus the step-up');
        System.assertEquals(900742.50, t.yearOne);
        // The years' average.
        t = OrderFormExtractionJob.terminalFrom(1008371.25, truist, 0);
        System.assertEquals('mean', t.reading);
        System.assertEquals(1116000, t.arr);
        // A figure the phases do not explain is left alone.
        System.assertEquals(null, OrderFormExtractionJob.terminalFrom(3500000, truist, 0));
        // A step that equals the fixed fees: year one with them, or the last year without - not told apart.
        System.assertEquals(null, OrderFormExtractionJob.terminalFrom(1116000, truist, 215257.50));
    }

    @isTest
    static void extractionJob_upsellTerminalArrHostingAndIncrement() {
        // TD: ARR is the terminal run rate, the hosting fee is filled from its line, and the
        // increment is that ARR less the pilot's $310,000.
        Opportunity up = upsellOn('TD CIB expansion', 310000, 100);
        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(tdUpsellPaper()));
        Test.stopTest();

        System.assertEquals('Upsell', row.Type__c);
        System.assertEquals(4662776, row.Annual_Recurring_Revenue__c, 'the terminal run rate, not contract year 1');
        System.assertEquals(4662776, row.Resulting_ARR__c);
        System.assertEquals(310000, row.Base_ARR__c);
        System.assertEquals(4352776, row.Incremental_ARR__c, '4,662,776 - 310,000');
        System.assertEquals(100000, row.Platform_Connection_Fee__c, 'the hosting line the stated fees include');
        System.assertEquals(8670576, row.Total_Contract_Value__c, 'as stated');
        System.assertEquals(false, row.Lines_Mismatch__c, 'each contract year on its own lines is not a misread');
        System.assert(row.Extract_Evidence__c.contains('terminal run rate from 2027-12-30'), row.Extract_Evidence__c);
        System.assert(row.Extract_Evidence__c.contains('contract year 1 is 4160700'), row.Extract_Evidence__c);
        System.assert(row.Extract_Evidence__c.contains('prices each contract year on its own lines'), row.Extract_Evidence__c);
        System.assert(!row.Extract_Evidence__c.contains('exceed the itemization'), row.Extract_Evidence__c);
        Map<String, Object> evidence = (Map<String, Object>) JSON.deserializeUntyped(row.Extract_Evidence__c);
        System.assert(evidence.containsKey('Annual_Recurring_Revenue'), 'the rule is shown on the ARR: ' + evidence.keySet());
        System.assert(evidence.containsKey('Platform_Connection_Fee'), evidence.keySet());
    }

    @isTest
    static void extractionJob_multiYearTotalOfEveryYearAndSeatOnlyPhases() {
        Opportunity opp = new Opportunity(Name = 'Two years in one total', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'New Business');
        insertOppSafely(opp);
        // Truist: the stated total adds both contract years together.
        Order_Form_Extraction__c both = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Contract_Start_Date' => '2025-12-31', 'Contract_End_Date' => '2027-12-30',
                'Contract_Length_Months' => 24, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 650,
                'License_Fees' => 900742.50, 'Recurring_Fees_Stated' => 2016742.50, 'Total_Contract_Value' => 2016742.50,
                'Ramp_Schedule' => new List<Object>{
                    new Map<String, Object>{ 'effective_date' => '2025-12-31', 'seats' => 650, 'platform_fee_annual' => 900742.50 },
                    new Map<String, Object>{ 'effective_date' => '2026-12-31', 'seats' => 650, 'platform_fee_annual' => 1116000 } },
                'Line_Items' => new List<Object>{
                    new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'User Licenses - Year 1', 'quantity' => 650,
                        'amount' => 900742.50, 'basis' => 'Annual', 'period' => 'year' },
                    new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'User Licenses - Year 2', 'quantity' => 650,
                        'amount' => 1116000, 'basis' => 'Annual', 'period' => 'year' } } }));
        System.assertEquals(1116000, both.Annual_Recurring_Revenue__c, 'the last year\'s fees, not both years');
        System.assertEquals(1116000, both.Incremental_ARR__c);
        System.assertEquals(false, both.Lines_Mismatch__c);
        System.assert(both.Extract_Evidence__c.contains('every contract year added together'), both.Extract_Evidence__c);

        // Raymond James: later phases that only add seats change no fee - ARR as stated.
        Order_Form_Extraction__c seatsOnly = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Contract_Start_Date' => '2026-08-28', 'Contract_End_Date' => '2028-08-27',
                'Contract_Length_Months' => 24, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 750,
                'License_Fees' => 750000, 'Credit_Commit_Fee' => 750000, 'Recurring_Fees_Stated' => 1500000,
                'Ramp_Schedule' => new List<Object>{
                    new Map<String, Object>{ 'effective_date' => '2026-08-28', 'seats' => 250 },
                    new Map<String, Object>{ 'effective_date' => '2026-09-28', 'seats' => 500 },
                    new Map<String, Object>{ 'effective_date' => '2026-10-28', 'seats' => 750 } } }));
        System.assertEquals(1500000, seatsOnly.Annual_Recurring_Revenue__c);
        System.assert(seatsOnly.Extract_Evidence__c == null || !seatsOnly.Extract_Evidence__c.contains('Terminal ARR'),
            seatsOnly.Extract_Evidence__c);

        // Stated fees that fit neither end of the phases: left as stated and marked.
        Order_Form_Extraction__c neither = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Contract_Start_Date' => '2026-01-01', 'Contract_End_Date' => '2027-12-31',
                'Contract_Length_Months' => 24, 'Value_Basis' => 'Annual',
                'License_Fees' => 100000, 'Recurring_Fees_Stated' => 400000,
                'Ramp_Schedule' => new List<Object>{
                    new Map<String, Object>{ 'effective_date' => '2026-01-01', 'seats' => 10, 'platform_fee_annual' => 100000 },
                    new Map<String, Object>{ 'effective_date' => '2027-01-01', 'seats' => 10, 'platform_fee_annual' => 120000 } } }));
        System.assertEquals(400000, neither.Annual_Recurring_Revenue__c);
        System.assert(neither.Extract_Evidence__c.contains('terminal ARR not derived'), neither.Extract_Evidence__c);
    }

    // Oppenheimer IBD (OFE-05297) as its reply reads: a New Business order form for 230 users.
    private static Map<String, Object> ownOrderFormPaper() {
        return new Map<String, Object>{
            'Type' => 'New Business', 'Contract_Start_Date' => '2026-12-15', 'Contract_End_Date' => '2027-09-28',
            'Contract_Length_Months' => 9.5, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 230,
            'License_Fees' => 345000, 'Total_Contract_Value' => 901575,
            'Credit_Commit' => true, 'Credits_Purchased' => 34564765, 'Credits_Period' => 'contract',
            'Line_Items' => new List<Object>{
                new Map<String, Object>{ 'product' => 'Rogo Seats', 'label' => 'Platform Fee', 'quantity' => 230,
                    'amount' => 273125, 'basis' => 'Term', 'quote' => 'Platform Fee: USD $345,000 per year for the 230 '
                        + 'Committed Users, prorated for the Initial Subscription Period for a total of USD $273,125' },
                new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment',
                    'quantity' => 34564765, 'amount' => 628450, 'basis' => 'Term', 'period' => 'contract',
                    'quote' => 'Credit Commitment: USD $628,450 for the Initial Subscription Period' } } };
    }

    @isTest
    static void extractionJob_ownOrderFormOnAnUpsellOppIsAllIncrement() {
        // The deal closed on an Upsell opportunity with a NEW contract of its own, which
        // already holds the deal's booked figures. They are not a position before it.
        Account a = new Account(Name = 'Own Order Form Co');
        insert a;
        Contract c = new Contract(AccountId = a.Id, Status = 'Draft', StartDate = Date.today(), ContractTerm = 12,
            ARR__c = 1063307, Seat_Licenses__c = 208);
        insert c;
        Opportunity opp = new Opportunity(Name = 'Wall to wall IBD', StageName = 'Closed Won', CloseDate = Date.today(),
            AccountId = a.Id, Type = 'Upsell', ContractId = c.Id);
        insertOppSafely(opp);
        Test.setCreatedDate(opp.Id, System.now().addDays(-45));   // the opportunity predates its contract
        Opportunity loaded = [SELECT Id, CreatedDate, ContractId, Base_Opportunity__c, Base_Opportunity__r.ContractId
                              FROM Opportunity WHERE Id = :opp.Id];
        System.assert(OrderFormExtractionJob.isDealsOwnContract(loaded, OrderFormExtractionJob.loadGoverningContract(loaded)),
            'made after the opportunity, with no other won deal on it');

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(ownOrderFormPaper()));
        Test.stopTest();

        System.assertEquals('Upsell', row.Type__c, 'the opportunity\'s Type');
        System.assertEquals('New Business', row.Model_Type__c, 'the paper\'s own reading');
        System.assertEquals(628450, row.Credit_Commit_Fee__c,
            'a credit purchase on a mid-term upsell counts as it stands - not 628,450 x 12/9.5');
        System.assertEquals(973450, row.Annual_Recurring_Revenue__c,
            'the platform fee 345,000 + the credit commitment 628,450: what the deal is booked at');
        System.assertEquals(row.Annual_Recurring_Revenue__c, row.Incremental_ARR__c,
            'an order form of its own: all of it is the increase, not ARR - the new contract\'s 1,063,307');
        System.assertEquals(null, row.Base_ARR__c);
        System.assertEquals(230, row.Seats_Added__c);
        System.assertEquals(230, row.Resulting_Seats__c);
        System.assertEquals(901575, row.Total_Contract_Value__c);
        System.assertEquals(false, row.Lines_Mismatch__c);
        System.assert(row.Extract_Evidence__c.contains(OrderFormExtractionJob.OWN_ORDER_FORM), row.Extract_Evidence__c);
        System.assert(row.Extract_Evidence__c.contains('which the stated fees left out'), row.Extract_Evidence__c);
    }

    @isTest
    static void extractionJob_contractOlderThanTheUpsellIsItsPriorPosition() {
        // The same paper on an Upsell whose contract was there before it: that contract's
        // ARR is the prior position, and the paper's total restates it.
        Account a = new Account(Name = 'Standing Contract Co');
        insert a;
        Contract c = new Contract(AccountId = a.Id, Status = 'Draft', StartDate = Date.today().addDays(-200), ContractTerm = 12,
            ARR__c = 500000, Seat_Licenses__c = 100);
        insert c;
        Test.setCreatedDate(c.Id, System.now().addDays(-200));
        Opportunity opp = new Opportunity(Name = 'Expansion on a standing contract', StageName = '5 - Contracting',
            CloseDate = Date.today(), AccountId = a.Id, Type = 'Upsell', ContractId = c.Id);
        insert opp;

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual', 'Seat_Licenses' => 150,
                'License_Fees' => 600000, 'Recurring_Fees_Stated' => 600000 }));
        Test.stopTest();

        System.assertEquals(600000, row.Annual_Recurring_Revenue__c);
        System.assertEquals(500000, row.Base_ARR__c);
        System.assertEquals(100000, row.Incremental_ARR__c, '600,000 - the standing contract\'s 500,000');
        System.assertEquals(50, row.Seats_Added__c);
        System.assert(!row.Extract_Evidence__c.contains(OrderFormExtractionJob.OWN_ORDER_FORM), row.Extract_Evidence__c);
    }

    @isTest
    static void extractionJob_restatingPaperStatesTheContractsSeats() {
        // William Blair (OFE-05317): the paper restates the contract - $3.53M against $1M -
        // at 900 users where the prior paper had 1,000. 900 is the contract's seat count,
        // not 900 more (1,900).
        Opportunity up = upsellOn('William Blair Renewal Upsell', 1000000, 1000);
        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Renewal', 'Value_Basis' => 'Annual', 'Contract_Length_Months' => 12, 'Seat_Licenses' => 900,
                'License_Fees' => 500000, 'Credit_Commit_Fee' => 3030000, 'Platform_Connection_Fee' => 0,
                'Recurring_Fees_Stated' => 3530000, 'Total_Contract_Value' => 3530000 }));
        // An amendment keeps the rule for a schedule of its own, whatever its total.
        Order_Form_Extraction__c rider = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', '_is_amendment' => true, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 900,
                'Recurring_Fees_Stated' => 3530000 }));
        Test.stopTest();

        System.assertEquals('Upsell', row.Type__c);
        System.assertEquals('Renewal', row.Model_Type__c);
        System.assertEquals(3530000, row.Annual_Recurring_Revenue__c);
        System.assertEquals(1000000, row.Base_ARR__c);
        System.assertEquals(2530000, row.Incremental_ARR__c);
        System.assertEquals(0, row.Seats_Added__c, 'none added on top');
        System.assertEquals(900, row.Resulting_Seats__c, 'not 1,000 + 900');
        System.assertEquals(900, row.Seat_Licenses__c);
        System.assert(row.Extract_Evidence__c.contains(OrderFormExtractionJob.RESTATES_SEATS), row.Extract_Evidence__c);

        System.assertEquals(2530000, rider.Incremental_ARR__c);
        System.assertEquals(900, rider.Seats_Added__c, 'amendment rows are untouched');
        System.assertEquals(1900, rider.Resulting_Seats__c);
    }

    @isTest
    static void extractionJob_commitmentNotAddedWhenTcvIsTheFeesAlone() {
        Opportunity opp = new Opportunity(Name = 'Commitment inside the fee', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'New Business');
        insertOppSafely(opp);
        Map<String, Object> paper = new Map<String, Object>{
            'Type' => 'New Business', 'Contract_Length_Months' => 12, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 10,
            'License_Fees' => 100000, 'Credit_Commit_Fee' => 40000, 'Recurring_Fees_Stated' => 100000,
            'Total_Contract_Value' => 100000 };
        // The total contract value over the term is the licence fee alone: nothing is added.
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(paper));
        System.assertEquals(100000, row.Annual_Recurring_Revenue__c, 'left as stated');
        System.assert(row.Extract_Evidence__c.contains('not added: the total contract value'), row.Extract_Evidence__c);

        // A total contract value that carries the commitment: added, as before.
        paper.put('Total_Contract_Value', 140000);
        row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), makeAnthropicResponse(paper));
        System.assertEquals(140000, row.Annual_Recurring_Revenue__c);
        System.assert(row.Extract_Evidence__c.contains('which the stated fees left out'), row.Extract_Evidence__c);

        // No total contract value to check against: added, as before.
        paper.remove('Total_Contract_Value');
        row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), makeAnthropicResponse(paper));
        System.assertEquals(140000, row.Annual_Recurring_Revenue__c);
    }

    @isTest
    static void hostingFee_filledOnlyWhereTheStatedFeesReconcile() {
        Opportunity opp = new Opportunity(Name = 'Hosting in the total', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'New Business');
        insertOppSafely(opp);
        // Raymond James: no hosting line read, but the stated fees' own quote names the fee.
        Map<String, Object> paper = new Map<String, Object>{
            'Type' => 'New Business', 'Contract_Length_Months' => 12, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 750,
            'License_Fees' => 750000, 'Credit_Commit_Fee' => 750000, 'Recurring_Fees_Stated' => 1530000,
            'Extract_Evidence' => new Map<String, Object>{ 'Recurring_Fees_Stated' => new Map<String, Object>{
                'quote' => 'Platform Fee $750,000.00 per year + Credit Commitment $750,000.00 per year + Single-Tenant '
                    + 'Hosting Fee $30,000.00', 'clause' => 'Fee Summary' } } };
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(paper));
        System.assertEquals(30000, row.Platform_Connection_Fee__c, '1,530,000 - 750,000 - 750,000');
        System.assertEquals(1530000, row.Annual_Recurring_Revenue__c, 'unchanged');
        System.assert(!row.Extract_Evidence__c.contains('exceed the itemization'), row.Extract_Evidence__c);

        // No line and no hosting clause: not guessed - the gap is marked instead.
        paper.put('Extract_Evidence', new Map<String, Object>{ 'Recurring_Fees_Stated' => new Map<String, Object>{
            'quote' => 'Total annual fees $1,530,000.00', 'clause' => 'Fee Summary' } });
        row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), makeAnthropicResponse(paper));
        System.assertEquals(null, row.Platform_Connection_Fee__c);
        System.assert(row.Extract_Evidence__c.contains('the stated fees exceed the itemization by 30000'),
            row.Extract_Evidence__c);

        // Hosting priced on a line for each contract year: the lines do not reconcile, so
        // the fee is not filled with both years' hosting.
        paper.put('Line_Items', new List<Object>{
            new Map<String, Object>{ 'product' => 'Hosting', 'label' => 'Hosting Fee Year 1', 'amount' => 30000, 'basis' => 'Annual' },
            new Map<String, Object>{ 'product' => 'Hosting', 'label' => 'Hosting Fee Year 2', 'amount' => 30000, 'basis' => 'Annual' } });
        row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), makeAnthropicResponse(paper));
        System.assertEquals(null, row.Platform_Connection_Fee__c);
    }

    @isTest
    static void renewalUpsellSplit_defaultedIncrementIsNotAStatedOne() {
        // An upsell on an order form of its own was given its whole ARR as the increase
        // (no prior position found). Sold with a renewal on one paper, the split decides.
        Account a = new Account(Name = 'Pair E');
        insert a;
        Opportunity ren = pairOpp(a.Id, 'Renewal', 5, 45000);
        Opportunity up = pairOpp(a.Id, 'Upsell', 5, 21000);
        pairRow(ren, 66000, 45000, 21000);
        Order_Form_Extraction__c upRow = insertExtraction(up.Id, new Map<String, Object>{
            'Type__c' => 'Upsell', 'Is_Current__c' => true, 'Extraction_Status__c' => 'Incomplete',
            'Annual_Recurring_Revenue__c' => 66000, 'Incremental_ARR__c' => 66000,
            'Extract_Evidence__c' => JSON.serialize(new Map<String, Object>{ 'Incremental_ARR' => new Map<String, Object>{
                'clause' => 'Computed by extractor', 'derived' => OrderFormExtractionJob.OWN_ORDER_FORM + ': ...' } }) });

        Test.startTest();
        RenewalUpsellSplit.applyForOpportunities(new Set<Id>{ ren.Id });
        Test.stopTest();

        System.assertEquals(21000, [SELECT Incremental_ARR__c FROM Order_Form_Extraction__c WHERE Id = :upRow.Id].Incremental_ARR__c,
            'the renewal paper\'s 66,000 less the 45,000 the renewal booked');
    }

    @isTest
    static void arrRederive_changesOnlyWhatTheRulesChange() {
        // A: saved against a prior ARR of 310,000; the base deal's paper has since been
        //    re-read at 400,000. The increment moves with the paper's own ARR only.
        Opportunity upA = upsellOn('Rederive pinned', 400000, 100);
        Order_Form_Extraction__c a = new Order_Form_Extraction__c(Opportunity__c = upA.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Contract_Length_Months__c = 24, Annual_Recurring_Revenue__c = 4160700, Resulting_ARR__c = 4160700,
            Base_ARR__c = 310000, Incremental_ARR__c = 3850700, Seat_Licenses__c = 1429, Seats_Added__c = 1329,
            Resulting_Seats__c = 1429, Lines_Mismatch__c = true, Raw_Response__c = makeAnthropicResponse(tdUpsellPaper()));
        // B: saved with no prior ARR; one is findable today. Listed for a re-extract.
        Opportunity upB = upsellOn('Rederive base found today', 400000, 100);
        Order_Form_Extraction__c b = new Order_Form_Extraction__c(Opportunity__c = upB.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Annual_Recurring_Revenue__c = 150000, Resulting_ARR__c = 150000,
            Raw_Response__c = makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Recurring_Fees_Stated' => 150000 }));
        // C: a renewal whose increment the renewal + upsell split set. The ARR becomes the
        //    terminal run rate; the split's increment is not recomputed against the base.
        Opportunity renC = new Opportunity(Name = 'Rederive split renewal', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'Renewal', Annual_Recurring_Revenue__c = 55000);
        insertOppSafely(renC);
        Order_Form_Extraction__c c = new Order_Form_Extraction__c(Opportunity__c = renC.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Renewal',
            Contract_Length_Months__c = 24, Annual_Recurring_Revenue__c = 81000, Base_ARR__c = 55000,
            Incremental_ARR__c = 0, Derived_Fields__c = 'Incremental_ARR;' + RenewalUpsellSplit.MARK,
            Raw_Response__c = makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Renewal', 'Contract_Start_Date' => '2026-01-01', 'Contract_End_Date' => '2027-12-31',
                'Contract_Length_Months' => 24, 'Value_Basis' => 'Annual', 'License_Fees' => 81000,
                'Recurring_Fees_Stated' => 81000,
                'Ramp_Schedule' => new List<Object>{
                    new Map<String, Object>{ 'effective_date' => '2026-01-01', 'seats' => 9, 'platform_fee_annual' => 81000 },
                    new Map<String, Object>{ 'effective_date' => '2027-01-01', 'seats' => 9, 'platform_fee_annual' => 89000 } } }));
        insert new List<Order_Form_Extraction__c>{ a, b, c };

        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(true), 10);
        Test.stopTest();

        Map<Id, Order_Form_Extraction__c> after = new Map<Id, Order_Form_Extraction__c>([
            SELECT Annual_Recurring_Revenue__c, Resulting_ARR__c, Base_ARR__c, Incremental_ARR__c,
                   Platform_Connection_Fee__c, Seats_Added__c, Resulting_Seats__c, Lines_Mismatch__c, Extract_Evidence__c
            FROM Order_Form_Extraction__c WHERE Id IN :new List<Id>{ a.Id, b.Id, c.Id }]);
        Order_Form_Extraction__c ra = after.get(a.Id);
        System.assertEquals(4662776, ra.Annual_Recurring_Revenue__c);
        System.assertEquals(310000, ra.Base_ARR__c, 'the prior ARR it was saved against, not today\'s 400,000');
        System.assertEquals(4352776, ra.Incremental_ARR__c);
        System.assertEquals(100000, ra.Platform_Connection_Fee__c);
        System.assertEquals(false, ra.Lines_Mismatch__c);
        System.assertEquals(1329, ra.Seats_Added__c, 'seats are rewritten only where a seat rule applies');
        System.assert(ra.Extract_Evidence__c.contains('Terminal ARR'), ra.Extract_Evidence__c);

        Order_Form_Extraction__c rb = after.get(b.Id);
        System.assertEquals(150000, rb.Annual_Recurring_Revenue__c);
        System.assertEquals(null, rb.Incremental_ARR__c, 'not written: a re-extract decides');
        System.assertEquals(null, rb.Base_ARR__c);

        Order_Form_Extraction__c rc = after.get(c.Id);
        System.assertEquals(89000, rc.Annual_Recurring_Revenue__c);
        System.assertEquals(0, rc.Incremental_ARR__c, 'the split\'s increment is the split\'s');

        String report = [SELECT VersionData FROM ContentVersion WHERE Title LIKE 'ARR re-derivation report%' LIMIT 1]
            .VersionData.toString();
        System.assert(report.contains('re-extract to apply'), report);
        System.assert(report.contains('Platform_Connection_Fee,,100000'), report);
    }

    // ===== What the 16 Dec dry run got wrong: Gilder Gagnon, William Blair, Boxwood, Raymond James =====

    // William Blair's paper (OFE-05317): $3.53M a year at 900 users.
    private static Map<String, Object> williamBlairPaper() {
        return new Map<String, Object>{
            'Type' => 'Renewal', 'Value_Basis' => 'Annual', 'Contract_Length_Months' => 12, 'Seat_Licenses' => 900,
            'License_Fees' => 500000, 'Credit_Commit_Fee' => 3030000, 'Platform_Connection_Fee' => 0,
            'Recurring_Fees_Stated' => 3530000, 'Total_Contract_Value' => 3530000 };
    }

    private static Map<String, Object> computedNote(String text) {
        return new Map<String, Object>{ 'clause' => 'Computed by extractor', 'derived' => text };
    }

    @isTest
    static void extractionJob_upsellSoldWithARenewalIsNotAnOrderFormOfItsOwn() {
        // Gilder Gagnon (OFE-05213): the renewal (21,000, 7 seats) and its "Renewal Upsell"
        // (9,000, 3 seats) closed the same day on one paper of 30,000 and 10 seats. The
        // paper reads as New Business and the upsell has no base opportunity or contract -
        // but its 30,000 is not all the increase, nor its 10 seats all added.
        Account a = new Account(Name = 'Renewal And Upsell Co');
        insert a;
        pairOpp(a.Id, 'Renewal', 0, 21000);
        Opportunity up = new Opportunity(Name = 'Renewal Upsell - 3 Licenses', StageName = '5 - Contracting',
            CloseDate = Date.today(), AccountId = a.Id, Type = 'Upsell');
        insert up;

        Test.startTest();
        Opportunity soldWith = OrderFormExtractionJob.renewalSoldWith(OrderFormExtractionJob.loadParentOpp(up.Id));
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Contract_Length_Months' => 12, 'Value_Basis' => 'Annual', 'Seat_Licenses' => 10,
                'License_Fees' => 30000, 'Recurring_Fees_Stated' => 30000 }));
        Test.stopTest();

        System.assertNotEquals(null, soldWith, 'a renewal on the account closing within the split\'s window');
        System.assertEquals('Upsell', row.Type__c);
        System.assertEquals('New Business', row.Model_Type__c);
        System.assertEquals(30000, row.Annual_Recurring_Revenue__c);
        System.assertEquals(null, row.Incremental_ARR__c, 'left to the renewal + upsell split, not the whole paper');
        System.assertEquals(null, row.Seats_Added__c, 'the paper\'s 10 seats are not 10 added');
        System.assertEquals(10, row.Resulting_Seats__c);
        System.assert(row.Extract_Evidence__c.contains(OrderFormExtractionJob.SOLD_WITH_RENEWAL), row.Extract_Evidence__c);
        System.assert(!row.Extract_Evidence__c.contains(OrderFormExtractionJob.OWN_ORDER_FORM), row.Extract_Evidence__c);
        // No account, no close date: nothing to be sold with.
        System.assertEquals(null, OrderFormExtractionJob.renewalSoldWith(new Opportunity(CloseDate = Date.today())));
        System.assertEquals(null, OrderFormExtractionJob.renewalSoldWith(null));
    }

    @isTest
    static void renewalUpsellSplit_markSurvivesALongTagList() {
        // Boxwood (OFE-04337): the tag list was cut at 255 characters inside the split's
        // mark, and the split's increment was then taken for one the paper states.
        System.assert(RenewalUpsellSplit.setBySplit('Contract_End_Date;Incremental_ARR(renewal+'));
        System.assert(RenewalUpsellSplit.setBySplit(RenewalUpsellSplit.MARK));
        System.assert(!RenewalUpsellSplit.setBySplit('Incremental_ARR;Incremental_ARR(rounded)'),
            'the extractor\'s own tags are not the split\'s');
        System.assert(!RenewalUpsellSplit.setBySplit(null));
        System.assertEquals(null, RenewalUpsellSplit.joinTags(new List<String>{ null, ' ' }));

        List<String> eight = new List<String>();
        List<String> twelve = new List<String>();
        for (Integer i = 0; i < 12; i++) {
            if (i < 8) eight.add('Some_Derived_Field_Name_0' + i);
            twelve.add('Some_Derived_Field_Name_' + (i < 10 ? '0' : '') + i);
        }
        // More tags than the field holds: the mark comes first and no tag is cut.
        String joined = RenewalUpsellSplit.joinTags(new List<String>{
            String.join(twelve, ';'), 'Some_Derived_Field_Name_00;Incremental_ARR(renewal+' });
        System.assert(joined.length() <= 255, String.valueOf(joined.length()));
        System.assert(joined.startsWith(RenewalUpsellSplit.MARK + ';'), joined);
        List<String> kept = joined.split(';');
        System.assertEquals(new Set<String>(kept).size(), kept.size(), 'each tag once: ' + joined);
        for (Integer i = 1; i < kept.size(); i++) {
            System.assert(twelve.contains(kept[i]), 'a whole tag: ' + kept[i]);
        }

        // Through the split: an upsell whose mark was cut is still the split's to set.
        Account a = new Account(Name = 'Pair F');
        insert a;
        Opportunity ren = pairOpp(a.Id, 'Renewal', 5, 45000);
        Opportunity up = pairOpp(a.Id, 'Upsell', 5, 21000);
        pairRow(ren, 66000, 45000, 0);
        Order_Form_Extraction__c upRow = insertExtraction(up.Id, new Map<String, Object>{
            'Type__c' => 'Upsell', 'Is_Current__c' => true, 'Extraction_Status__c' => 'Incomplete',
            'Annual_Recurring_Revenue__c' => 66000, 'Incremental_ARR__c' => 15000, 'Extract_Evidence__c' => '{}',
            'Derived_Fields__c' => String.join(eight, ';') + ';Incremental_ARR(renewal+' });

        Test.startTest();
        RenewalUpsellSplit.applyForOpportunities(new Set<Id>{ ren.Id });
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Incremental_ARR__c, Derived_Fields__c
                                          FROM Order_Form_Extraction__c WHERE Id = :upRow.Id];
        System.assertEquals(21000, after.Incremental_ARR__c, 'split again: 66,000 less the 45,000 the renewal booked');
        System.assert(after.Derived_Fields__c.startsWith(RenewalUpsellSplit.MARK + ';'), after.Derived_Fields__c);
        System.assert(!after.Derived_Fields__c.contains('Incremental_ARR(renewal+;')
            && !after.Derived_Fields__c.endsWith('Incremental_ARR(renewal+'), after.Derived_Fields__c);
        System.assert(after.Derived_Fields__c.contains('Some_Derived_Field_Name_07'), after.Derived_Fields__c);
    }

    @isTest
    static void arrRederive_seatsAgainstTheSeatBaseTheRowWasSavedWith() {
        // William Blair (OFE-05317): saved as 900 seats added to a prior paper's 1,000
        // (1,900). Today's prior paper says 900 - the renewal sold with it has been read
        // since - so only the saved seat base shows that the paper restates the contract.
        Opportunity up = upsellOn('Rederive seat base', 3530000, 900);
        Order_Form_Extraction__c wb = new Order_Form_Extraction__c(Opportunity__c = up.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell', Model_Type__c = 'Renewal',
            Annual_Recurring_Revenue__c = 3530000, Resulting_ARR__c = 3530000, Base_ARR__c = 1000000,
            Incremental_ARR__c = 2530000, Platform_Connection_Fee__c = 0, Seat_Licenses__c = 900, Seats_Added__c = 900,
            Resulting_Seats__c = 1900, Derived_Fields__c = 'Incremental_ARR;Seats_Added;Resulting_Seats',
            Extract_Evidence__c = JSON.serialize(new Map<String, Object>{
                'Resulting_Seats' => computedNote('prior paper (Upsell closed 2026-09-29) seats 1000 + 900 added = 1900.'),
                'Seats_Added' => computedNote('Paper states 900 seats, below prior paper (Upsell closed 2026-09-29) seats '
                    + '1000; an upsell cannot reduce seats, so they are the seats added.') }),
            Raw_Response__c = makeAnthropicResponse(williamBlairPaper()));

        // Raymond James (OFE-04160): saved against the live Contract's seats, which may
        // already count the deal. Its seats are left alone - never blanked.
        Account acct = new Account(Name = 'Live Contract Seats Co');
        insert acct;
        Contract c = new Contract(AccountId = acct.Id, Status = 'Draft', StartDate = Date.today().addDays(-200),
            ContractTerm = 12, ARR__c = 1530000, Seat_Licenses__c = 810);
        insert c;
        Test.setCreatedDate(c.Id, System.now().addDays(-200));
        Opportunity rjOpp = new Opportunity(Name = 'Upsell on a live contract', StageName = '5 - Contracting',
            CloseDate = Date.today(), AccountId = acct.Id, Type = 'Upsell', ContractId = c.Id);
        insert rjOpp;
        Order_Form_Extraction__c rj = new Order_Form_Extraction__c(Opportunity__c = rjOpp.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Annual_Recurring_Revenue__c = 1530000, Resulting_ARR__c = 1530000, Base_ARR__c = 120000,
            Incremental_ARR__c = 1410000, Seat_Licenses__c = 750, Seats_Added__c = 750, Resulting_Seats__c = 1560,
            Extract_Evidence__c = JSON.serialize(new Map<String, Object>{
                'Resulting_Seats' => computedNote('governing Contract 00000747 Seat_Licenses__c 810 + 750 added = 1560.') }),
            Raw_Response__c = makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Contract_Length_Months' => 12, 'Seat_Licenses' => 750,
                'License_Fees' => 1530000, 'Recurring_Fees_Stated' => 1530000 }));
        insert new List<Order_Form_Extraction__c>{ wb, rj };

        System.assertEquals(1000, OrderFormArrRederiveBatch.savedSeatBase(wb), '1,900 less the 900 added');
        System.assertEquals(null, OrderFormArrRederiveBatch.savedSeatBase(rj), 'the live Contract\'s seats are not pinned');

        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(true), 10);
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Annual_Recurring_Revenue__c, Base_ARR__c, Incremental_ARR__c,
                                                 Seats_Added__c, Resulting_Seats__c, Extract_Evidence__c
                                          FROM Order_Form_Extraction__c WHERE Id = :wb.Id];
        System.assertEquals(0, after.Seats_Added__c, 'the paper restates the contract: none are added on top');
        System.assertEquals(900, after.Resulting_Seats__c, 'not 1,000 + 900');
        System.assertEquals(3530000, after.Annual_Recurring_Revenue__c);
        System.assertEquals(1000000, after.Base_ARR__c);
        System.assertEquals(2530000, after.Incremental_ARR__c);
        System.assert(after.Extract_Evidence__c.contains(OrderFormExtractionJob.RESTATES_SEATS), after.Extract_Evidence__c);
        System.assert(!after.Extract_Evidence__c.contains('added = 1900'), 'the old seat note goes with the old seats');
        System.assertEquals(null, OrderFormArrRederiveBatch.savedSeatBase(after),
            'a row already restated has no seat base to recover');

        Order_Form_Extraction__c rjAfter = [SELECT Seats_Added__c, Resulting_Seats__c, Annual_Recurring_Revenue__c,
                                                   Incremental_ARR__c
                                            FROM Order_Form_Extraction__c WHERE Id = :rj.Id];
        System.assertEquals(750, rjAfter.Seats_Added__c, 'a saved seat number is never blanked');
        System.assertEquals(1560, rjAfter.Resulting_Seats__c);
        System.assertEquals(1530000, rjAfter.Annual_Recurring_Revenue__c);
        System.assertEquals(1410000, rjAfter.Incremental_ARR__c);

        String report = [SELECT VersionData FROM ContentVersion WHERE Title LIKE 'ARR re-derivation report%' LIMIT 1]
            .VersionData.toString();
        System.assert(report.contains('Seats_Added,900,0'), report);
        System.assert(report.contains('Resulting_Seats,1900,900'), report);
        System.assert(!report.contains('(blank'), report);
    }

    // Harbor View: a two-year renewal saved at year one's 81,000 whose terminal ARR is
    // 89,000. It booked 55,000, and the growth counts on the upsell sold with it - an
    // increment the renewal + upsell split set (26,000 of the 81,000).
    private static List<Order_Form_Extraction__c> rederivePair() {
        Account a = new Account(Name = 'Rederive Pair Co');
        insert a;
        Opportunity ren = pairOpp(a.Id, 'Renewal', 5, 55000);
        Opportunity up = pairOpp(a.Id, 'Upsell', 5, 26000);
        Order_Form_Extraction__c renRow = new Order_Form_Extraction__c(Opportunity__c = ren.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Renewal',
            Contract_Length_Months__c = 24, Annual_Recurring_Revenue__c = 81000, Base_ARR__c = 55000,
            Incremental_ARR__c = 0, Derived_Fields__c = 'Incremental_ARR;' + RenewalUpsellSplit.MARK,
            Raw_Response__c = makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Renewal', 'Contract_Start_Date' => '2026-01-01', 'Contract_End_Date' => '2027-12-31',
                'Contract_Length_Months' => 24, 'Value_Basis' => 'Annual', 'License_Fees' => 81000,
                'Recurring_Fees_Stated' => 81000,
                'Ramp_Schedule' => new List<Object>{
                    new Map<String, Object>{ 'effective_date' => '2026-01-01', 'seats' => 9, 'platform_fee_annual' => 81000 },
                    new Map<String, Object>{ 'effective_date' => '2027-01-01', 'seats' => 9, 'platform_fee_annual' => 89000 } } }));
        // An amendment row: not a candidate for re-derivation itself.
        Order_Form_Extraction__c upRow = new Order_Form_Extraction__c(Opportunity__c = up.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell', Is_Amendment__c = true,
            Annual_Recurring_Revenue__c = 81000, Incremental_ARR__c = 26000, Extract_Evidence__c = '{}',
            Derived_Fields__c = 'Incremental_ARR;' + RenewalUpsellSplit.MARK);
        insert new List<Order_Form_Extraction__c>{ renRow, upRow };
        return new List<Order_Form_Extraction__c>{ renRow, upRow };
    }

    @isTest
    static void arrRederive_dryRunListsWhatTheSplitWouldMove() {
        List<Order_Form_Extraction__c> pair = rederivePair();
        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(false), 10);
        Test.stopTest();

        System.assertEquals(81000, [SELECT Annual_Recurring_Revenue__c FROM Order_Form_Extraction__c
                                    WHERE Id = :pair[0].Id].Annual_Recurring_Revenue__c, 'a dry run writes nothing');
        System.assertEquals(26000, [SELECT Incremental_ARR__c FROM Order_Form_Extraction__c
                                    WHERE Id = :pair[1].Id].Incremental_ARR__c, 'a dry run writes nothing');
        ContentVersion cv = [SELECT Title, VersionData FROM ContentVersion
                             WHERE Title LIKE 'ARR re-derivation report%' LIMIT 1];
        String report = cv.VersionData.toString();
        System.assert(cv.Title.contains('(dry run)'), cv.Title);
        System.assert(report.contains('Annual_Recurring_Revenue,81000'), report);
        // The upsell's increment follows the renewal's new total: 89,000 less the 55,000 booked.
        System.assert(report.contains(OrderFormArrRederiveBatch.SPLIT_FIELD + ',26000'), report);
        System.assert(report.contains('34000'), report);
        System.assert(report.contains('would move 1 increment(s)'), report);
    }

    @isTest
    static void arrRederive_writeSplitsThePairAgainAndListsIt() {
        List<Order_Form_Extraction__c> pair = rederivePair();
        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(true), 10);
        Test.stopTest();

        Order_Form_Extraction__c renAfter = [SELECT Annual_Recurring_Revenue__c, Incremental_ARR__c
                                             FROM Order_Form_Extraction__c WHERE Id = :pair[0].Id];
        System.assertEquals(89000, renAfter.Annual_Recurring_Revenue__c, 'the terminal run rate');
        System.assertEquals(0, renAfter.Incremental_ARR__c, 'the renewal booked flat: 55,000 less its base of 55,000');
        Order_Form_Extraction__c upAfter = [SELECT Incremental_ARR__c, Derived_Fields__c
                                            FROM Order_Form_Extraction__c WHERE Id = :pair[1].Id];
        System.assertEquals(34000, upAfter.Incremental_ARR__c, '89,000 less the 55,000 the renewal booked');
        System.assert(RenewalUpsellSplit.setBySplit(upAfter.Derived_Fields__c), upAfter.Derived_Fields__c);
        String report = [SELECT VersionData FROM ContentVersion WHERE Title LIKE 'ARR re-derivation report%' LIMIT 1]
            .VersionData.toString();
        System.assert(report.contains(OrderFormArrRederiveBatch.SPLIT_FIELD + ',26000'), report);
        System.assert(report.contains('moved 1 increment(s)'), report);
    }

    @isTest
    static void extractionJob_computesIncrementalARRForUpsell() {
        // Base Opp has a prior Success extraction with ARR=$118k.
        Opportunity baseOpp = insertOpp('Arma Land', 'Closed Won');
        insert new Order_Form_Extraction__c(
            Opportunity__c = baseOpp.Id,
            Extraction_Status__c = 'Success',
            Annual_Recurring_Revenue__c = 118000,
            Extracted_At__c = System.now()
        );

        Opportunity upsellOpp = new Opportunity(
            Name = 'Arma Expansion',
            StageName = '5 - Contracting',
            CloseDate = Date.today(),
            Type = 'Upsell',
            Base_Opportunity__c = baseOpp.Id
        );
        insert upsellOpp;
        attachSignedFile(upsellOpp.Id, 'signed__Rider');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Upsell',
            'Annual_Recurring_Revenue' => 174000,
            'Seat_Licenses' => 100
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = upsellOpp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Annual_Recurring_Revenue__c, Incremental_ARR__c, Base_ARR__c, Type__c
            FROM Order_Form_Extraction__c
            WHERE Opportunity__c = :upsellOpp.Id
            LIMIT 1
        ];
        System.assertEquals('Upsell', row.Type__c);
        System.assertEquals(174000, row.Annual_Recurring_Revenue__c, 'Extracted total stays as $174k');
        System.assertEquals(118000, row.Base_ARR__c, 'Base ARR snapshot from parent OFE');
        System.assertEquals(56000, row.Incremental_ARR__c, '174k - 118k = 56k incremental');
    }

    @isTest
    static void extractionJob_renewalBaseIsTheOpportunitysExpectedRenewal() {
        Opportunity opp = new Opportunity(
            Name = 'Renewal: Siris', StageName = 'Closed Won', CloseDate = Date.today(), Type = 'Renewal',
            Annual_Recurring_Revenue__c = 45000, Expected_Renewal__c = 55000);
        insertOppSafely(opp);
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Renewal', 'Annual_Recurring_Revenue' => 45000 });

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
        Test.stopTest();

        System.assertEquals(55000, row.Base_ARR__c, 'base = Expected Renewal, not the opportunity ARR');
        System.assertEquals(-10000, row.Incremental_ARR__c, '45k renewed against 55k expected');
        System.assert(row.Derived_Fields__c.contains('Incremental_ARR'), row.Derived_Fields__c);
    }

    @isTest
    static void extractionJob_renewalUsesOwnArrAsBaseWhenNoBaseOpp() {
        // No Expected Renewal and no Base_Opportunity__c: fall back to the
        // renewal Opp's own Annual_Recurring_Revenue__c (55k), renewing up to
        // the extracted 81k -> incremental 26k.
        Opportunity opp = new Opportunity(
            Name = 'Renewal: Harbor View',
            StageName = 'Closed Won',
            CloseDate = Date.today(),
            Type = 'Renewal',
            Annual_Recurring_Revenue__c = 55000
        );
        insertOppSafely(opp);
        attachSignedFile(opp.Id, 'signed__OF');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Renewal',
            'Annual_Recurring_Revenue' => 81000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Annual_Recurring_Revenue__c, Base_ARR__c, Incremental_ARR__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(81000, row.Annual_Recurring_Revenue__c);
        System.assertEquals(55000, row.Base_ARR__c, 'Base = renewal opp own ARR');
        System.assertEquals(26000, row.Incremental_ARR__c, '81k - 55k = 26k');
    }

    @isTest
    static void extractionJob_incrementalEqualsTotalForNewBusiness() {
        Opportunity opp = insertOpp('Net New', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OF');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Annual_Recurring_Revenue' => 490000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Annual_Recurring_Revenue__c, Incremental_ARR__c, Base_ARR__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id LIMIT 1
        ];
        System.assertEquals(490000, row.Incremental_ARR__c, 'New Business: incremental = total');
        System.assertEquals(null, row.Base_ARR__c);
    }

    @isTest
    static void applier_upsellWritesIncrementalARR() {
        Opportunity baseOpp = insertOpp('Base for Apply', 'Closed Won');
        Opportunity upsellOpp = new Opportunity(
            Name = 'Upsell for Apply',
            StageName = '5 - Contracting',
            CloseDate = Date.today(),
            Base_Opportunity__c = baseOpp.Id
        );
        insert upsellOpp;

        Order_Form_Extraction__c row = new Order_Form_Extraction__c(
            Opportunity__c = upsellOpp.Id,
            Extraction_Status__c = 'Success',
            Extracted_At__c = System.now(),
            Type__c = 'Upsell',
            Annual_Recurring_Revenue__c = 174000,
            Incremental_ARR__c = 56000,
            Base_ARR__c = 118000,
            Applied_To_Opportunity__c = false
        );
        insert row;

        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;
        Test.startTest();
        OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();

        Opportunity after = [SELECT Annual_Recurring_Revenue__c FROM Opportunity WHERE Id = :upsellOpp.Id];
        System.assertEquals(56000, after.Annual_Recurring_Revenue__c,
            'Upsell should write Incremental_ARR__c (56k), not the gross $174k');
    }

    @isTest
    static void extractionJob_includesFilesFromBaseOpportunity() {
        Opportunity baseOpp = insertOpp('Arma Land', 'Closed Won');
        attachSignedFile(baseOpp.Id, 'signed__OrderForm_Land');
        attachSignedFile(baseOpp.Id, 'signed__MSA');

        Opportunity upsellOpp = new Opportunity(
            Name = 'Arma Expansion',
            StageName = '5 - Contracting',
            CloseDate = Date.today(),
            Base_Opportunity__c = baseOpp.Id
        );
        insert upsellOpp;
        attachSignedFile(upsellOpp.Id, 'signed__Rider');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Upsell',
            'Seat_Licenses' => 100,
            'License_Fees' => 144000,
            'Platform_Connection_Fee' => 30000,
            'Annual_Recurring_Revenue' => 174000
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = upsellOpp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        List<OrderFormExtractor.Result> results = OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        System.assertEquals('Enqueued', results[0].status);
        System.assertEquals(3, results[0].documentCount,
            'Should pull Rider from current Opp + OF + MSA from Base_Opportunity__c');

        Order_Form_Extraction__c row = latestExtractionFor(upsellOpp.Id);
        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(144000, row.License_Fees__c);
        System.assertEquals(30000, row.Platform_Connection_Fee__c);
        System.assertEquals(174000, row.Annual_Recurring_Revenue__c);
        System.assert(row.File_Name__c.contains('Rider') && row.File_Name__c.contains('OrderForm_Land'),
            'File_Name__c should include both Rider and parent OF: ' + row.File_Name__c);
    }

    @isTest
    static void extractionJob_multipleDocuments_singleRowOneCallout() {
        Opportunity opp = insertOpp('Multi-Doc Extract', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__Order_Form');
        attachSignedFile(opp.Id, 'signed__MSA');
        attachSignedFile(opp.Id, 'signed__DPA');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Seat_Licenses' => 100,
            'License_Fees' => 200000,
            'Renewal_Terms' => 'Auto-renews unless 90 days written notice'
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        List<OrderFormExtractor.Result> results = OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        System.assertEquals('Enqueued', results[0].status);
        System.assertEquals(3, results[0].documentCount, 'Should have found 3 signed files');
        System.assertEquals(1, mock.callCount, 'Single Anthropic call with multiple document blocks');

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(100, row.Seat_Licenses__c);
        System.assertEquals(200000, row.License_Fees__c);
        System.assertEquals('Auto-renew (90-day)', row.Renewal_Terms__c);
        System.assert(row.Content_Document_Id__c != null && row.Content_Document_Id__c.contains(','),
            'Content_Document_Id__c should contain comma-separated Ids: ' + row.Content_Document_Id__c);
        System.assert(row.File_Name__c != null && row.File_Name__c.contains('Order_Form') && row.File_Name__c.contains('MSA'),
            'File_Name__c should list both file titles: ' + row.File_Name__c);
    }

    @isTest
    static void extractionJob_derivesEndDateFromStartPlusMonths() {
        Opportunity opp = insertOpp('End Date Derive', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-05-29',
            'Contract_Length_Months' => 12,
            'Seat_Licenses' => 500,
            'License_Fees' => 490791
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(Date.newInstance(2026, 5, 29), row.Contract_Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 5, 28), row.Contract_End_Date__c,
            'End date should be start + 12 months - 1 day (inclusive end)');
    }

    @isTest
    static void extractionJob_correctsAnniversaryEndDateOffByOne() {
        // Doc states only a 12-month term; the model computed the end as the
        // anniversary (9/30/2026 + 12mo = 9/30/2027). Rogo's convention is the
        // inclusive end 9/29/2027, so the extractor must correct the off-by-one.
        Opportunity opp = insertOpp('End Date Off By One', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-09-30',
            'Contract_End_Date' => '2027-09-30',   // model returned the anniversary
            'Contract_Length_Months' => 12
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertEquals(Date.newInstance(2026, 9, 30), row.Contract_Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 9, 29), row.Contract_End_Date__c,
            'Anniversary end (start + 12mo) must be corrected to the inclusive end (start + 12mo - 1)');
    }

    @isTest
    static void extractionJob_keepsExplicitNonAnniversaryEndDate() {
        // A 3-month term with an explicit end date that is NEITHER the anniversary
        // (12/30/2026) nor the inclusive end (12/29/2026). It must be preserved -
        // we only correct the anniversary off-by-one, never override a real date.
        Opportunity opp = insertOpp('End Date Explicit', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-09-30',
            'Contract_End_Date' => '2026-12-31',   // explicit, not the anniversary
            'Contract_Length_Months' => 3
        });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertEquals(Date.newInstance(2026, 12, 31), row.Contract_End_Date__c,
            'A non-anniversary explicit end date must be preserved');
    }

    @isTest
    static void extractionJob_writesSuccessRowWithAllFields() {
        Opportunity opp = insertOpp('Happy Extract', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__Customer_Agreement');

        Map<String, Object> extracted = new Map<String, Object>{
            '_is_amendment' => false,
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-06-01',
            'Contract_End_Date' => '2027-05-31',
            'Contract_Length_Months' => 12,
            'Seat_Licenses' => 25,
            'License_Fees' => 150000,
            'Total_Contract_Value' => 150000,
            'Annual_Recurring_Revenue' => 150000,
            'Renewal_Terms' => 'Auto-renews unless 90 days written notice',
            'Subscription_Schedule' => 'Annual',
            'Payment_Terms' => 'Annual',
            'Credit_Terms' => 'Net 30',
            'Billing_Contact_Email' => 'billing@customer.com',
            'Special_Terms' => 'MFN clause; standard MSA otherwise.'
        };
        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(extracted);

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertNotEquals(null, row, 'Extraction row should exist');
        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(200, row.HTTP_Status_Code__c);
        System.assertNotEquals(null, row.Raw_Response__c);
        System.assertNotEquals(null, row.Extracted_JSON__c);
        System.assertEquals('New Business', row.Type__c);
        System.assertEquals(Date.newInstance(2026, 6, 1), row.Contract_Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 5, 31), row.Contract_End_Date__c);
        System.assertEquals(12, row.Contract_Length_Months__c);
        System.assertEquals(25, row.Seat_Licenses__c);
        System.assertEquals(150000, row.License_Fees__c);
        System.assertEquals(150000, row.Total_Contract_Value__c);
        System.assertEquals(150000, row.Annual_Recurring_Revenue__c);
        System.assertEquals('Auto-renew (90-day)', row.Renewal_Terms__c);
        System.assertEquals('Annual', row.Subscription_Schedule__c);
        System.assertEquals('Annual', row.Payment_Terms__c);
        System.assertEquals('Net-30', row.Credit_Terms__c);
        System.assertEquals('billing@customer.com', row.Billing_Contact_Email__c);
        System.assertEquals(false, row.Applied_To_Opportunity__c);

        Opportunity oppAfter = [SELECT License_Fees__c, Seat_Licenses__c FROM Opportunity WHERE Id = :opp.Id];
        System.assertEquals(null, oppAfter.License_Fees__c, 'Opp should NOT be modified by extraction alone');
        System.assertEquals(null, oppAfter.Seat_Licenses__c, 'Opp should NOT be modified by extraction alone');
    }

    @isTest
    static void extractionJob_apiFailure_writesFailureRow() {
        Opportunity opp = insertOpp('API Fail Extract', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__Whatever');

        MockAnthropic mock = new MockAnthropic();
        mock.statusCode = 500;
        mock.responseBody = '{"error":"internal"}';

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertNotEquals(null, row);
        System.assertEquals('API Failed', row.Extraction_Status__c);
        System.assertEquals(500, row.HTTP_Status_Code__c);
        System.assert(row.Error_Message__c != null && row.Error_Message__c.contains('500'),
            'Error_Message should mention 500: ' + row.Error_Message__c);
    }

    @isTest
    static void extractionJob_parseFailure_writesParseFailedRow() {
        Opportunity opp = insertOpp('Parse Fail Extract', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__Garbage');

        Test.setMock(HttpCalloutMock.class, new GarbageMock());
        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;

        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = latestExtractionFor(opp.Id);
        System.assertNotEquals(null, row);
        System.assertEquals('Parse Failed', row.Extraction_Status__c);
        System.assertNotEquals(null, row.Error_Message__c);
    }

    // ===== Applier =====

    private static Order_Form_Extraction__c insertExtraction(Id oppId, Map<String, Object> overrides) {
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(
            Opportunity__c = oppId,
            Extraction_Status__c = 'Success',
            Extracted_At__c = System.now(),
            Model__c = 'claude-sonnet-4-6',
            Type__c = 'New Business',
            Applied_To_Opportunity__c = false
        );
        for (String k : overrides.keySet()) row.put(k, overrides.get(k));
        insert row;
        return row;
    }

    @isTest
    static void applier_fillsBlanksOnly() {
        Opportunity opp = insertOpp('Apply Happy', '5 - Contracting');
        Order_Form_Extraction__c row = insertExtraction(opp.Id, new Map<String, Object>{
            'Contract_Start_Date__c' => Date.newInstance(2026, 6, 1),
            'Contract_End_Date__c' => Date.newInstance(2027, 5, 31),
            'Contract_Length_Months__c' => 12,
            'Seat_Licenses__c' => 25,
            'License_Fees__c' => 150000,
            'Total_Contract_Value__c' => 150000,
            'Annual_Recurring_Revenue__c' => 150000,
            'Renewal_Terms__c' => 'Auto-renew (90-day)',
            'Subscription_Schedule__c' => 'Annual',
            'Payment_Terms__c' => 'Annual',
            'Credit_Terms__c' => 'Net-30',
            'Billing_Contact_Email__c' => 'billing@customer.com',
            'Special_Terms__c' => 'MFN clause; auto-renews annually.'
        });

        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;

        Test.startTest();
        List<OrderFormApplier.Result> results = OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();

        System.assertEquals(1, results.size());
        System.assertEquals(true, results[0].applied);
        System.assertEquals('Applied', results[0].status);

        Opportunity after = [
            SELECT Contract_Start_Date__c, Contract_End_Date__c, Contract_Length_Mos__c,
                   Seat_Licenses__c, Num_Users__c, License_Fees__c, Total_Contract_Value__c, Amount,
                   Annual_Recurring_Revenue__c, Renewal_Terms__c, Subscription_Schedule__c,
                   Payment_Terms__c, Credit_Terms__c, Billing_Contact__c, Notes__c
            FROM Opportunity WHERE Id = :opp.Id
        ];
        System.assertEquals(Date.newInstance(2026, 6, 1), after.Contract_Start_Date__c);
        System.assertEquals(Date.newInstance(2027, 5, 31), after.Contract_End_Date__c);
        System.assertEquals(12, after.Contract_Length_Mos__c);
        System.assertEquals(25, after.Seat_Licenses__c);
        System.assertEquals(25, after.Num_Users__c);
        System.assertEquals(150000, after.License_Fees__c);
        System.assertEquals(150000, after.Total_Contract_Value__c);
        System.assertEquals(150000, after.Amount);
        System.assertEquals(150000, after.Annual_Recurring_Revenue__c);
        System.assertEquals('Auto-renew (90-day)', after.Renewal_Terms__c);
        System.assertEquals('Annual', after.Subscription_Schedule__c);
        System.assertEquals('Annual', after.Payment_Terms__c);
        System.assertEquals('Net-30', after.Credit_Terms__c);
        System.assertEquals('billing@customer.com', after.Billing_Contact__c);
        System.assert(after.Notes__c != null && after.Notes__c.contains('MFN'),
            'Notes__c should be appended with special terms: ' + after.Notes__c);

        Order_Form_Extraction__c rowAfter = [
            SELECT Applied_To_Opportunity__c, Applied_At__c, Applied_By__c, Apply_Notes__c
            FROM Order_Form_Extraction__c WHERE Id = :row.Id
        ];
        System.assertEquals(true, rowAfter.Applied_To_Opportunity__c);
        System.assertNotEquals(null, rowAfter.Applied_At__c);
        System.assertEquals(UserInfo.getUserId(), rowAfter.Applied_By__c);
        System.assert(rowAfter.Apply_Notes__c != null && rowAfter.Apply_Notes__c.contains('Wrote'),
            'Apply_Notes should list wrote actions: ' + rowAfter.Apply_Notes__c);
    }

    @isTest
    static void applier_noOverwrite_logsSkip() {
        Opportunity opp = new Opportunity(
            Name = 'Apply No Overwrite',
            StageName = '5 - Contracting',
            CloseDate = Date.today(),
            Seat_Licenses__c = 10,
            License_Fees__c = 50000
        );
        insert opp;
        Order_Form_Extraction__c row = insertExtraction(opp.Id, new Map<String, Object>{
            'Seat_Licenses__c' => 12,
            'License_Fees__c' => 60000
        });

        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;

        Test.startTest();
        OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();

        Opportunity after = [SELECT Seat_Licenses__c, License_Fees__c FROM Opportunity WHERE Id = :opp.Id];
        System.assertEquals(10, after.Seat_Licenses__c, 'Existing value should not be overwritten');
        System.assertEquals(50000, after.License_Fees__c, 'Existing value should not be overwritten');

        Order_Form_Extraction__c rowAfter = [SELECT Apply_Notes__c, Applied_To_Opportunity__c FROM Order_Form_Extraction__c WHERE Id = :row.Id];
        System.assertEquals(true, rowAfter.Applied_To_Opportunity__c);
        System.assert(rowAfter.Apply_Notes__c.contains('Skipped Seat_Licenses__c'), 'Apply notes should log skip: ' + rowAfter.Apply_Notes__c);
        System.assert(rowAfter.Apply_Notes__c.contains('Skipped License_Fees__c'), 'Apply notes should log skip: ' + rowAfter.Apply_Notes__c);
    }

    @isTest
    static void applier_idempotent_doesNotReapply() {
        Opportunity opp = insertOpp('Apply Idempotent', '5 - Contracting');
        Order_Form_Extraction__c row = insertExtraction(opp.Id, new Map<String, Object>{
            'Seat_Licenses__c' => 25,
            'Applied_To_Opportunity__c' => true
        });

        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;

        Test.startTest();
        List<OrderFormApplier.Result> results = OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();

        System.assertEquals('AlreadyApplied', results[0].status);
        System.assertEquals(false, results[0].applied);

        Opportunity after = [SELECT Seat_Licenses__c FROM Opportunity WHERE Id = :opp.Id];
        System.assertEquals(null, after.Seat_Licenses__c, 'Should not have been written on a re-apply');
    }

    @isTest
    static void applier_pilotRoutesToTrialFields() {
        Opportunity opp = insertOpp('Apply Pilot', '3 - POV');
        Order_Form_Extraction__c row = insertExtraction(opp.Id, new Map<String, Object>{
            'Type__c' => 'Pilot',
            'Contract_Start_Date__c' => Date.newInstance(2026, 6, 15),
            'Contract_End_Date__c' => Date.newInstance(2026, 8, 15),
            'Seat_Licenses__c' => 5,
            'License_Fees__c' => 25000,
            'Trial_Price__c' => 25000,
            'Paid_Trial__c' => true,
            'Pilot_Success_Criteria__c' => 'Adoption by 80% of users within 30 days.'
        });

        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;

        Test.startTest();
        OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();

        Opportunity after = [
            SELECT Trial_Start_Date__c, Trial_End_Date__c, Trial_Users__c, Trial_Price__c,
                   Paid_Trial__c, Pilot_Success_Criteria__c,
                   Contract_Start_Date__c, License_Fees__c
            FROM Opportunity WHERE Id = :opp.Id
        ];
        System.assertEquals(Date.newInstance(2026, 6, 15), after.Trial_Start_Date__c);
        System.assertEquals(Date.newInstance(2026, 8, 15), after.Trial_End_Date__c);
        System.assertEquals(5, after.Trial_Users__c);
        System.assertEquals(25000, after.Trial_Price__c);
        System.assertEquals(true, after.Paid_Trial__c);
        System.assertEquals('Adoption by 80% of users within 30 days.', after.Pilot_Success_Criteria__c);
        System.assertEquals(null, after.Contract_Start_Date__c, 'Pilot should not touch Contract_Start_Date__c');
        System.assertEquals(null, after.License_Fees__c, 'Pilot should not touch License_Fees__c');
    }

    @isTest
    static void applier_rejectsNonSuccessStatus() {
        Opportunity opp = insertOpp('Apply Failed Row', '5 - Contracting');
        Order_Form_Extraction__c row = insertExtraction(opp.Id, new Map<String, Object>{
            'Extraction_Status__c' => 'API Failed',
            'Seat_Licenses__c' => 99
        });

        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;

        Test.startTest();
        List<OrderFormApplier.Result> results = OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();

        System.assertEquals('NotSuccess', results[0].status);
        System.assertEquals(false, results[0].applied);
        Opportunity after = [SELECT Seat_Licenses__c FROM Opportunity WHERE Id = :opp.Id];
        System.assertEquals(null, after.Seat_Licenses__c);
    }

    // ===== Backfill Batch =====

    @isTest
    static void backfillBatch_processesEligibleOpps() {
        Opportunity oppWithFile = insertOpp('Backfill With File', 'Closed Won');
        Opportunity oppNoFile = insertOpp('Backfill No File', 'Closed Won');
        Opportunity oppNotWon = insertOpp('Backfill Not Won', '4 - Proposal');
        attachSignedFile(oppWithFile.Id, 'signed__OrderForm');
        attachSignedFile(oppNotWon.Id, 'signed__OrderForm');

        // Pre-existing extraction on a third Closed Won Opp -> must be skipped.
        Opportunity oppAlready = insertOpp('Backfill Already Extracted', 'Closed Won');
        attachSignedFile(oppAlready.Id, 'signed__OrderForm');
        insert new Order_Form_Extraction__c(
            Opportunity__c = oppAlready.Id,
            Extraction_Status__c = 'Success',
            Extracted_At__c = System.now()
        );

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Seat_Licenses' => 12
        });

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        Id jobId = OrderFormBackfillBatch.run();
        Test.stopTest();

        System.assertNotEquals(null, jobId);

        // Only oppWithFile should have a NEW extraction. oppNoFile is skipped (no file),
        // oppNotWon is not Closed Won, oppAlready already has a row.
        Integer rowsForWithFile = [SELECT COUNT() FROM Order_Form_Extraction__c WHERE Opportunity__c = :oppWithFile.Id];
        Integer rowsForNoFile = [SELECT COUNT() FROM Order_Form_Extraction__c WHERE Opportunity__c = :oppNoFile.Id];
        Integer rowsForNotWon = [SELECT COUNT() FROM Order_Form_Extraction__c WHERE Opportunity__c = :oppNotWon.Id];
        Integer rowsForAlready = [SELECT COUNT() FROM Order_Form_Extraction__c WHERE Opportunity__c = :oppAlready.Id];

        System.assertEquals(1, rowsForWithFile, 'Eligible Closed Won Opp should get an extraction');
        System.assertEquals(0, rowsForNoFile, 'No signed file => no extraction');
        System.assertEquals(0, rowsForNotWon, 'Not Closed Won => not picked up');
        System.assertEquals(1, rowsForAlready, 'Already-extracted Opp keeps its single row');
    }

    @isTest
    static void backfillBatch_multipleOppsAllSucceed() {
        // Verifies the callouts-first / DML-after-loop ordering. With the old
        // design (insert after each callout), the 2nd Opp's callout would
        // fail with "uncommitted work pending" and the row would be marked
        // API Failed. With the new design, both succeed.
        Opportunity oppA = insertOpp('Multi A', 'Closed Won');
        Opportunity oppB = insertOpp('Multi B', 'Closed Won');
        attachSignedFile(oppA.Id, 'signed__OF_A');
        attachSignedFile(oppB.Id, 'signed__OF_B');

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Seat_Licenses' => 10
        });

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormBackfillBatch.run();
        Test.stopTest();

        List<Order_Form_Extraction__c> rows = [
            SELECT Opportunity__c, Extraction_Status__c FROM Order_Form_Extraction__c
        ];
        System.assertEquals(2, rows.size(), 'Both Opps should have rows');
        for (Order_Form_Extraction__c r : rows) {
            System.assertEquals('Success', r.Extraction_Status__c,
                'Both extractions should succeed - no DML-before-callout error. Got ' +
                r.Extraction_Status__c + ' for ' + r.Opportunity__c);
        }
    }

    @isTest
    static void backfillBatch_respectsMaxOppsLimit() {
        List<Opportunity> opps = new List<Opportunity>();
        for (Integer i = 0; i < 5; i++) {
            opps.add(new Opportunity(Name = 'Cap ' + i, StageName = 'Closed Won', CloseDate = Date.today()));
        }
        insertOppsSafely(opps);
        for (Opportunity o : opps) attachSignedFile(o.Id, 'signed__OrderForm_' + o.Name);

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business' });

        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormBackfillBatch.run(2);
        Test.stopTest();

        Integer rows = [SELECT COUNT() FROM Order_Form_Extraction__c];
        System.assertEquals(2, rows, 'maxOpps=2 should produce exactly 2 extraction rows');
    }

    @isTest
    static void runRerunFlagged_reextractsAndClearsFlaggedRow() {
        Opportunity opp = insertOpp('Rerun Flagged', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');
        // Pre-existing extraction the user checked Rerun__c on.
        Order_Form_Extraction__c flaggedRow = new Order_Form_Extraction__c(
            Opportunity__c = opp.Id,
            Extraction_Status__c = 'Success',
            Extracted_At__c = System.now(),
            Rerun__c = true
        );
        insert flaggedRow;

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business' });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        OrderFormBackfillBatch.runRerunFlagged();
        Test.stopTest();

        // The flagged row is KEPT as history; the fresh row supersedes it and is current.
        Order_Form_Extraction__c oldRow = [
            SELECT Rerun__c, Is_Current__c FROM Order_Form_Extraction__c WHERE Id = :flaggedRow.Id];
        System.assertEquals(false, oldRow.Rerun__c, 'Flag clears once the rerun is current');
        System.assertEquals(false, oldRow.Is_Current__c);
        Order_Form_Extraction__c fresh = [
            SELECT Extraction_Status__c, Rerun__c, Is_Current__c, Supersedes__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id AND Id != :flaggedRow.Id];
        System.assertEquals('Success', fresh.Extraction_Status__c);
        System.assertEquals(true, fresh.Is_Current__c);
        System.assertEquals(flaggedRow.Id, fresh.Supersedes__c, 'New row points at the row it supersedes');
        System.assertEquals(false, fresh.Rerun__c, 'New row must not be flagged');
    }

    @isTest
    static void runRefresh_updatesLatestRowInPlace() {
        Opportunity opp = insertOpp('Refresh In Place', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');
        Order_Form_Extraction__c existing = new Order_Form_Extraction__c(
            Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now(), Seat_Licenses__c = 1);
        insert existing;
        Id existingId = existing.Id;

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business', 'Seat_Licenses' => 9 });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        OrderFormBackfillBatch.runRefresh(Datetime.now().addMinutes(1));
        Test.stopTest();

        List<Order_Form_Extraction__c> rows = [
            SELECT Id, Seat_Licenses__c FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id];
        System.assertEquals(1, rows.size(), 'Refresh must not create a new row');
        System.assertEquals(existingId, rows[0].Id, 'Same row updated in place');
        System.assertEquals(9, rows[0].Seat_Licenses__c, 'Row refreshed with the new values');
    }

    @isTest
    static void runRefresh_onlyTheGivenDeals() {
        Opportunity a = insertOpp('Refresh Shard A', 'Closed Won');
        Opportunity b = insertOpp('Refresh Shard B', 'Closed Won');
        attachSignedFile(a.Id, 'signed__OrderForm');
        attachSignedFile(b.Id, 'signed__OrderForm');
        Order_Form_Extraction__c ra = new Order_Form_Extraction__c(Opportunity__c = a.Id, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now().addDays(-1), Seat_Licenses__c = 1);
        Order_Form_Extraction__c rb = new Order_Form_Extraction__c(Opportunity__c = b.Id, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now().addDays(-1), Seat_Licenses__c = 1);
        insert new List<Order_Form_Extraction__c>{ ra, rb };

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business', 'Seat_Licenses' => 9 });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        OrderFormBackfillBatch.runRefresh(Datetime.now().addHours(-1), new Set<Id>{ a.Id }, 1);
        Test.stopTest();

        System.assertEquals(9, [SELECT Seat_Licenses__c FROM Order_Form_Extraction__c WHERE Id = :ra.Id].Seat_Licenses__c);
        System.assertEquals(1, [SELECT Seat_Licenses__c FROM Order_Form_Extraction__c WHERE Id = :rb.Id].Seat_Licenses__c,
            'a deal outside the pass is left alone');
    }

    @isTest
    static void rest_get_returnsTheStandardTermsBlock() {
        // Not fetched in tests unless asked: no block, no sources.
        OrderFormExtractionRest.TermsResult res = OrderFormExtractionRest.doGet();
        System.assertEquals(null, res.termsBlock);
        System.assert(res.sources.isEmpty());
    }

    @isTest
    static void runRefresh_resumeRedoesRowsOnlyStampedSinceTheCutoff() {
        // A stopped pass resumed with its original cutoff: a row the applier
        // touched after the cutoff (modified, not re-extracted) is still refreshed.
        Opportunity opp = insertOpp('Refresh Resume', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');
        Order_Form_Extraction__c existing = new Order_Form_Extraction__c(
            Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now().addDays(-1), Seat_Licenses__c = 1);
        insert existing;   // modified now, i.e. after the cutoff below

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business', 'Seat_Licenses' => 9 });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        OrderFormBackfillBatch.runRefresh(Datetime.now().addHours(-1));
        Test.stopTest();

        System.assertEquals(9, [SELECT Seat_Licenses__c FROM Order_Form_Extraction__c WHERE Id = :existing.Id].Seat_Licenses__c);
    }

    @isTest
    static void runRefresh_resumeSkipsRowsAlreadyExtractedThisPass() {
        Opportunity opp = insertOpp('Refresh Done', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');
        Order_Form_Extraction__c existing = new Order_Form_Extraction__c(
            Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now(), Seat_Licenses__c = 1);
        insert existing;

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business', 'Seat_Licenses' => 9 });
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        OrderFormBackfillBatch.runRefresh(Datetime.now().addHours(-1));
        Test.stopTest();

        System.assertEquals(0, mock.callCount, 'already extracted in this pass');
        System.assertEquals(1, [SELECT Seat_Licenses__c FROM Order_Form_Extraction__c WHERE Id = :existing.Id].Seat_Licenses__c);
    }

    @isTest
    static void runRefresh_failedRerunLeavesRowUntouched() {
        Opportunity opp = insertOpp('Refresh Fail Safe', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');
        Order_Form_Extraction__c existing = new Order_Form_Extraction__c(
            Opportunity__c = opp.Id, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now(), Seat_Licenses__c = 7);
        insert existing;
        Id existingId = existing.Id;

        MockAnthropic mock = new MockAnthropic();
        mock.statusCode = 500;                       // force the re-extraction to fail
        mock.responseBody = '{"error":"internal"}';
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        OrderFormBackfillBatch.runRefresh(Datetime.now().addMinutes(1));
        Test.stopTest();

        List<Order_Form_Extraction__c> rows = [
            SELECT Id, Seat_Licenses__c, Extraction_Status__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id];
        System.assertEquals(1, rows.size(), 'No new row on a failed rerun');
        System.assertEquals(existingId, rows[0].Id, 'Same row');
        System.assertEquals(7, rows[0].Seat_Licenses__c, 'A failed rerun must NOT overwrite the good row');
        System.assertEquals('Success', rows[0].Extraction_Status__c, 'Existing Success status preserved');
    }

    // ===== Off-platform large-doc path (buildFromResponseBody + REST) =====

    @isTest
    static void buildFromResponseBody_mapsFieldsWithoutCallout() {
        Opportunity opp = insertOpp('Large Doc Opp', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Seat_Licenses' => 5,
            'Sub_Processor_List' => new List<Object>{ 'Amazon Web Services', 'OpenAI' }
        });

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(
            opp.Id, new List<Id>(), body);
        insert row;
        Test.stopTest();

        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(5, row.Seat_Licenses__c);
        System.assertNotEquals(null, row.Sub_Processor_List__c);
        System.assert(row.Sub_Processor_List__c.contains('Amazon Web Services'),
            'Sub-processor list should be mapped from the passed-in response');
    }

    private static Order_Form_Extraction__c renewalRow(String quote) {
        Opportunity opp = insertOpp('Renewal Check ' + Crypto.getRandomInteger(), 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Renewal_Terms' => 'Manual renewal',
            'Extract_Evidence' => new Map<String, Object>{
                'Renewal_Terms' => new Map<String, Object>{ 'quote' => quote, 'clause' => 'MSA 15(a)' }
            }
        });
        return OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
    }

    @isTest
    static void renewal_manualAnswerContradictedByItsQuoteBecomesAutoRenew() {
        // "Mutually agreed" is about price; the agreement renews on its own.
        // ... but it states no non-renewal notice period: blank with an enum-gap
        // issue, never an invented 30-day default (Peel Hunt).
        Order_Form_Extraction__c priceOnly = renewalRow('The Agreement will automatically renew in accordance with the '
            + 'Agreement at Rogo\'s then-current list pricing unless otherwise mutually agreed.');
        System.assertEquals(null, priceOnly.Renewal_Terms__c);
        System.assert(priceOnly.Derived_Fields__c.contains('Renewal_Terms'), priceOnly.Derived_Fields__c);
        System.assert(priceOnly.Extraction_Issues__c.contains('[enum_gap] Renewal_Terms'), priceOnly.Extraction_Issues__c);

        Order_Form_Extraction__c sixty = renewalRow('unless either party gives the other party written notice of '
            + 'non-renewal at least sixty (60) days prior to the expiration of the then-current term');
        System.assertEquals('Auto-renew (60-day)', sixty.Renewal_Terms__c);
    }

    private static Order_Form_Extraction__c blankRenewalRow(String quote, String clause) {
        Opportunity opp = insertOpp('Blank Renewal ' + Crypto.getRandomInteger(), 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Renewal_Terms' => null,
            'Extract_Evidence' => new Map<String, Object>{
                'Renewal_Terms' => new Map<String, Object>{ 'quote' => quote, 'clause' => clause }
            }
        });
        return OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
    }

    @isTest
    static void renewal_blankAnswerTakesTheNoticeItsOwnQuoteStates() {
        // RKS: the order form is silent; the model quoted the incorporated online T&Cs 14(a) yet answered null.
        Order_Form_Extraction__c rks = blankRenewalRow('This Agreement will automatically renew for additional '
            + 'successive terms equal to the length of the Initial Subscription Period unless earlier terminated pursuant '
            + 'to this Agreement\'s express provisions or either party gives the other party written notice of '
            + 'non-renewal at least thirty (30) days prior to the expiration of the then-current term',
            'Rogo Terms & Conditions (online) Section 14(a)');
        System.assertEquals('Auto-renew (30-day)', rks.Renewal_Terms__c);
        System.assert(rks.Derived_Fields__c.contains('Renewal_Terms'), rks.Derived_Fields__c);

        // No stated notice (Peel Hunt), a price-increase notice, or a count without non-renewal wording: stays blank.
        System.assertEquals(null, blankRenewalRow('The Agreement will automatically renew at Rogo\'s then-current list '
            + 'pricing unless otherwise mutually agreed.', 'Order Form').Renewal_Terms__c);
        System.assertEquals(null, blankRenewalRow('The Agreement renews automatically. Rogo will give sixty (60) days '
            + 'notice of any price increase.', 'Order Form').Renewal_Terms__c);
        System.assertEquals(null, blankRenewalRow('The Agreement renews automatically for successive 12-month terms; '
            + 'the renewal term starts 30 days after delivery.', 'Order Form').Renewal_Terms__c);
        // A non-allowed period stays blank too.
        System.assertEquals(null, blankRenewalRow('Auto-renews unless either party gives notice of non-renewal at least '
            + 'forty-five (45) days prior to the end of the term.', 'MSA 9').Renewal_Terms__c);
    }

    @isTest
    static void cancellationAndUsageTerms_haveTheirOwnFields() {
        // JPM-style terms that used to land only in Special_Terms, plus a usage-based paper's terms.
        Opportunity opp = insertOpp('Protections ' + Crypto.getRandomInteger(), 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell',
                'Non_Cancellable' => 'Yes',
                'Non_Cancellable_Terms' => 'This Order Form is non-cancellable for the Initial Subscription Period.',
                'Termination_For_Convenience' => 'customer',
                'Termination_For_Convenience_Notice_Days' => 30,
                'Termination_For_Convenience_Terms' => 'JPMC may terminate for convenience on thirty (30) days notice and shall pay the Total Annual Fees for the Initial Schedule Term.',
                'User_Reduction_Right' => 'Yes',
                'User_Reduction_Floor' => 2500,
                'User_Reduction_Terms' => 'At the end of the first contract year JPMC may True-Down to no less than 2,500 Authorized Users by Amendment.',
                'Usage_Allocations' => new List<Object>{
                    new Map<String, Object>{ 'group' => 'Investment Banking Division', 'credits' => 50000000, 'period' => 'year',
                        'quote' => 'Investment Banking Division: 50,000,000 Credits per year' },
                    new Map<String, Object>{ 'group' => '', 'credits' => 1 } },
                'Credit_Order_Of_Use' => 'Free credits first',
                'Credit_Order_Of_Use_Terms' => 'Complimentary Credits are consumed before paid Credits.',
                'Non_Refundable' => 'Yes',
                'Non_Refundable_Terms' => 'All Fees paid for Credits are non-refundable except as expressly set forth in this Agreement.',
                'Overage_Billing_Frequency' => 'Quarterly',
                'Overage_Cap' => 'No overage without written agreement',
                'Overage_Terms' => 'Overage is invoiced quarterly in arrears.',
                'Usage_Notice_Threshold_Percent' => 80,
                'Usage_Notice_Terms' => 'Upon Customer reaching eighty percent (80%) utilization Rogo shall notify Customer in writing.',
                'Usage_Statement_Frequency' => 'Self-serve dashboard',
                'Dispute_Window_Days' => 30,
                'Usage_Statement_Terms' => 'Customer may dispute usage within thirty (30) days of the invoice.'
            }));
        System.assertEquals('Yes', row.Non_Cancellable__c);
        System.assert(row.Non_Cancellable_Terms__c.startsWith('This Order Form is non-cancellable'));
        System.assertEquals('Customer', row.Termination_For_Convenience__c, 'matched whatever the case');
        System.assertEquals(30, row.Termination_Convenience_Notice_Days__c);
        System.assert(row.Termination_Convenience_Terms__c.contains('Total Annual Fees'));
        System.assertEquals('Yes', row.User_Reduction_Right__c);
        System.assertEquals(2500, row.User_Reduction_Floor__c);
        System.assert(row.User_Reduction_Terms__c.contains('True-Down'));
        List<Object> groups = (List<Object>) JSON.deserializeUntyped(row.Usage_Allocations__c);
        System.assertEquals(1, groups.size(), 'an allocation without a group name is dropped');
        System.assertEquals('Investment Banking Division', ((Map<String, Object>) groups[0]).get('group'));
        System.assertEquals('Free credits first', row.Credit_Order_Of_Use__c);
        System.assertEquals('Yes', row.Non_Refundable__c);
        System.assert(row.Non_Refundable_Terms__c.contains('except as expressly set forth'));
        System.assertEquals('Quarterly', row.Overage_Billing_Frequency__c);
        System.assertEquals('No overage without written agreement', row.Overage_Cap__c);
        System.assertEquals(80, row.Usage_Notice_Threshold_Percent__c);
        System.assertEquals('Self-serve dashboard', row.Usage_Statement_Frequency__c);
        System.assertEquals(30, row.Dispute_Window_Days__c);
        System.assert(row.Usage_Statement_Terms__c.contains('thirty (30) days'));

        // An answer outside the allowed values is left blank with an issue, never mapped to the closest value.
        Opportunity opp2 = insertOpp('Protections ' + Crypto.getRandomInteger(), 'Closed Won');
        Order_Form_Extraction__c odd = OrderFormExtractionJob.buildFromResponseBody(opp2.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business',
                'Termination_For_Convenience' => 'Mutual with 90 days', 'Usage_Notice_Threshold_Percent' => 180 }));
        System.assertEquals(null, odd.Termination_For_Convenience__c);
        System.assert(odd.Extraction_Issues__c.contains('[enum_gap] Termination_For_Convenience'), odd.Extraction_Issues__c);
        System.assertEquals(null, odd.Usage_Notice_Threshold_Percent__c, 'not a percentage');
        System.assertEquals(null, odd.Non_Cancellable__c, 'not answered: blank, not Not specified');
    }

    @isTest
    static void creditTransitionPeriod_isKeptWithItsClause() {
        // Jefferies: credits are not deducted through October 14, 2026, inclusive.
        Opportunity opp = insertOpp('Transition ' + Crypto.getRandomInteger(), 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Renewal',
                'Credit_Transition_End_Date' => '2026-10-14',
                'Credit_Transition_Terms' => 'Transition Period. Notwithstanding anything to the contrary, commencing as '
                    + 'of the Effective Date of this Order Form through October 14, 2026, inclusive ("Transition Period"), '
                    + 'Credits will not be deducted from the Initial Credit Allocation set forth above.'
            }));
        System.assertEquals(Date.newInstance(2026, 10, 14), row.Credit_Transition_End_Date__c);
        System.assert(row.Credit_Transition_Terms__c.startsWith('Transition Period.'), row.Credit_Transition_Terms__c);

        // A date without its clause is not kept.
        Opportunity opp2 = insertOpp('Transition ' + Crypto.getRandomInteger(), 'Closed Won');
        Order_Form_Extraction__c bare = OrderFormExtractionJob.buildFromResponseBody(opp2.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'Renewal', 'Credit_Transition_End_Date' => '2026-10-14' }));
        System.assertEquals(null, bare.Credit_Transition_End_Date__c);
    }

    @isTest
    static void renewal_genuineManualAnswersStay() {
        System.assertEquals('Manual renewal', renewalRow('The Agreement will not automatically renew. Any renewal '
            + 'must be agreed in writing.').Renewal_Terms__c);
        // Redlined template: "automatically" struck, the non-renewal tail kept.
        System.assertEquals('Manual renewal', renewalRow('This Agreement will renew by mutual written agreement for '
            + 'additional successive terms ... or either party gives written notice of non-renewal at least thirty (30) '
            + 'days prior').Renewal_Terms__c);
        System.assertEquals('Manual renewal', renewalRow('The Agreement will automatically renew only upon the mutual '
            + 'consent of both Rogo and the Customer.').Renewal_Terms__c);
        System.assertEquals('Manual renewal', renewalRow('Customer shall have the option, but not the obligation, '
            + 'to renew for two (2) one-year renewal terms.').Renewal_Terms__c);
    }

    private static Order_Form_Extraction__c seatAddsRow(Object stated, String terms) {
        Opportunity opp = insertOpp('Seat Adds ' + Crypto.getRandomInteger(), 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Seat_Adds_By_Email' => stated,
            'Seat_Adds_By_Email_Terms' => terms
        });
        return OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
    }

    @isTest
    static void seatAddsByEmail_keptWhenItsSentenceNamesTheRoute() {
        String clause = 'Customer may purchase additional Authorized Users at any time by emailing sales@rogo.ai or '
            + 'contacting Customer\'s designated Account Executive, prorated for the remaining term.';
        Order_Form_Extraction__c row = seatAddsRow(true, clause);
        System.assertEquals(true, row.Seat_Adds_By_Email__c);
        System.assertEquals(clause, row.Seat_Adds_By_Email_Terms__c);

        Order_Form_Extraction__c unsupported = seatAddsRow(true, 'Additional seats per the Agreement.');
        System.assertEquals(false, unsupported.Seat_Adds_By_Email__c);
        System.assertEquals(null, unsupported.Seat_Adds_By_Email_Terms__c);
        System.assert(unsupported.Derived_Fields__c.contains('Seat_Adds_By_Email'), unsupported.Derived_Fields__c);

        Order_Form_Extraction__c silent = seatAddsRow(null, null);
        System.assertEquals(false, silent.Seat_Adds_By_Email__c);
        System.assertEquals(null, silent.Seat_Adds_By_Email_Terms__c);
    }

    private static Opportunity pairOpp(Id accountId, String type, Integer daysAgo, Decimal arr) {
        Opportunity o = new Opportunity(Name = type + ' pair ' + daysAgo, StageName = 'Closed Won', AccountId = accountId,
            Type = type, CloseDate = Date.today().addDays(-daysAgo), Annual_Recurring_Revenue__c = arr);
        insertOppSafely(o);
        return o;
    }

    private static Order_Form_Extraction__c pairRow(Opportunity o, Decimal total, Decimal base, Decimal inc) {
        return insertExtraction(o.Id, new Map<String, Object>{
            'Type__c' => o.Type, 'Is_Current__c' => true, 'Extraction_Status__c' => 'Incomplete',
            'Annual_Recurring_Revenue__c' => total, 'Base_ARR__c' => base, 'Incremental_ARR__c' => inc,
            'Extract_Evidence__c' => '{}' });
    }

    @isTest
    static void renewalUpsellSplit_expansionCountsOnTheUpsell() {
        // BaseRock: one paper says 66k; the renewal booked flat at 45k (its
        // Expected Renewal) and the growth was sold on the "Renewal Upsell".
        Account a = new Account(Name = 'Pair A');
        insert a;
        Opportunity ren = pairOpp(a.Id, 'Renewal', 5, 45000);
        Opportunity up = pairOpp(a.Id, 'Upsell', 5, 21000);
        Order_Form_Extraction__c renRow = pairRow(ren, 66000, 45000, 21000);
        Order_Form_Extraction__c upRow = pairRow(up, 66000, null, 0);

        Test.startTest();
        RenewalUpsellSplit.applyForOpportunities(new Set<Id>{ ren.Id });
        List<Order_Form_Extraction__c> again = RenewalUpsellSplit.planForAccounts(new Set<Id>{ a.Id });
        Test.stopTest();

        Order_Form_Extraction__c r = [SELECT Incremental_ARR__c, Derived_Fields__c, Extract_Evidence__c FROM Order_Form_Extraction__c WHERE Id = :renRow.Id];
        Order_Form_Extraction__c u = [SELECT Incremental_ARR__c, Derived_Fields__c FROM Order_Form_Extraction__c WHERE Id = :upRow.Id];
        System.assertEquals(0, r.Incremental_ARR__c, 'the renewal shows only its own change');
        System.assertEquals(21000, u.Incremental_ARR__c, 'the expansion counts on the upsell');
        System.assert(r.Derived_Fields__c.contains(RenewalUpsellSplit.MARK));
        System.assert(r.Extract_Evidence__c.contains('counts there'), r.Extract_Evidence__c);
        System.assert(again.isEmpty(), 'idempotent: ' + again);
    }

    @isTest
    static void renewalUpsellSplit_upsellKeepsItsOwnStatedIncrement() {
        // Raymond James: both rows counted the expansion; the upsell's own paper
        // states 1.38M, the renewal booked flat at 120k.
        Account a = new Account(Name = 'Pair B');
        insert a;
        Opportunity ren = pairOpp(a.Id, 'Renewal', 3, 120000);
        Opportunity up = pairOpp(a.Id, 'Upsell', 0, 1380000);
        Order_Form_Extraction__c renRow = pairRow(ren, 1530000, 120000, 1410000);
        Order_Form_Extraction__c upRow = pairRow(up, 1500000, 120000, 1380000);

        Test.startTest();
        RenewalUpsellSplit.applyForOpportunities(new Set<Id>{ up.Id });
        Test.stopTest();

        System.assertEquals(0, [SELECT Incremental_ARR__c FROM Order_Form_Extraction__c WHERE Id = :renRow.Id].Incremental_ARR__c);
        System.assertEquals(1380000, [SELECT Incremental_ARR__c FROM Order_Form_Extraction__c WHERE Id = :upRow.Id].Incremental_ARR__c);
    }

    @isTest
    static void renewalUpsellSplit_separatePapersAndDistantUpsellsAreLeftAlone() {
        Account a = new Account(Name = 'Pair C');
        insert a;
        // Peryton: the renewal paper is just the renewal; the upsell has its own paper.
        Opportunity ren = pairOpp(a.Id, 'Renewal', 10, 20000);
        Opportunity up = pairOpp(a.Id, 'Upsell', 10, 5000);
        pairRow(ren, 20000, 20000, 0);
        pairRow(up, 25000, 20000, 5000);
        // A renewal whose paper grew, with the only upsell a month away.
        Account b = new Account(Name = 'Pair D');
        insert b;
        Opportunity ren2 = pairOpp(b.Id, 'Renewal', 60, 30000);
        Opportunity up2 = pairOpp(b.Id, 'Upsell', 20, 0);
        pairRow(ren2, 40000, 30000, 10000);
        pairRow(up2, 40000, null, 0);

        Test.startTest();
        List<Order_Form_Extraction__c> plan = RenewalUpsellSplit.planForAccounts(new Set<Id>{ a.Id, b.Id });
        Test.stopTest();

        System.assert(plan.isEmpty(), String.valueOf(RenewalUpsellSplit.notes));
    }

    @isTest
    static void rest_doPost_createsExtraction() {
        Opportunity opp = insertOpp('Large Doc REST', 'Closed Won');
        OrderFormExtractionRest.Payload p = new OrderFormExtractionRest.Payload();
        p.opportunityId = opp.Id;
        p.contentDocumentIds = new List<Id>();
        p.responseBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business', 'Seat_Licenses' => 3
        });

        RestRequest req = new RestRequest();
        req.httpMethod = 'POST';
        req.requestBody = Blob.valueOf(JSON.serialize(p));
        RestContext.request = req;
        RestContext.response = new RestResponse();

        Test.startTest();
        OrderFormExtractionRest.ApiResult res = OrderFormExtractionRest.doPost();
        Test.stopTest();

        System.assertEquals('Success', res.status);
        System.assertNotEquals(null, res.extractionId);
        System.assertEquals(1, [SELECT COUNT() FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id]);
    }

    @isTest
    static void rest_doPost_nullOpportunityReturnsError() {
        OrderFormExtractionRest.Payload p = new OrderFormExtractionRest.Payload();
        p.contentDocumentIds = new List<Id>();
        p.responseBody = 'x';

        RestRequest req = new RestRequest();
        req.httpMethod = 'POST';
        req.requestBody = Blob.valueOf(JSON.serialize(p));   // opportunityId is null
        RestContext.request = req;
        RestContext.response = new RestResponse();

        Test.startTest();
        OrderFormExtractionRest.ApiResult res = OrderFormExtractionRest.doPost();
        Test.stopTest();

        System.assertEquals('Error', res.status);
        System.assertEquals(null, res.extractionId);
    }

    @isTest
    static void rest_doPost_malformedBodyReturnsError() {
        RestRequest req = new RestRequest();
        req.httpMethod = 'POST';
        req.requestBody = Blob.valueOf('this is not json');   // forces the catch
        RestContext.request = req;
        RestContext.response = new RestResponse();

        Test.startTest();
        OrderFormExtractionRest.ApiResult res = OrderFormExtractionRest.doPost();
        Test.stopTest();

        System.assertEquals('Error', res.status);
    }

    // ===== Doc relevance ranking (heap-budget drop order) =====

    @isTest
    static void docRelevanceRank_ordersComplianceDocsFirst() {
        // Order form = most important (0); DPA/subprocessor = 1; MSA/MSSA = 2;
        // NDA/W-9 = drop first (9); anything else = middle (5).
        System.assertEquals(0, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Rogo Order Form')));
        System.assertEquals(0, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Customer Agreement Form vFinal')));
        System.assertEquals(1, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Customer DPA')));
        // subprocessor beats the addendum keyword (rank 1, not 2)
        System.assertEquals(1, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Subprocessor Addendum')));
        System.assertEquals(2, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__MSSA Executed')));
        System.assertEquals(2, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Master Services Agreement')));
        System.assertEquals(9, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Mutual NDA')));
        System.assertEquals(5, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'signed__Kickoff Notes')));
        System.assertEquals(5, OrderFormExtractionJob.docRelevanceRank(new ContentVersion()));
    }

    @isTest
    static void docRelevanceRank_invoicesRankWithIncidentals() {
        System.assertEquals(8, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'Rogo Invoice - JPMorgan Chase PO 2026.08.21')));
        // "subscription" would otherwise make it an agreement (2)
        System.assertEquals(8, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'Invoice - Annual Subscription 2026')));
        System.assertEquals(8, OrderFormExtractionJob.docRelevanceRank(new ContentVersion(Title = 'Payment Receipt')));
    }

    @isTest
    static void dropPriority_baseContractsSitBetweenCurrentFiles() {
        // Current deal: order form < agreements < unknown-titled.
        System.assert(OrderFormExtractionJob.dropPriority(2, true) < OrderFormExtractionJob.dropPriority(5, true));
        // A current unknown-titled file (often the real order form) beats the base MSA...
        System.assert(OrderFormExtractionJob.dropPriority(5, true) < OrderFormExtractionJob.dropPriority(0, false));
        System.assert(OrderFormExtractionJob.dropPriority(5, true) < OrderFormExtractionJob.dropPriority(2, false));
        // ...but the base contracts beat the current deal's invoices, NDAs and duplicates.
        System.assert(OrderFormExtractionJob.dropPriority(2, false) < OrderFormExtractionJob.dropPriority(8, true));
        System.assert(OrderFormExtractionJob.dropPriority(2, false) < OrderFormExtractionJob.dropPriority(9, true));
        // Other base files go last.
        System.assert(OrderFormExtractionJob.dropPriority(9, true) < OrderFormExtractionJob.dropPriority(5, false));
    }

    @isTest
    static void twinDetection_matchesSignedAndUnsignedCopies() {
        System.assert(OrderFormExtractionJob.isSignedCopy('signed__Rogo Order Form - Acme'));
        System.assert(OrderFormExtractionJob.isSignedCopy('Rogo-William_Blair_MSA (Fully Executed)'));
        System.assert(OrderFormExtractionJob.isSignedCopy('15804 Rogo Vince [Rogo Countersigned]'));
        System.assert(!OrderFormExtractionJob.isSignedCopy('Rogo Order Form - Acme'));
        System.assert(!OrderFormExtractionJob.isSignedCopy('Unsigned draft'));
        System.assert(!OrderFormExtractionJob.isSignedCopy('Designed deck'));
        System.assertEquals(
            OrderFormExtractionJob.twinKey('Rogo Order Form - Acme'),
            OrderFormExtractionJob.twinKey('signed__Rogo_Order_Form_-_Acme (1)'));
        System.assertEquals(
            OrderFormExtractionJob.twinKey('Rogo_MSA'),
            OrderFormExtractionJob.twinKey('Rogo MSA (Fully Executed)'));
        System.assertNotEquals(
            OrderFormExtractionJob.twinKey('Rogo Order Form - Acme'),
            OrderFormExtractionJob.twinKey('signed__Rogo Order Form - Beta'));
    }

    private static List<Id> docIdsOn(Set<Id> entityIds) {
        List<Id> ids = new List<Id>();
        for (ContentDocumentLink cdl : [
            SELECT ContentDocumentId FROM ContentDocumentLink WHERE LinkedEntityId IN :entityIds
        ]) {
            ids.add(cdl.ContentDocumentId);
        }
        return ids;
    }

    @isTest
    static void classifyFiles_usesMetadataAndDemotesUnsignedTwin() {
        Opportunity opp = insertOpp('Twin Files', '4 - Proposal');
        attachSignedFile(opp.Id, 'Rogo Order Form - Acme');
        attachSignedFile(opp.Id, 'signed__Rogo Order Form - Acme');
        attachSignedFile(opp.Id, 'Kickoff Notes');
        List<Id> docIds = docIdsOn(new Set<Id>{ opp.Id });

        Map<Id, ContentVersion> versions = OrderFormExtractionJob.loadLatestVersionsByDoc(docIds);
        // File selection must not load the file bytes.
        try {
            Blob b = versions.values()[0].VersionData;
            System.assert(false, 'VersionData should not be queried for selection');
        } catch (SObjectException e) {
            System.assert(true);
        }

        List<OrderFormExtractionJob.RankedDoc> chosen = new List<OrderFormExtractionJob.RankedDoc>();
        List<String> skipped = new List<String>();
        OrderFormExtractionJob.classifyFilesBySource(docIds, versions, opp.Id, null, chosen, skipped);

        System.assertEquals(3, chosen.size());
        System.assert(skipped.isEmpty(), String.valueOf(skipped));
        System.assertEquals('signed__Rogo Order Form - Acme', chosen[0].cv.Title);
        System.assertEquals('Kickoff Notes', chosen[1].cv.Title);
        System.assertEquals('Rogo Order Form - Acme', chosen[2].cv.Title, 'unsigned copy of a signed file goes last');
        for (OrderFormExtractionJob.RankedDoc rd : chosen) System.assert(rd.isCurrent);
    }

    @isTest
    static void buildRequestBody_splicesEachFileIntoValidJson() {
        Opportunity baseOpp = insertOpp('Splice Base', 'Closed Won');
        attachSignedFile(baseOpp.Id, 'signed__Base MSA', 'pdf', Blob.valueOf('%PDF-1.4 base msa'));
        Opportunity opp = new Opportunity(Name = 'Splice Upsell', StageName = '5 - Contracting',
            CloseDate = Date.today(), Base_Opportunity__c = baseOpp.Id);
        insert opp;
        attachSignedFile(opp.Id, 'signed__MSA', 'pdf', Blob.valueOf('%PDF-1.4 current msa'));
        attachSignedFile(opp.Id, 'signed__Order Form', 'pdf', Blob.valueOf('%PDF-1.4 current order form'));
        List<Id> docIds = docIdsOn(new Set<Id>{ opp.Id, baseOpp.Id });

        List<OrderFormExtractionJob.RankedDoc> chosen = new List<OrderFormExtractionJob.RankedDoc>();
        List<String> skipped = new List<String>();
        OrderFormExtractionJob.classifyFilesBySource(docIds,
            OrderFormExtractionJob.loadLatestVersionsByDoc(docIds), opp.Id, baseOpp.Id, chosen, skipped);
        List<ContentVersion> currentFiles = new List<ContentVersion>();
        List<ContentVersion> baseFiles = new List<ContentVersion>();
        String body = OrderFormExtractionJob.buildRequestBody(chosen, opp.Id,
            OrderFormExtractionJob.loadParentOpp(opp.Id), currentFiles, baseFiles, skipped);

        System.assertEquals(2, currentFiles.size());
        System.assertEquals(1, baseFiles.size());
        System.assert(!body.contains('@@OFE_FILE_'), 'every placeholder is replaced');

        Map<String, Object> req = (Map<String, Object>) JSON.deserializeUntyped(body);
        System.assertEquals(false, String.isBlank((String) req.get('system')));
        List<Object> content = (List<Object>) ((Map<String, Object>) ((List<Object>) req.get('messages'))[0]).get('content');
        List<String> data = new List<String>();
        List<String> labels = new List<String>();
        for (Object o : content) {
            Map<String, Object> block = (Map<String, Object>) o;
            if ('document'.equals(block.get('type'))) {
                data.add((String) ((Map<String, Object>) block.get('source')).get('data'));
            } else if (((String) block.get('text')).startsWith('FILE ')) {
                labels.add((String) block.get('text'));
            }
        }
        // Current deal first (order form ahead of MSA), then the parent context file.
        System.assertEquals(new List<String>{
            EncodingUtil.base64Encode(Blob.valueOf('%PDF-1.4 current order form')),
            EncodingUtil.base64Encode(Blob.valueOf('%PDF-1.4 current msa')),
            EncodingUtil.base64Encode(Blob.valueOf('%PDF-1.4 base msa'))
        }, data);
        System.assertEquals('FILE 1 (CURRENT DEAL): signed__Order Form', labels[0]);
        System.assertEquals('FILE 3 (PARENT CONTEXT): signed__Base MSA', labels[2]);
    }

    @isTest
    static void buildRequestBody_dropsFileThatWouldNotFitHeap() {
        Opportunity opp = insertOpp('Heap Drop', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__Order Form', 'pdf', Blob.valueOf('%PDF-1.4 small order form'));
        attachSignedFile(opp.Id, 'Kickoff Notes', 'pdf', Blob.valueOf('x'.repeat(600000)));
        List<Id> docIds = docIdsOn(new Set<Id>{ opp.Id });

        List<OrderFormExtractionJob.RankedDoc> chosen = new List<OrderFormExtractionJob.RankedDoc>();
        List<String> skipped = new List<String>();
        OrderFormExtractionJob.classifyFilesBySource(docIds,
            OrderFormExtractionJob.loadLatestVersionsByDoc(docIds), opp.Id, null, chosen, skipped);
        System.assertEquals(2, chosen.size());

        // Room for the small order form, nowhere near room for the 600KB file
        // (which needs ~1.6MB more: its encoded text plus its copy in the body).
        Integer skeleton = OrderFormExtractionJob.loadPrompt().length() + OrderFormExtractionJob.SKELETON_SLACK_CHARS;
        OrderFormExtractionJob.heapLimitOverride = Limits.getHeapSize() + 2 * skeleton
            + OrderFormExtractionJob.HEAP_RESERVE_BYTES + 500000;
        List<ContentVersion> currentFiles = new List<ContentVersion>();
        List<ContentVersion> baseFiles = new List<ContentVersion>();
        String body = OrderFormExtractionJob.buildRequestBody(chosen, opp.Id,
            OrderFormExtractionJob.loadParentOpp(opp.Id), currentFiles, baseFiles, skipped);

        System.assertNotEquals(null, body);
        System.assertEquals(1, currentFiles.size());
        System.assertEquals('signed__Order Form', currentFiles[0].Title);
        System.assertEquals(1, skipped.size());
        System.assert(skipped[0].startsWith('Kickoff Notes (dropped to fit memory'), skipped[0]);
    }

    @isTest
    static void extractionJob_noFileFitsHeap_recordsDropWithoutCallout() {
        Opportunity opp = insertOpp('Heap None', '4 - Proposal');
        attachSignedFile(opp.Id, 'signed__Order Form');
        List<Id> docIds = docIdsOn(new Set<Id>{ opp.Id });

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business' });
        Test.setMock(HttpCalloutMock.class, mock);
        OrderFormExtractionJob.heapLimitOverride = 1;

        Order_Form_Extraction__c row = OrderFormExtractionJob.buildExtraction(opp.Id, docIds);

        System.assertEquals('No Document', row.Extraction_Status__c);
        System.assertEquals(true, row.Docs_Dropped__c);
        System.assert(row.Error_Message__c.contains('dropped to fit memory'), row.Error_Message__c);
        System.assertEquals(0, mock.callCount);
    }

    // ===== Picklist mapper =====

    @isTest
    static void picklistMapper_directValues() {
        // Renewal terms - all branches
        System.assertEquals('Auto-renew (90-day)', OrderFormPicklistMapper.mapRenewalTerms('renews unless 90 days notice'));
        System.assertEquals('Auto-renew (60-day)', OrderFormPicklistMapper.mapRenewalTerms('auto with 60 day notice'));
        System.assertEquals('Auto-renew (30-day)', OrderFormPicklistMapper.mapRenewalTerms('30 day auto'));
        // No notice period stated (or another one): an enum gap, never a 30-day default.
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms('evergreen'));
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms('auto-renews each term'));
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms('auto-renews; 45 days notice'));
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms('auto-renews; 120 days notice'));
        System.assertEquals('Manual renewal', OrderFormPicklistMapper.mapRenewalTerms('mutual written agreement'));
        System.assertEquals('Manual renewal', OrderFormPicklistMapper.mapRenewalTerms('will not auto-renew'));
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms(null));
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms('   '));
        System.assertEquals(null, OrderFormPicklistMapper.mapRenewalTerms('whatever'));

        // Credit terms - all 4 Net values plus negative
        System.assertEquals('Net-15', OrderFormPicklistMapper.mapCreditTerms('NET-15'));
        System.assertEquals('Net-30', OrderFormPicklistMapper.mapCreditTerms('Net 30 days'));
        System.assertEquals('Net-45', OrderFormPicklistMapper.mapCreditTerms('payable Net 45'));
        System.assertEquals('Net-60', OrderFormPicklistMapper.mapCreditTerms('NET60'));
        System.assertEquals(null, OrderFormPicklistMapper.mapCreditTerms('whenever'));
        System.assertEquals(null, OrderFormPicklistMapper.mapCreditTerms(null));

        // Subscription schedule - all 4 cadences
        System.assertEquals('Annual', OrderFormPicklistMapper.mapSubscriptionSchedule('Billed annually'));
        System.assertEquals('Annual', OrderFormPicklistMapper.mapSubscriptionSchedule('yearly'));
        System.assertEquals('Quarterly', OrderFormPicklistMapper.mapSubscriptionSchedule('every quarter'));
        System.assertEquals('Monthly', OrderFormPicklistMapper.mapSubscriptionSchedule('monthly invoicing'));
        System.assertEquals('Bi-Annual', OrderFormPicklistMapper.mapSubscriptionSchedule('bi-annual cadence'));
        System.assertEquals('Bi-Annual', OrderFormPicklistMapper.mapSubscriptionSchedule('semi-annual'));
        System.assertEquals(null, OrderFormPicklistMapper.mapSubscriptionSchedule(null));
        System.assertEquals(null, OrderFormPicklistMapper.mapSubscriptionSchedule('unknown'));

        // Payment terms - all 4
        System.assertEquals('Annual', OrderFormPicklistMapper.mapPaymentTerms('billed annually'));
        System.assertEquals('Semi-Annual', OrderFormPicklistMapper.mapPaymentTerms('Semi-Annual installments'));
        System.assertEquals('Quarterly', OrderFormPicklistMapper.mapPaymentTerms('quarterly payment'));
        System.assertEquals('Monthly', OrderFormPicklistMapper.mapPaymentTerms('paid monthly'));
        System.assertEquals(null, OrderFormPicklistMapper.mapPaymentTerms(null));
        System.assertEquals(null, OrderFormPicklistMapper.mapPaymentTerms('weekly'));

        // Type - hit all branches
        System.assertEquals('Pilot', OrderFormPicklistMapper.mapType('Proof of Concept'));
        System.assertEquals('Pilot', OrderFormPicklistMapper.mapType('30-day Trial'));
        System.assertEquals('Pilot', OrderFormPicklistMapper.mapType('POC agreement'));
        System.assertEquals('Renewal', OrderFormPicklistMapper.mapType('annual renewal'));
        System.assertEquals('Upsell', OrderFormPicklistMapper.mapType('expansion order'));
        System.assertEquals('Upsell', OrderFormPicklistMapper.mapType('Add-On Seats'));
        System.assertEquals('Downsell', OrderFormPicklistMapper.mapType('seat reduction'));
        System.assertEquals('Contract Restructure', OrderFormPicklistMapper.mapType('contract restructure'));
        System.assertEquals('Debooking', OrderFormPicklistMapper.mapType('debooking event'));
        System.assertEquals('New Business', OrderFormPicklistMapper.mapType('NEW BUSINESS'));
        System.assertEquals('New Business', OrderFormPicklistMapper.mapType('new logo'));
        System.assertEquals(null, OrderFormPicklistMapper.mapType(null));
        System.assertEquals(null, OrderFormPicklistMapper.mapType('mystery'));

        // Package tier
        System.assertEquals('Enterprise', OrderFormPicklistMapper.mapPackageTier('Enterprise package'));
        System.assertEquals('Team', OrderFormPicklistMapper.mapPackageTier('team tier'));
        System.assertEquals('Basic', OrderFormPicklistMapper.mapPackageTier('Basic subscription'));
        System.assertEquals('Custom', OrderFormPicklistMapper.mapPackageTier('bespoke arrangement'));
        System.assertEquals(null, OrderFormPicklistMapper.mapPackageTier(null));
        System.assertEquals(null, OrderFormPicklistMapper.mapPackageTier('mystery'));

        // Pricing structure - all branches
        System.assertEquals('Seats: Unlimited Usage, No Throttling', OrderFormPicklistMapper.mapPricingStructure('Seats: Unlimited Usage, No Throttling'));
        System.assertEquals('Seats: Unlimited Usage, with Throttling', OrderFormPicklistMapper.mapPricingStructure('unlimited usage subject to fair use'));
        System.assertEquals('Seats: Unlimited Usage, with Throttling', OrderFormPicklistMapper.mapPricingStructure('unlimited with rate limits'));
        System.assertEquals('Seats: Unlimited Usage, No Throttling', OrderFormPicklistMapper.mapPricingStructure('unlimited seats'));
        System.assertEquals('Seats: Credit-Based Usage', OrderFormPicklistMapper.mapPricingStructure('per-seat credits'));
        System.assertEquals('ELA: Credit-Based Usage', OrderFormPicklistMapper.mapPricingStructure('Enterprise license with credit pool'));
        System.assertEquals('ELA: Unlimited Usage, No Throttling', OrderFormPicklistMapper.mapPricingStructure('Enterprise License, unlimited'));
        System.assertEquals('ELA: Unlimited Usage, with Throttling', OrderFormPicklistMapper.mapPricingStructure('ELA unlimited subject to fair use throttling'));
        System.assertEquals('Custom', OrderFormPicklistMapper.mapPricingStructure('Custom pricing arrangement'));
        System.assertEquals(null, OrderFormPicklistMapper.mapPricingStructure(null));
        System.assertEquals(null, OrderFormPicklistMapper.mapPricingStructure('something weird'));
    }

    @isTest
    static void picklistMapper_publicityRights() {
        System.assertEquals('Yes', OrderFormPicklistMapper.mapPublicityRights('Yes'));
        System.assertEquals('Yes', OrderFormPicklistMapper.mapPublicityRights('Rogo is granted the right to use the logo'));
        System.assertEquals('No', OrderFormPicklistMapper.mapPublicityRights('No'));
        System.assertEquals('No', OrderFormPicklistMapper.mapPublicityRights('Rogo shall not use Customer marks'));
        System.assertEquals('With Conditions', OrderFormPicklistMapper.mapPublicityRights('With Conditions'));
        System.assertEquals('With Conditions', OrderFormPicklistMapper.mapPublicityRights('permitted with prior written consent'));
        System.assertEquals('With Conditions', OrderFormPicklistMapper.mapPublicityRights('allowed but Customer may opt out'));
        System.assertEquals('Not Mentioned', OrderFormPicklistMapper.mapPublicityRights('Not Mentioned'));
        System.assertEquals('Not Mentioned', OrderFormPicklistMapper.mapPublicityRights(null));
        System.assertEquals('Not Mentioned', OrderFormPicklistMapper.mapPublicityRights('   '));
    }

    // ===== v2 LLM-enablement-gate mappers =====

    @isTest
    static void picklistMapper_gateMappers() {
        // Yes / No / Not specified. "not specified" must win over the "no" substring.
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapYesNoNotSpecified(null));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapYesNoNotSpecified('not specified'));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapYesNoNotSpecified('silent'));
        System.assertEquals('Yes', OrderFormPicklistMapper.mapYesNoNotSpecified('Yes, prohibited'));
        System.assertEquals('Yes', OrderFormPicklistMapper.mapYesNoNotSpecified('true'));
        System.assertEquals('No', OrderFormPicklistMapper.mapYesNoNotSpecified('No'));
        System.assertEquals('No', OrderFormPicklistMapper.mapYesNoNotSpecified('false'));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapYesNoNotSpecified('maybe'));

        // Gate type - strictest wins.
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapGateType(null));
        System.assertEquals('Consent required', OrderFormPicklistMapper.mapGateType('prior written consent'));
        System.assertEquals('Consent required', OrderFormPicklistMapper.mapGateType('customer approval required'));
        System.assertEquals('Notify with objection', OrderFormPicklistMapper.mapGateType('notice with right to object'));
        System.assertEquals('Notify', OrderFormPicklistMapper.mapGateType('30 days notice'));
        System.assertEquals('None', OrderFormPicklistMapper.mapGateType('none'));
        System.assertEquals('None', OrderFormPicklistMapper.mapGateType('may freely engage'));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapGateType('ambiguous'));

        // Location gate.
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapLocationGate(null));
        System.assertEquals('Consent', OrderFormPicklistMapper.mapLocationGate('requires approval'));
        System.assertEquals('Notice', OrderFormPicklistMapper.mapLocationGate('notice required'));
        System.assertEquals('None', OrderFormPicklistMapper.mapLocationGate('processing anywhere'));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapLocationGate('unclear'));

        // Disclosure gate.
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapDisclosureGate(null));
        System.assertEquals('Consent', OrderFormPicklistMapper.mapDisclosureGate('consent needed'));
        System.assertEquals('Notify', OrderFormPicklistMapper.mapDisclosureGate('notify customer'));
        System.assertEquals('None', OrderFormPicklistMapper.mapDisclosureGate('no gate'));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapDisclosureGate('unclear'));

        // List location - default "Not listed".
        System.assertEquals('Not listed', OrderFormPicklistMapper.mapListLocation(null));
        System.assertEquals('Transaction document', OrderFormPicklistMapper.mapListLocation('in the transaction doc'));
        System.assertEquals('Trust page', OrderFormPicklistMapper.mapListLocation('on the trust page'));
        System.assertEquals('DPA appendix', OrderFormPicklistMapper.mapListLocation('DPA annex 3'));
        System.assertEquals('Order form', OrderFormPicklistMapper.mapListLocation('listed on the order form'));
        System.assertEquals('Schedule', OrderFormPicklistMapper.mapListLocation('Schedule B'));
        System.assertEquals('Not listed', OrderFormPicklistMapper.mapListLocation('nowhere'));

        // List granularity.
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapListGranularity(null));
        System.assertEquals('Service scoped', OrderFormPicklistMapper.mapListGranularity('service scoped'));
        System.assertEquals('Service scoped', OrderFormPicklistMapper.mapListGranularity('scoped by function'));
        System.assertEquals('Model', OrderFormPicklistMapper.mapListGranularity('per model'));
        System.assertEquals('Provider', OrderFormPicklistMapper.mapListGranularity('by vendor'));
        System.assertEquals('Not specified', OrderFormPicklistMapper.mapListGranularity('unclear'));

        // Confidence - default Low.
        System.assertEquals('Low', OrderFormPicklistMapper.mapConfidence(null));
        System.assertEquals('High', OrderFormPicklistMapper.mapConfidence('high confidence'));
        System.assertEquals('Medium', OrderFormPicklistMapper.mapConfidence('med'));
        System.assertEquals('Low', OrderFormPicklistMapper.mapConfidence('low'));
        System.assertEquals('Low', OrderFormPicklistMapper.mapConfidence('???'));
    }

    // ===== v2 subprocessor-list / evidence serialization =====

    @isTest
    static void mapSubprocessorListValue_allShapes() {
        // List of {name,scope,is_ai} objects -> JSON.
        List<Object> parties = new List<Object>{
            new Map<String, Object>{ 'name' => 'Anthropic', 'scope' => 'LLM inference', 'is_ai' => true },
            new Map<String, Object>{ 'name' => 'AWS', 'scope' => 'Hosting', 'is_ai' => false }
        };
        String asJson = OrderFormExtractionJob.mapSubprocessorListValue(parties);
        System.assert(asJson.startsWith('['), 'A party list should serialize to a JSON array');
        System.assert(asJson.contains('Anthropic') && asJson.contains('is_ai'), asJson);

        // Empty list -> null (nothing named).
        System.assertEquals(null, OrderFormExtractionJob.mapSubprocessorListValue(new List<Object>()));

        // Sentinel string -> stored as-is.
        System.assertEquals('By reference: https://rogo.ai/trust',
            OrderFormExtractionJob.mapSubprocessorListValue('By reference: https://rogo.ai/trust'));
        System.assertEquals('No sub-processors named in the executed documents.',
            OrderFormExtractionJob.mapSubprocessorListValue('No sub-processors named in the executed documents.'));

        // Blank / null -> null.
        System.assertEquals(null, OrderFormExtractionJob.mapSubprocessorListValue('   '));
        System.assertEquals(null, OrderFormExtractionJob.mapSubprocessorListValue(null));
    }

    @isTest
    static void asEvidenceString_objectAndString() {
        // JSON object {field:{clause,quote}} -> serialized JSON.
        Map<String, Object> ev = new Map<String, Object>{
            'Subprocessor_Gate_Type' => new Map<String, Object>{
                'clause' => 'MSA 10.5', 'quote' => 'prior written consent'
            }
        };
        String s = OrderFormExtractionJob.asEvidenceString(ev);
        System.assert(s.contains('prior written consent'), s);
        // Plain string -> as-is.
        System.assertEquals('legacy evidence', OrderFormExtractionJob.asEvidenceString('legacy evidence'));
        // Blank / null -> null.
        System.assertEquals(null, OrderFormExtractionJob.asEvidenceString('   '));
        System.assertEquals(null, OrderFormExtractionJob.asEvidenceString(null));
    }

    @isTest
    static void buildFromResponseBody_mapsGateFields() {
        Opportunity opp = insertOpp('Gate Fields Opp', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Resolved_Subprocessor_Term' => 'Subcontractor',
            'Subprocessor_Gate_Type' => 'prior written consent',
            'Consent_Revocable' => 'Yes',
            'Subprocessor_Objection_Consequence' => 'Customer may terminate for convenience',
            'Subprocessor_List_Location' => 'DPA appendix',
            'Subprocessor_List_Granularity' => 'by vendor',
            'AI_Model_Change_Gate_Days' => 45,
            'AI_Model_Change_Documentation' => 'Change log maintained on trust page',
            'AI_Model_Change_Carveout' => 'Emergency security patches exempt',
            'AI_Change_Reporting_Trigger' => 'Yes',
            'Processing_Location_Gate' => 'requires approval',
            'Approved_Locations' => 'US, EU',
            'Personal_Data_Disclosure_Gate' => 'notify customer',
            'Release_Notice_Days' => 30,
            'Release_Major_Notice_Days' => 90,
            'Customer_Can_Defer_Release' => 'No',
            'Material_Change_Notice' => 'Yes',
            'AI_Training_Prohibition' => 'Yes',
            'AI_Training_Flowdown_Required' => 'Yes',
            'Model_Capability_Floor' => 'not specified',
            'LLM_Gate_Confidence' => 'high'
        });

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(
            opp.Id, new List<Id>(), body);
        insert row;
        Test.stopTest();

        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals('Subcontractor', row.Resolved_Subprocessor_Term__c);
        System.assertEquals('Consent required', row.Subprocessor_Gate_Type__c);
        System.assertEquals('Yes', row.Consent_Revocable__c);
        System.assertEquals('DPA appendix', row.Subprocessor_List_Location__c);
        System.assertEquals('Provider', row.Subprocessor_List_Granularity__c);
        System.assertEquals(45, row.AI_Model_Change_Gate_Days__c);
        System.assertEquals('Yes', row.AI_Change_Reporting_Trigger__c);
        System.assertEquals('Consent', row.Processing_Location_Gate__c);
        System.assertEquals('US, EU', row.Approved_Locations__c);
        System.assertEquals('Notify', row.Personal_Data_Disclosure_Gate__c);
        System.assertEquals(30, row.Release_Notice_Days__c);
        System.assertEquals(90, row.Release_Major_Notice_Days__c);
        System.assertEquals('No', row.Customer_Can_Defer_Release__c);
        System.assertEquals('Yes', row.AI_Training_Prohibition__c);
        System.assertEquals('Not specified', row.Model_Capability_Floor__c);
        System.assertEquals('High', row.LLM_Gate_Confidence__c);
    }

    @isTest
    static void buildFromResponseBody_gateDefaultsWhenSilent() {
        // A response with no gate keys at all should still leave every restricted
        // gate picklist at its safe "silence" default (never null / invalid).
        Opportunity opp = insertOpp('Silent Gate Opp', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business' });

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(
            opp.Id, new List<Id>(), body);
        insert row;
        Test.stopTest();

        System.assertEquals('Not specified', row.Subprocessor_Gate_Type__c);
        System.assertEquals('Not specified', row.Consent_Revocable__c);
        System.assertEquals('Not listed', row.Subprocessor_List_Location__c);
        System.assertEquals('Not specified', row.Subprocessor_List_Granularity__c);
        System.assertEquals('Not specified', row.Processing_Location_Gate__c);
        System.assertEquals('Not specified', row.Personal_Data_Disclosure_Gate__c);
        System.assertEquals('Low', row.LLM_Gate_Confidence__c, 'Silence routes to review at Low confidence');
        System.assertEquals(null, row.AI_Model_Change_Gate_Days__c, 'No day count -> null, not 0');
    }

    // ===== Email sanitization (INVALID_EMAIL_ADDRESS guard) =====

    @isTest
    static void sanitizeEmail_takesFirstValidAddress() {
        // Two addresses jammed in one value -> take the first, so the Email
        // field accepts it instead of failing the whole upsert.
        System.assertEquals('ffontana@arcanopartners.com',
            OrderFormExtractionJob.sanitizeEmail('ffontana@arcanopartners.com / rrodriguez@arcanopartners.com'));
        System.assertEquals('a@x.com', OrderFormExtractionJob.sanitizeEmail('a@x.com, b@y.com'));
        // Extracts a valid address out of surrounding prose.
        System.assertEquals('jane.doe@example.co.uk',
            OrderFormExtractionJob.sanitizeEmail('Contact: jane.doe@example.co.uk (billing)'));
        // A single clean address passes through.
        System.assertEquals('sole@firm.com', OrderFormExtractionJob.sanitizeEmail('sole@firm.com'));
        // Nothing that looks like an email -> null (never a malformed string).
        System.assertEquals(null, OrderFormExtractionJob.sanitizeEmail('see attached'));
        System.assertEquals(null, OrderFormExtractionJob.sanitizeEmail('   '));
        System.assertEquals(null, OrderFormExtractionJob.sanitizeEmail(null));
    }

    @isTest
    static void buildFromResponseBody_sanitizesDoubleEmail() {
        // End-to-end: a double-email value must not blow up the insert.
        Opportunity opp = insertOpp('Double Email Opp', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Primary_Contact_Email' => 'ffontana@arcanopartners.com / rrodriguez@arcanopartners.com',
            'Billing_Contact_Email' => 'ap@arcanopartners.com; backup@arcanopartners.com'
        });

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(
            opp.Id, new List<Id>(), body);
        insert row; // would throw INVALID_EMAIL_ADDRESS without the sanitizer
        Test.stopTest();

        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals('ffontana@arcanopartners.com', row.Primary_Contact_Email__c);
        System.assertEquals('ap@arcanopartners.com', row.Billing_Contact_Email__c);
    }

    // ===== Retry on malformed-JSON output =====

    // Returns a malformed-JSON body on the first callout, a valid one after.
    public class TwoShotMock implements HttpCalloutMock {
        public String firstBody;
        public String secondBody;
        public Integer callCount = 0;
        public HttpResponse respond(HttpRequest req) {
            callCount++;
            HttpResponse r = new HttpResponse();
            r.setStatusCode(200);
            r.setHeader('Content-Type', 'application/json');
            r.setBody(callCount == 1 ? firstBody : secondBody);
            return r;
        }
    }

    @isTest
    static void extractionJob_retriesOnceOnMalformedJson() {
        Opportunity opp = insertOpp('Retry Opp', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        // First response: a text block whose JSON is invalid - a semicolon joins
        // two strings, exactly the SG failure. deserialize throws -> triggers retry.
        String badText = '{"Type": "New Business"; "note": "oops"}';
        String badBody = JSON.serialize(new Map<String, Object>{
            'model' => 'claude-sonnet-5', 'type' => 'message', 'role' => 'assistant',
            'content' => new List<Object>{ new Map<String, Object>{ 'type' => 'text', 'text' => badText } },
            'stop_reason' => 'end_turn'
        });
        String goodBody = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business', 'Seat_Licenses' => 9
        });

        TwoShotMock mock = new TwoShotMock();
        mock.firstBody = badBody;
        mock.secondBody = goodBody;

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Extraction_Status__c, Seat_Licenses__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id
            ORDER BY Extracted_At__c DESC LIMIT 1
        ];
        System.assertEquals(2, mock.callCount, 'A malformed first response must trigger exactly one retry');
        System.assertEquals('Success', row.Extraction_Status__c, 'The retry should recover to Success');
        System.assertEquals(9, row.Seat_Licenses__c, 'Fields come from the retry response');
    }

    @isTest
    static void extractionJob_parseFailsWhenBothAttemptsMalformed() {
        Opportunity opp = insertOpp('Retry Fail Opp', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        String badText = '{"Type": "New Business"; "x": 1}';
        String badBody = JSON.serialize(new Map<String, Object>{
            'model' => 'claude-sonnet-5', 'type' => 'message', 'role' => 'assistant',
            'content' => new List<Object>{ new Map<String, Object>{ 'type' => 'text', 'text' => badText } },
            'stop_reason' => 'end_turn'
        });

        TwoShotMock mock = new TwoShotMock();
        mock.firstBody = badBody;
        mock.secondBody = badBody; // retry also malformed

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Extraction_Status__c, Error_Message__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id
            ORDER BY Extracted_At__c DESC LIMIT 1
        ];
        System.assertEquals(2, mock.callCount, 'Retried once');
        System.assertEquals('Parse Failed', row.Extraction_Status__c);
        System.assert(row.Error_Message__c.contains('original and retry'),
            'Error should note both attempts failed: ' + row.Error_Message__c);
    }

    @isTest
    static void extractionJob_doesNotRetryAReplyCutOffAtTheLimit() {
        // TD's CIB expansion (OFE-05305): the reply stopped at the output limit mid-JSON,
        // and the retry - the same request - stopped in the same place.
        Opportunity opp = insertOpp('Cut Off Opp', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__OrderForm');

        String cutOffBody = JSON.serialize(new Map<String, Object>{
            'model' => 'claude-sonnet-5', 'type' => 'message', 'role' => 'assistant',
            'content' => new List<Object>{ new Map<String, Object>{ 'type' => 'text',
                'text' => '```json\n{\n  "Type": "Upsell",\n  "Extract_Evidence": {\n    "Credit_' } },
            'stop_reason' => 'max_tokens',
            'usage' => new Map<String, Object>{ 'input_tokens' => 316210, 'output_tokens' => 16000 }
        });
        TwoShotMock mock = new TwoShotMock();
        mock.firstBody = cutOffBody;
        mock.secondBody = makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'Upsell' });

        OrderFormExtractor.Request req = new OrderFormExtractor.Request();
        req.opportunityId = opp.Id;
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormExtractor.run(new List<OrderFormExtractor.Request>{ req });
        Test.stopTest();

        Order_Form_Extraction__c row = [
            SELECT Extraction_Status__c, Error_Message__c
            FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id
            ORDER BY Extracted_At__c DESC LIMIT 1
        ];
        System.assertEquals(1, mock.callCount, 'a reply cut off at the output limit is not retried');
        System.assertEquals('Parse Failed', row.Extraction_Status__c);
        System.assert(row.Error_Message__c.contains('output limit'), row.Error_Message__c);
        System.assertEquals(16000, OrderFormExtractionJob.MAX_TOKENS);
        System.assertEquals('max_tokens', OrderFormExtractionJob.stopReason(cutOffBody));
        System.assertEquals(null, OrderFormExtractionJob.stopReason('not json'));
    }

    // ===== Tolerate a free-text field returned as a JSON object/array =====

    @isTest
    static void populate_toleratesStructuredFreeTextField() {
        // The model occasionally returns a free-text field as an object/array
        // instead of a string. The row must still save (value stored as JSON),
        // not throw "Invalid conversion from Map<String,ANY> to String".
        Opportunity opp = insertOpp('Structured Free Text', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Subprocessor_Restrictions' => new Map<String, Object>{
                'consent' => 'prior written consent (MSA 10.5)',
                'notice'  => '30 days'
            },
            'Special_Terms' => new List<Object>{ 'term a', 'term b' }
        });

        Test.startTest();
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(
            opp.Id, new List<Id>(), body);
        insert row;
        Test.stopTest();

        System.assertEquals('Success', row.Extraction_Status__c, 'A structured free-text value must not fail the row');
        System.assert(row.Subprocessor_Restrictions__c != null && row.Subprocessor_Restrictions__c.contains('consent'),
            'Structured restriction stored as JSON: ' + row.Subprocessor_Restrictions__c);
        System.assert(row.Special_Terms__c != null && row.Special_Terms__c.contains('term a'),
            'Structured special terms stored as JSON: ' + row.Special_Terms__c);
    }

    // =====================================================================
    // Extraction-quality fixes (classification, annualisation, increments,
    // credit rate, clamping, end dates, metered fields, versioning)
    // =====================================================================

    private static Map<String, Object> doc(Integer n, String grp, String cls) {
        return new Map<String, Object>{
            'file' => 'FILE ' + n + ' (' + (grp == 'Parent' ? 'PARENT CONTEXT' : 'CURRENT DEAL') + '): doc' + n,
            'group' => grp, 'class' => cls };
    }

    // ---- 1. Classification and the Success gate ----

    @isTest
    static void classification_noOrderFormClearsEconomicsAndSetsStatus() {
        // MidCap: the renewal's only paper was the MNDA plus the MSA.
        Opportunity opp = insertOpp('MidCap Renewal', 'Closed Won');
        String body = makeAnthropicResponseRaw(new Map<String, Object>{
            'Type' => 'Renewal',
            'Documents' => new List<Object>{ doc(1, 'Current', 'MNDA'), doc(2, 'Current', 'MSA') },
            'Contract_Start_Date' => '2024-01-01',      // the MSA's effective date
            'License_Fees' => 99000,                     // an MSA pricing exhibit
            'Recurring_Fees_Stated' => 99000,            // ...even if the model sums it
            'Annual_Recurring_Revenue' => 99000,         // ...or uses the legacy key
            'Credits_Added' => 5000,
            'Payment_Terms' => 'Annual'
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);

        System.assertEquals('No Order Form', row.Extraction_Status__c);
        System.assertEquals(null, row.License_Fees__c, 'MSA pricing is not this deal');
        System.assertEquals(null, row.Contract_Start_Date__c, 'MSA / MNDA dates are not the deal start');
        System.assertEquals(null, row.Annual_Recurring_Revenue__c, 'No order form -> no ARR from any key');
        System.assertEquals(null, row.Incremental_ARR__c);
        System.assertEquals(null, row.Credit_Rate__c);
        System.assertEquals('Annual', row.Payment_Terms__c, 'Legal terms from the MSA are still extracted');
        System.assert(row.Document_Classes__c.contains('=> MNDA') && row.Document_Classes__c.contains('=> MSA'),
            row.Document_Classes__c);
        System.assert(row.Error_Message__c.contains('No Order Form'), row.Error_Message__c);
    }

    @isTest
    static void classification_orderFormOnlyInParentContextIsNoOrderForm() {
        Opportunity opp = insertOpp('Parent Only OF', 'Closed Won');
        String body = makeAnthropicResponseRaw(new Map<String, Object>{
            'Documents' => new List<Object>{ doc(1, 'Current', 'MSA'), doc(2, 'Parent', 'Order Form') },
            'Contract_Start_Date' => '2026-01-01', 'Contract_Length_Months' => 12, 'Total_Contract_Value' => 50000
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
        System.assertEquals('No Order Form', row.Extraction_Status__c, 'A parent-contract order form is context, not this deal');
    }

    @isTest
    static void classification_fileNumbersDecideCurrentVsParent() {
        System.assertEquals(true, OrderFormExtractionJob.isCurrentFile('FILE 1 (CURRENT DEAL): of', null, 1));
        System.assertEquals(false, OrderFormExtractionJob.isCurrentFile('FILE 2 (CURRENT DEAL): of', 'Current', 1),
            'File numbers beyond the current-deal count are parent context, whatever the model says');
        System.assertEquals(false, OrderFormExtractionJob.isCurrentFile('some file', 'Parent', null));
        System.assertEquals(true, OrderFormExtractionJob.isCurrentFile('some file', null, null));
        System.assertEquals('Order Form', OrderFormPicklistMapper.mapDocumentClass('Application Contract'));
        System.assertEquals('MNDA', OrderFormPicklistMapper.mapDocumentClass('Mutual Non-Disclosure Agreement'));
        System.assertEquals('DPA', OrderFormPicklistMapper.mapDocumentClass('Data Processing Agreement'));
        System.assertEquals('MSA', OrderFormPicklistMapper.mapDocumentClass('Master Subscription Agreement'));
        System.assertEquals('MSA', OrderFormPicklistMapper.mapDocumentClass('Standard Terms'), '"standard" is not an NDA');
        System.assertEquals('Other', OrderFormPicklistMapper.mapDocumentClass('W-9'));
    }

    @isTest
    static void statusGate_orderFormWithoutArrOrTcvIsIncomplete() {
        Opportunity opp = insertOpp('Thin OF', 'Closed Won');
        String body = makeAnthropicResponseRaw(new Map<String, Object>{
            'Type' => 'New Business',
            'Documents' => new List<Object>{ doc(1, 'Current', 'Order Form') },
            'Contract_Start_Date' => '2026-01-01', 'Contract_Length_Months' => 12, 'Seat_Licenses' => 5
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
        System.assertEquals('Incomplete', row.Extraction_Status__c);
        System.assert(row.Error_Message__c.contains('ARR or TCV'), row.Error_Message__c);
    }

    @isTest
    static void statusGate_missingDatesIsIncomplete() {
        Opportunity opp = insertOpp('No Dates OF', 'Closed Won');
        String body = makeAnthropicResponseRaw(new Map<String, Object>{
            'Type' => 'New Business',
            'Documents' => new List<Object>{ doc(1, 'Current', 'Order Form') },
            'Total_Contract_Value' => 10000
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
        System.assertEquals('Incomplete', row.Extraction_Status__c);
        System.assert(row.Error_Message__c.contains('start date') && row.Error_Message__c.contains('end date'),
            row.Error_Message__c);
    }

    // ---- 2. + 4. Annual normalisation and the credit rate (Nomura) ----

    @isTest
    static void annualise_termFiguresYieldArrCreditsPerYearAndRate() {
        // $1.7M and 110.5M credits stated for the whole 18-month subscription period.
        Opportunity opp = insertOpp('Nomura Term', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Contract_Start_Date' => '2026-01-01',
            'Contract_End_Date' => '2027-06-30',
            'Value_Basis' => 'Term',
            'License_Fees' => 1700000,
            'Recurring_Fees_Stated' => 1700000,
            'Total_Contract_Value' => 1700000,
            'Credits_Purchased' => 110500000,
            'Credits_Period' => 'contract'
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);

        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(18, row.Contract_Length_Months__c, 'Term length derived from the dates');
        System.assertEquals('Term', row.Value_Basis__c);
        System.assertEquals(1700000, row.License_Fees__c, 'Verbatim term figure is kept');
        System.assertEquals(1133333.33, row.Annual_Recurring_Revenue__c, '1.7M x 12/18');
        System.assertEquals(73666666.67, row.Credits_Per_Year__c, '110.5M x 12/18');
        System.assertEquals(0.015385, row.Credit_Rate__c, '1.7M / 110.5M');
        for (String f : new List<String>{ 'Annual_Recurring_Revenue', 'Credits_Per_Year', 'Credit_Rate', 'Contract_Length_Months' }) {
            System.assert(row.Derived_Fields__c.contains(f), f + ' should be marked derived: ' + row.Derived_Fields__c);
        }
        System.assert(row.Extract_Evidence__c.contains('"derived"'), row.Extract_Evidence__c);
    }

    @isTest
    static void annualise_annualFiguresPassThroughAndRateDerives() {
        // Harrison-style: $10,000 per year for 200,000 credits per year.
        Opportunity opp = insertOpp('Annual Credits', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Value_Basis' => 'Annual',
            'Recurring_Fees_Stated' => 10000,
            'Credits_Purchased' => 200000,
            'Credits_Period' => 'year',
            'Overage_Rate' => 0.04
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
        System.assertEquals(10000, row.Annual_Recurring_Revenue__c);
        System.assertEquals(200000, row.Credits_Per_Year__c);
        System.assertEquals(0.05, row.Credit_Rate__c, 'Committed rate, not the 0.04 overage');
        System.assertEquals(0.04, row.Overage_Rate__c);
        System.assert(row.Derived_Fields__c == null || !row.Derived_Fields__c.contains('Annual_Recurring_Revenue'),
            'An annual stated figure is not derived: ' + row.Derived_Fields__c);
    }

    @isTest
    static void termMonths_handlesLeapAndOffByOneTerms() {
        System.assertEquals(12, OrderFormExtractionJob.termMonths(Date.newInstance(2027, 3, 1), Date.newInstance(2028, 2, 29)),
            'A 366-day leap-year term is still 12 months');
        System.assertEquals(12, OrderFormExtractionJob.termMonths(Date.newInstance(2026, 9, 30), Date.newInstance(2027, 9, 29)));
        System.assertEquals(12, OrderFormExtractionJob.termMonths(Date.newInstance(2026, 9, 30), Date.newInstance(2027, 9, 28)),
            'A paper a day short still reads 12');
        System.assertEquals(1.48, OrderFormExtractionJob.termMonths(Date.newInstance(2026, 1, 1), Date.newInstance(2026, 2, 14)));
        System.assertEquals(null, OrderFormExtractionJob.annualFactor('Term', null), 'Term basis needs a term length');
        System.assertEquals(4, OrderFormExtractionJob.creditFactor('quarter', null));
        System.assertEquals(0.5, OrderFormExtractionJob.creditRate(100, null, 200, null, true),
            'Both whole-term figures with no known length: direct ratio');
        System.assertEquals(null, OrderFormExtractionJob.creditRate(100, null, 200, 1, false));
    }

    // ---- 3. Amendment increments against the governing contract ----

    // A contract whose base deal already has a current extraction (ARR 100k,
    // 10 seats, 200k credits), plus an amendment opportunity on it.
    private static Opportunity governedAmendment(String type) {
        Account a = new Account(Name = 'Governed ' + type);
        insert a;
        Contract c = new Contract(AccountId = a.Id, Status = 'Draft', StartDate = Date.today(), ContractTerm = 12);
        insert c;
        Opportunity base = new Opportunity(Name = 'Governed Land', StageName = 'Closed Won',
            CloseDate = Date.today().addDays(-30), AccountId = a.Id, Type = 'New Business', ContractId = c.Id);
        insertOppSafely(base);
        insert new Order_Form_Extraction__c(Opportunity__c = base.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Extracted_At__c = System.now().addDays(-30), Type__c = 'New Business',
            Contract_Start_Date__c = Date.today().addDays(-30), Contract_End_Date__c = Date.today().addDays(334),
            Annual_Recurring_Revenue__c = 100000, Seat_Licenses__c = 10,
            Credits_Purchased__c = 200000, Credits_Period__c = 'year', Applied_Contract__c = c.Id);
        Opportunity amend = new Opportunity(Name = 'Governed ' + type, StageName = '5 - Contracting',
            CloseDate = Date.today(), AccountId = a.Id, Type = type, Base_Opportunity__c = base.Id);
        insert amend;
        return amend;
    }

    @isTest
    static void amendment_restatedTotalsDeriveIncrementsAgainstGoverningContract() {
        Opportunity up = governedAmendment('Upsell');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Upsell', 'Value_Basis' => 'Annual',
            'Recurring_Fees_Stated' => 150000,   // the paper restates the whole contract
            'Seat_Licenses' => 15,
            'Credits_Purchased' => 300000, 'Credits_Period' => 'year'
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(), body);

        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(150000, row.Resulting_ARR__c);
        System.assertEquals(150000, row.Annual_Recurring_Revenue__c, 'ARR on an amendment row = contract ARR after it');
        System.assertEquals(100000, row.Base_ARR__c);
        System.assertEquals(50000, row.Incremental_ARR__c);
        System.assertEquals(15, row.Resulting_Seats__c);
        System.assertEquals(5, row.Seats_Added__c);
        System.assertEquals(100000, row.Credits_Added__c);
        for (String f : new List<String>{ 'Incremental_ARR', 'Seats_Added', 'Credits_Added' }) {
            System.assert(row.Derived_Fields__c.contains(f), f + ': ' + row.Derived_Fields__c);
        }
        System.assert(row.Extract_Evidence__c.contains('prior paper'), row.Extract_Evidence__c);
    }

    @isTest
    static void amendment_incrementOnlyPaperDerivesResultingTotals_downsellSigned() {
        Opportunity dn = governedAmendment('Downsell');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'Downsell', 'Value_Basis' => 'Annual',
            'Incremental_Recurring_Fees' => 20000,   // stated as a positive reduction
            'Seats_Added' => 2,
            'Credits_Added' => 50000
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(dn.Id, new List<Id>(), body);

        System.assertEquals(-20000, row.Incremental_ARR__c, 'A downsell reduces ARR');
        System.assertEquals(80000, row.Resulting_ARR__c);
        System.assertEquals(80000, row.Annual_Recurring_Revenue__c);
        System.assertEquals(-2, row.Seats_Added__c);
        System.assertEquals(8, row.Resulting_Seats__c);
        System.assertEquals(-50000, row.Credits_Added__c);
        System.assertEquals(null, row.Credits_Per_Year__c, 'Only an increment was priced');
        System.assert(row.Derived_Fields__c.contains('Resulting_ARR') && row.Derived_Fields__c.contains('Resulting_Seats'),
            row.Derived_Fields__c);
    }

    @isTest
    static void creditRate_incrementOnlyFeeWithPaidAllocation() {
        // Lazard FA: "$316,350 per year for the Credit Allocation" of 15,817,500
        // credits per year, priced as an increment with no prior paper on file.
        Opportunity up = new Opportunity(Name = 'Lazard FA Credits', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'Upsell');
        insertOppSafely(up);
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Incremental_Recurring_Fees' => 316350,
                'Credits_Purchased' => 15817500, 'Credits_Period' => 'year',
                'Overage_Rate' => 0.02
            }));
        System.assertEquals(316350, row.Incremental_ARR__c);
        System.assertEquals(15817500, row.Credits_Per_Year__c);
        System.assertEquals(0.02, row.Credit_Rate__c, '316,350 / 15,817,500');
        System.assert(row.Derived_Fields__c.contains('Credit_Rate'), row.Derived_Fields__c);
    }

    // ---- No credit rate where one fee buys the seats and their credits (17 Dec 2026) ----

    // Montgomery Street: "Platform Fee: USD $200,475.00 per year for the number of
    // Authorized Users and Credits set forth above" - 27 users, 7,000,000 credits a
    // year, overage $0.02.
    private static Map<String, Object> seatsWithCreditsPaper() {
        return new Map<String, Object>{
            'Type' => 'New Business', 'Value_Basis' => 'Annual', 'License_Fees' => 200475,
            'Recurring_Fees_Stated' => 200475, 'Seat_Licenses' => 27,
            'Credits_Purchased' => 7000000, 'Credits_Period' => 'year', 'Overage_Rate' => 0.02 };
    }

    @isTest
    static void creditRate_blankWhereOneFeeBuysSeatsAndCredits() {
        Opportunity opp = insertOpp('Seats With Credits', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(seatsWithCreditsPaper()));
        System.assertEquals(200475, row.Annual_Recurring_Revenue__c);
        System.assertEquals(7000000, row.Credits_Per_Year__c);
        System.assertEquals(0.02, row.Overage_Rate__c);
        System.assertEquals(null, row.Credit_Rate__c, '200,475 / 7,000,000 = 0.0286 is a price nobody agreed');
        System.assert(row.Extract_Evidence__c.contains(OrderFormExtractionJob.CREDITS_WITH_SEATS), row.Extract_Evidence__c);
        System.assert(row.Derived_Fields__c.contains('Credit_Rate'), row.Derived_Fields__c);

        // An upsell: one more user at $7,435 with the credits that come with the seat.
        Opportunity up = new Opportunity(Name = 'Seats With Credits Upsell', StageName = 'Closed Won',
            CloseDate = Date.today(), Type = 'Upsell');
        insertOppSafely(up);
        Order_Form_Extraction__c added = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 7435,
                'Seats_Added' => 1, 'Credits_Purchased' => 240000, 'Credits_Period' => 'year' }));
        System.assertEquals(1, added.Seats_Added__c);
        System.assertEquals(null, added.Credit_Rate__c, 'the fee buys the seat and its credits');
        System.assert(added.Extract_Evidence__c.contains(OrderFormExtractionJob.CREDITS_WITH_SEATS),
            added.Extract_Evidence__c);

        // A credit top-up that adds no seats still prices its credits on their own.
        Order_Form_Extraction__c topUp = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 64357,
                'Seats_Added' => 0, 'Credits_Purchased' => 3217850, 'Credits_Period' => 'year' }));
        System.assertEquals(0.02, topUp.Credit_Rate__c, '64,357 / 3,217,850');
    }

    // An extraction as it was saved before the rule: the rate worked out as fee / credits.
    private static Order_Form_Extraction__c savedBundledRow(Id oppId, Id contractId) {
        return new Order_Form_Extraction__c(Opportunity__c = oppId, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'New Business',
            Seat_Licenses__c = 27, Credits_Purchased__c = 7000000, Credits_Period__c = 'year',
            Credits_Per_Year__c = 7000000, Contract_Length_Months__c = 12, Overage_Rate__c = 0.02,
            Credit_Rate__c = 0.028639, Derived_Fields__c = 'Credit_Rate', Applied_Contract__c = contractId,
            Extract_Evidence__c = '{"Credit_Rate":{"derived":"Derived: committed fee 200475.00 (Annual) / 7000000 '
                + 'credits (year) = 0.028639 per credit.","clause":"Computed by extractor"}}',
            Raw_Response__c = makeAnthropicResponse(seatsWithCreditsPaper()));
    }

    private static Contract rateContract(String accountName, Decimal rate) {
        Account a = new Account(Name = accountName);
        insert a;
        Contract c = new Contract(AccountId = a.Id, Status = 'Draft', StartDate = Date.today(), ContractTerm = 12,
            Credit_Rate__c = rate);
        insert c;
        return c;
    }

    private static String creditRateReport(String mode) {
        ContentVersion cv = [SELECT Title, VersionData FROM ContentVersion
                             WHERE Title LIKE 'Credit rate clean-up report%' LIMIT 1];
        System.assert(cv.Title.contains(mode), cv.Title);
        return cv.VersionData.toString();
    }

    @isTest
    static void creditRateCleanUp_dryRunWritesNothing() {
        Contract c = rateContract('Bundled Dry Run Co', 0.028639);
        Opportunity opp = new Opportunity(Name = 'Bundled Land', StageName = 'Closed Won', CloseDate = Date.today(),
            Type = 'New Business');
        insertOppSafely(opp);
        Order_Form_Extraction__c row = savedBundledRow(opp.Id, c.Id);
        insert row;
        Test.startTest();
        Database.executeBatch(new OrderFormCreditRateBackfillBatch(false), 10);
        Test.stopTest();

        System.assertEquals(0.028639, [SELECT Credit_Rate__c FROM Order_Form_Extraction__c WHERE Id = :row.Id].Credit_Rate__c,
            'a dry run writes nothing');
        System.assertEquals(0.028639, [SELECT Credit_Rate__c FROM Contract WHERE Id = :c.Id].Credit_Rate__c,
            'a dry run writes nothing');
        String report = creditRateReport('(dry run)');
        System.assert(report.contains('Credit_Rate,0.028639'), report);
        System.assert(report.contains('Credit_Rate (contract),0.028639'), report);
        System.assert(report.contains('1 would be cleared'), report);
        System.assert(report.contains('1 would change (1 to blank'), report);
    }

    @isTest
    static void creditRateCleanUp_clearsTheRowAndReblendsItsContract() {
        // The contract's rate is the blend of its two papers: 7,000,000 credits at the
        // worked-out 0.028639 and a 1,000,000-credit commitment priced at 0.02.
        Contract c = rateContract('Bundled Blend Co', 0.027559);
        Opportunity land = new Opportunity(Name = 'Blend Land', StageName = 'Closed Won',
            CloseDate = Date.today().addDays(-30), Type = 'New Business');
        Opportunity up = new Opportunity(Name = 'Blend Credits', StageName = 'Closed Won', CloseDate = Date.today(),
            Type = 'Upsell');
        insertOppsSafely(new List<Opportunity>{ land, up });
        Order_Form_Extraction__c row = savedBundledRow(land.Id, c.Id);
        Order_Form_Extraction__c committed = new Order_Form_Extraction__c(Opportunity__c = up.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Credits_Added__c = 1000000, Credits_Period__c = 'year', Contract_Length_Months__c = 12,
            Credit_Commit_Fee__c = 20000, Credit_Rate__c = 0.02, Derived_Fields__c = 'Credit_Rate',
            Applied_Contract__c = c.Id);
        insert new List<Order_Form_Extraction__c>{ row, committed };
        Test.startTest();
        Database.executeBatch(new OrderFormCreditRateBackfillBatch(true), 10);
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Credit_Rate__c, Extract_Evidence__c, Derived_Fields__c
                                          FROM Order_Form_Extraction__c WHERE Id = :row.Id];
        System.assertEquals(null, after.Credit_Rate__c);
        System.assert(after.Extract_Evidence__c.contains(OrderFormExtractionJob.CREDITS_WITH_SEATS), after.Extract_Evidence__c);
        System.assert(!after.Extract_Evidence__c.contains('Derived: committed fee'), after.Extract_Evidence__c);
        System.assert(after.Derived_Fields__c.contains('Credit_Rate'), after.Derived_Fields__c);
        System.assertEquals(0.02, [SELECT Credit_Rate__c FROM Order_Form_Extraction__c WHERE Id = :committed.Id].Credit_Rate__c,
            'a credit commitment prices its credits: not a candidate');
        Contract cAfter = [SELECT Credit_Rate__c, Reconciliation_Notes__c FROM Contract WHERE Id = :c.Id];
        System.assertEquals(0.02, cAfter.Credit_Rate__c, 'the paper that still prices credits');
        System.assert(cAfter.Reconciliation_Notes__c.contains('Credit rate (recomputed'), cAfter.Reconciliation_Notes__c);
        String report = creditRateReport('(written)');
        System.assert(report.contains('1 cleared'), report);
        System.assert(report.contains('1 changed (0 to blank, 1 to the blend'), report);
    }

    @isTest
    static void creditRateCleanUp_keepsWhatAPersonSetAndWhatIsPricedOnItsOwn() {
        // A contract rate that is not the roll-up of its papers: left for a hand check.
        Contract handSet = rateContract('Bundled Hand Set Co', 0.02);
        Opportunity bundled = new Opportunity(Name = 'Hand Set Land', StageName = 'Closed Won', CloseDate = Date.today());
        Opportunity corrected = new Opportunity(Name = 'Corrected Land', StageName = 'Closed Won', CloseDate = Date.today());
        Opportunity creditsOnly = new Opportunity(Name = 'Credits Only', StageName = 'Closed Won', CloseDate = Date.today());
        insertOppsSafely(new List<Opportunity>{ bundled, corrected, creditsOnly });
        Order_Form_Extraction__c row = savedBundledRow(bundled.Id, handSet.Id);
        // A person accepted a review finding that set the rate.
        Order_Form_Extraction__c person = savedBundledRow(corrected.Id, null);
        person.Human_Overrides__c = '{"Credit_Rate__c":{"value":"0.02","was":"0.028639"}}';
        // $10,000 a year for 200,000 credits and no seats: the fee prices the credits.
        Order_Form_Extraction__c priced = new Order_Form_Extraction__c(Opportunity__c = creditsOnly.Id,
            Is_Current__c = true, Extraction_Status__c = 'Success', Extracted_At__c = System.now(),
            Credit_Rate__c = 0.05, Derived_Fields__c = 'Credit_Rate',
            Raw_Response__c = makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual', 'Recurring_Fees_Stated' => 10000,
                'Credits_Purchased' => 200000, 'Credits_Period' => 'year', 'Overage_Rate' => 0.04 }));
        insert new List<Order_Form_Extraction__c>{ row, person, priced };
        Test.startTest();
        Database.executeBatch(new OrderFormCreditRateBackfillBatch(true), 10);
        Test.stopTest();

        Set<Id> rowIds = new Set<Id>{ row.Id, person.Id, priced.Id };
        Map<Id, Order_Form_Extraction__c> after = new Map<Id, Order_Form_Extraction__c>([
            SELECT Credit_Rate__c FROM Order_Form_Extraction__c WHERE Id IN :rowIds]);
        System.assertEquals(null, after.get(row.Id).Credit_Rate__c);
        System.assertEquals(0.02, after.get(person.Id).Credit_Rate__c, 'an accepted correction is never undone');
        System.assertEquals(0.05, after.get(priced.Id).Credit_Rate__c, 'no seats are priced with these credits');
        System.assertEquals(0.02, [SELECT Credit_Rate__c FROM Contract WHERE Id = :handSet.Id].Credit_Rate__c,
            'not the rate its papers roll up to: kept');
        String report = creditRateReport('(written)');
        System.assert(report.contains('a person set this rate'), report);
        System.assert(report.contains('still work out'), report);
        System.assert(report.contains('may be set by hand'), report);
        System.assert(report.contains('1 cleared'), report);
        System.assert(report.contains('1 kept for a hand check'), report);

        // The pieces: a rate the paper states carries no computed tag or note.
        System.assert(!OrderFormCreditRateBackfillBatch.computed(new Order_Form_Extraction__c(
            Derived_Fields__c = 'Contract_End_Date;Credit_Rate(rounded)',
            Extract_Evidence__c = '{"Credit_Rate":{"quote":"$0.03 per Credit"}}')));
        System.assert(OrderFormCreditRateBackfillBatch.computed(new Order_Form_Extraction__c(
            Extract_Evidence__c = '{"Credit_Rate":{"derived":"Derived: committed fee 1 / 2 credits."}}')));
        System.assert(!OrderFormCreditRateBackfillBatch.setByPerson('{"Seat_Licenses__c":{"value":"3"}}'));
        System.assertEquals(null, OrderFormCreditRateBackfillBatch.noteFor('not json'));
    }

    // ---- Misreads found in the 2026-10-08 rerun ----

    @isTest
    static void parser_toleratesProseBeforeFencedJson() {
        // TTB Partners: a paragraph of reasoning, then the JSON in a code fence.
        String reply = 'Looking at the two documents, FILE 1 is the operative order form.\n\n```json\n'
            + '{"Type": "New Business", "Seat_Licenses": 7}\n```';
        System.assertEquals('{"Type": "New Business", "Seat_Licenses": 7}', OrderFormExtractionJob.extractJsonText(reply));
        System.assertEquals('{"a": 1}', OrderFormExtractionJob.extractJsonText('Here you go: {"a": 1} Done.'));
        System.assertEquals('{"a": "x"}', OrderFormExtractionJob.extractJsonText('```\n{"a": "x"}\n```'));
    }

    @isTest
    static void basis_monthlyFeeAnnualises() {
        // Centerview bridge: "$6,250 per month".
        Opportunity opp = insertOpp('Monthly Bridge', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Monthly', 'Recurring_Fees_Stated' => 6250,
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2026-10-31' }));
        System.assertEquals('Monthly', row.Value_Basis__c);
        System.assertEquals(75000, row.Annual_Recurring_Revenue__c, '6,250 x 12');
        System.assert(row.Derived_Fields__c.contains('Annual_Recurring_Revenue'), row.Derived_Fields__c);
        System.assertEquals('Monthly', OrderFormPicklistMapper.mapValueBasis('per month'));
        System.assertEquals('Quarterly', OrderFormPicklistMapper.mapValueBasis('Quarterly'));
    }

    @isTest
    static void unitPrice_timesQuantityGivesRecurringFees() {
        // Wells Fargo: "$930 per license", 2,000 licenses, no annual total written.
        Opportunity opp = insertOpp('Unit Priced', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual',
                'Unit_Price' => 930, 'Unit_Quantity' => 2000, 'Seat_Licenses' => 2000,
                'Total_Contract_Value' => 1627500 }));
        System.assertEquals(1860000, row.Annual_Recurring_Revenue__c, '930 x 2,000');
        System.assertEquals(null, row.License_Fees__c, 'A unit price is not the license fee');
        System.assert(row.Extract_Evidence__c.contains('Unit price 930'), row.Extract_Evidence__c);

        // Arvo: "$70 per license per month", 9 licenses.
        Order_Form_Extraction__c monthly = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Monthly', 'Unit_Price' => 70, 'Unit_Quantity' => 9 }));
        System.assertEquals(7560, monthly.Annual_Recurring_Revenue__c, '70 x 9 x 12');
    }

    @isTest
    static void amendment_upsellTotalBelowContractIsTheIncrement() {
        // JPM PE: a new 50-seat schedule's "Total Annual Fee" under a much larger contract.
        Opportunity up = governedAmendment('Upsell');   // prior paper: 100k ARR, 10 seats, 200k credits
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Recurring_Fees_Stated' => 46250, 'Seat_Licenses' => 5,
                'Credits_Purchased' => 50000, 'Credits_Period' => 'year' }));
        System.assertEquals(46250, row.Incremental_ARR__c, 'Read as the increment, not 46,250 - 100,000');
        System.assertEquals(146250, row.Resulting_ARR__c);
        System.assertEquals(146250, row.Annual_Recurring_Revenue__c);
        System.assertEquals(5, row.Seats_Added__c);
        System.assertEquals(15, row.Resulting_Seats__c);
        System.assertEquals(50000, row.Credits_Added__c);
        System.assertEquals(null, row.Credits_Per_Year__c, 'Only an increment was priced');
    }

    @isTest
    static void amendment_sameFigureAsTotalAndChangeIsTheChange() {
        // Mitsui: 5,500 reported as both; JPM true-up: 819 seats reported as both.
        Opportunity up = governedAmendment('Upsell');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Recurring_Fees_Stated' => 5500, 'Incremental_Recurring_Fees' => 5500,
                'Seat_Licenses' => 12, 'Seats_Added' => 12 }));
        System.assertEquals(5500, row.Incremental_ARR__c);
        System.assertEquals(105500, row.Resulting_ARR__c, 'Prior 100k + 5,500, not 5,500');
        System.assertEquals(2, row.Seats_Added__c, '12 total - 10 prior');
        System.assertEquals(12, row.Resulting_Seats__c);
    }

    // ---- Found in the 2026-10-09 audit ----

    @isTest
    static void coTerm_amendmentWithNoEndOrTermRunsToBaseDealEnd() {
        // Macquarie / Tiger Global: the upsell paper says only "co-termed".
        Opportunity up = governedAmendment('Upsell');   // base paper ends today + 334
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 10000,
                'Contract_Start_Date' => String.valueOf(Date.today()) }));
        System.assertEquals(Date.today().addDays(334), row.Contract_End_Date__c);
        System.assertEquals('Derived', row.End_Date_Source__c);
        System.assertNotEquals(null, row.Contract_Length_Months__c);
        System.assertEquals('Success', row.Extraction_Status__c, 'No longer Incomplete for a missing end date');
        System.assert(row.Extract_Evidence__c.contains('co-termed'), row.Extract_Evidence__c);
    }

    @isTest
    static void startDate_effectiveOnSignatureThenCoTermed() {
        // Upsell papers that take effect on signature name no start date.
        Opportunity up = governedAmendment('Upsell');   // base paper ends today + 334
        Date signed = Date.today().addDays(-3);
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 10000,
                'Contract_Start_Date' => null, 'Customer_Signature_Date' => String.valueOf(signed) }));
        System.assertEquals(signed, row.Contract_Start_Date__c);
        System.assertEquals(Date.today().addDays(334), row.Contract_End_Date__c, 'Then co-termed');
        System.assertEquals('Success', row.Extraction_Status__c);
        System.assert(row.Derived_Fields__c.contains('Contract_Start_Date'), row.Derived_Fields__c);

        // No signature date captured: the amendment's close date.
        Order_Form_Extraction__c noSig = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 10000,
                'Contract_Start_Date' => null }));
        System.assertEquals(Date.today(), noSig.Contract_Start_Date__c);
    }

    @isTest
    static void termTcvOnly_isTheSubscriptionFee() {
        // Partners Capital: "$7,500" for a 12-month term, reported only as TCV.
        Opportunity opp = insertOpp('TCV Only', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Term', 'Total_Contract_Value' => 7500,
                'Contract_Start_Date' => '2026-01-01', 'Contract_Length_Months' => 12 }));
        System.assertEquals(7500, row.Annual_Recurring_Revenue__c);
        System.assert(row.Derived_Fields__c.contains('Annual_Recurring_Revenue'), row.Derived_Fields__c);

        // A two-week paid trial's fee is not annualised into ARR.
        Order_Form_Extraction__c trial = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Term', 'Total_Contract_Value' => 5000,
                'Contract_Start_Date' => '2026-06-01', 'Contract_End_Date' => '2026-06-14' }));
        System.assertEquals(null, trial.Annual_Recurring_Revenue__c);
    }

    @isTest
    static void impossibleDateAndZeroRateAreDropped() {
        // Ribbit: "1026-01-31" sank a refresh chunk (Salesforce cannot store it).
        Opportunity opp = insertOpp('Bad Date', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Contract_Start_Date' => '1026-01-31', 'Contract_Length_Months' => 12,
                'Credit_Rate_Stated' => 0 }));
        System.assertEquals(null, row.Contract_Start_Date__c);
        System.assertEquals('Incomplete', row.Extraction_Status__c);
        insert row;
        System.assertEquals(null, row.Credit_Rate__c, 'A stated rate of 0 is not a rate');

        // William Blair: $500k licence / 250,000 credits = $2 a credit - not derived.
        Order_Form_Extraction__c ela = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual', 'License_Fees' => 500000,
                'Credits_Purchased' => 250000, 'Credits_Period' => 'year' }));
        System.assertEquals(null, ela.Credit_Rate__c);
        System.assert(ela.Extract_Evidence__c.contains('implausible'), ela.Extract_Evidence__c);
    }

    // ---- Paper itemization (ramp schedule, free credits, credit commit fee) ----

    @isTest
    static void rampSchedule_sortedDatedPhasesOnly() {
        List<Object> raw = new List<Object>{
            new Map<String, Object>{ 'effective_date' => '2027-04-01', 'seats' => 40, 'platform_fee_annual' => 200000 },
            new Map<String, Object>{ 'effective_date' => 'TBD', 'seats' => 99 },
            new Map<String, Object>{ 'effective_date' => '2026-10-01', 'seats' => 20, 'platform_fee_annual' => 100000,
                                     'credit_commit_annual' => 30000 }
        };
        String rampJson = OrderFormExtractionJob.serializeRampSchedule(raw);
        List<Object> steps = (List<Object>) JSON.deserializeUntyped(rampJson);
        System.assertEquals(2, steps.size(), 'Undated phase dropped: ' + rampJson);
        System.assertEquals('2026-10-01', ((Map<String, Object>) steps[0]).get('effective_date'), 'Sorted by date');
        System.assertEquals(null, OrderFormExtractionJob.serializeRampSchedule(new List<Object>{ raw[0] }),
            'One phase is not a ramp');
        System.assertEquals(null, OrderFormExtractionJob.serializeRampSchedule('not a list'));
    }

    @isTest
    static void creditCommitFee_pricesTheCreditsAndChecksTheSplit() {
        // Cantor-style: licence fee for seats plus a separate credit commitment.
        Opportunity opp = insertOpp('Commit Fee', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual',
                'License_Fees' => 100000, 'Credit_Commit_Fee' => 30000, 'Recurring_Fees_Stated' => 130000,
                'Credits_Purchased' => 1000000, 'Credits_Period' => 'year', 'Free_Credits' => 50000,
                'Ramp_Schedule' => new List<Object>{
                    new Map<String, Object>{ 'effective_date' => '2026-01-01', 'seats' => 10 },
                    new Map<String, Object>{ 'effective_date' => '2026-07-01', 'seats' => 20 } } }));
        System.assertEquals(30000, row.Credit_Commit_Fee__c);
        System.assertEquals(50000, row.Free_Credits__c);
        System.assertNotEquals(null, row.Ramp_Schedule__c);
        System.assertEquals(0.03, row.Credit_Rate__c, 'Commitment / credits, not licence fee / credits');
        System.assert(row.Derived_Fields__c == null || !row.Derived_Fields__c.contains('Credit_Commit_Fee'),
            'Components add up - no split warning: ' + row.Derived_Fields__c);

        // Oppenheimer-style misread: the parts no longer add up to the stated total.
        Order_Form_Extraction__c misread = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual',
                'License_Fees' => 100000, 'Credit_Commit_Fee' => 840000, 'Recurring_Fees_Stated' => 184000 }));
        System.assert(misread.Derived_Fields__c.contains('Credit_Commit_Fee'), misread.Derived_Fields__c);
        System.assert(misread.Extract_Evidence__c.contains('misread'), misread.Extract_Evidence__c);
    }

    // ---- Co-termed supplements (DC Advisory, ATLAS - 2026-11-07) ----

    // A live contract July 1 2026 - June 30 2027 and its paper on file.
    private static Opportunity coTermedSupplement(Decimal baseCredits, Date closeDate) {
        Account a = new Account(Name = 'Supplement Co');
        insert a;
        Contract c = new Contract(AccountId = a.Id, Status = 'Draft', StartDate = Date.newInstance(2026, 7, 1), ContractTerm = 12);
        insert c;
        Opportunity base = new Opportunity(Name = 'Supplement Base', StageName = 'Closed Won',
            CloseDate = Date.newInstance(2026, 6, 25), AccountId = a.Id, Type = 'Renewal', ContractId = c.Id);
        insertOppSafely(base);
        insert new Order_Form_Extraction__c(Opportunity__c = base.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Extracted_At__c = System.now().addDays(-60), Type__c = 'Renewal',
            Contract_Start_Date__c = Date.newInstance(2026, 7, 1), Contract_End_Date__c = Date.newInstance(2027, 6, 30),
            Annual_Recurring_Revenue__c = 941460, Seat_Licenses__c = 260,
            Credits_Purchased__c = baseCredits, Credits_Period__c = 'year', Applied_Contract__c = c.Id);
        Opportunity up = new Opportunity(Name = 'Supplement', StageName = '5 - Contracting',
            CloseDate = closeDate, AccountId = a.Id, Type = 'Upsell', Base_Opportunity__c = base.Id);
        insert up;
        return up;
    }

    @isTest
    static void supplement_creditsItBuysAndTheirRateOverAStubTerm() {
        // DCA: 40 added users at $100,000/yr; $320,414 "per year" credit commitment for
        // 16,020,723 paid credits counted for the 236-day co-termed period; 1M free.
        Opportunity up = coTermedSupplement(11821400, Date.newInstance(2026, 11, 6));
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Contract_Start_Date' => '2026-11-06', 'Contract_End_Date' => '2027-06-30',
                'Contract_Length_Days' => 236,   // the proration count, misread as the term
                'Seats_Added' => 40, 'License_Fees' => 100000, 'Incremental_Recurring_Fees' => 100000,
                'Credit_Commit_Fee' => 320414, 'Credits_Purchased' => 16020723, 'Credits_Added' => 16020723,
                'Credits_Period' => 'contract', 'Free_Credits' => 1000000, 'Overage_Rate' => 0.02 }));

        System.assertEquals(Date.newInstance(2027, 6, 30), row.Contract_End_Date__c,
            'Co-termed with the contract ending June 30 - not start + 236 days - 1');
        System.assertEquals('Stated', row.End_Date_Source__c);
        System.assertEquals(16020723, row.Credits_Added__c, 'The credits the supplement buys, not 16,020,723 - 11,821,400');
        System.assertEquals(null, row.Credits_Per_Year__c, 'Only an increment was priced');
        System.assertEquals(0.02, row.Credit_Rate__c, '320,414 / 16,020,723 for the term, not annualised');
        System.assertEquals(420414, row.Incremental_ARR__c,
            'The 40 users\' 100,000 + the 320,414 credit commitment: credit commitments are always ARR');
        System.assertEquals(300, row.Resulting_Seats__c);
        System.assertEquals(40, row.Seat_Licenses__c, 'The seats on this order form');
        System.assertEquals(40, row.Seats_Added__c);
        System.assert(!row.Derived_Fields__c.contains('Credit_Commit_Fee'),
            'No split warning against the contract\'s ARR: ' + row.Derived_Fields__c);

        // The 2026-11-09 read: only the credits added, no period, no total.
        Order_Form_Extraction__c noPeriod = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Contract_Start_Date' => '2026-11-06', 'Contract_End_Date' => '2027-06-30',
                'Seats_Added' => 40, 'Incremental_Recurring_Fees' => 100000,
                'Credit_Commit_Fee' => 320414, 'Credits_Added' => 16020723, 'Free_Credits' => 1000000 }));
        System.assertEquals('contract', noPeriod.Credits_Period__c, 'The stub term\'s credits');
        System.assertEquals(0.02, noPeriod.Credit_Rate__c);
        System.assertEquals(16020723, noPeriod.Credits_Added__c);
        System.assertEquals(16020723, noPeriod.Credits_Purchased__c, 'The credits on this order form');
        System.assertEquals(null, noPeriod.Credits_Per_Year__c, 'Still only an increment - not a contract allocation');
    }

    @isTest
    static void supplement_commitmentPricesThePapersOwnCredits() {
        // ATLAS: "$80,000 for the Credit Allocation set forth above" of 4,000,000 credits,
        // September 30 2026 to June 30 2027. Even when the 4M is read as a total and the
        // change derived against the contract, the commitment prices the paper's 4M.
        Opportunity up = coTermedSupplement(2250000, Date.newInstance(2026, 9, 30));
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Term',
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-06-30',
                'Incremental_Recurring_Fees' => 80000, 'Credit_Commit_Fee' => 80000,
                'Credits_Purchased' => 4000000, 'Credits_Period' => 'contract', 'Overage_Rate' => 0.02 }));
        System.assertEquals(Date.newInstance(2027, 6, 30), row.Contract_End_Date__c,
            'June 30 is the contract\'s end, not the 9-month anniversary of September 30');
        System.assertEquals(0.02, row.Credit_Rate__c, '80,000 / 4,000,000');

        // Not co-termed: an amendment ending on its own anniversary is still normalised.
        Order_Form_Extraction__c own = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 5000,
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-09-30' }));
        System.assertEquals(Date.newInstance(2027, 9, 29), own.Contract_End_Date__c);
        System.assertEquals('Normalized', own.End_Date_Source__c);
    }

    // "TCV = ARR for mid-term credit upsells" (Deal Desk, 18 Dec 2026): the commitment on the
    // paper is the increase and the total as it stands - not grossed up, not prorated.
    @isTest
    static void supplement_midTermCreditUpsellCountsItsCommitmentAsItStands() {
        Opportunity up = coTermedSupplement(2250000, Date.newInstance(2026, 9, 30));
        // JB Capital: $14,000 for 700,000 credits over the nine months left, given for the term.
        Order_Form_Extraction__c forTerm = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Term',
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-06-30',
                'Total_Contract_Value' => 14000, 'Credits_Added' => 700000, 'Credits_Period' => 'contract',
                'Line_Items' => new List<Object>{
                    line('Paid Credits', 'Credit Allocation', 700000, null, 14000, 'Term') } }));
        System.assertEquals(14000, forTerm.Credit_Commit_Fee__c, 'Not 14,000 x 12/9 = 18,666.67');
        System.assertEquals(14000, forTerm.Incremental_ARR__c, 'Nothing else is priced: the commitment is the increase');
        System.assertEquals(14000, forTerm.Total_Contract_Value__c);
        System.assertEquals(0.02, forTerm.Credit_Rate__c, '14,000 / 700,000');
        System.assertEquals(14000, forTerm.Lines_Recurring_Annual__c);
        System.assertEquals(false, forTerm.Lines_Mismatch__c);
        System.assert(forTerm.Extract_Evidence__c.contains(OrderFormExtractionJob.CREDIT_TOP_UP), forTerm.Extract_Evidence__c);

        // Grandview: "$4,000.00 per year ... payable annually in advance", co-termed, no total written.
        Order_Form_Extraction__c perYear = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-06-30',
                'Incremental_Recurring_Fees' => 4000, 'Credit_Commit_Fee' => 4000,
                'Credits_Added' => 200000, 'Credits_Period' => 'year',
                'Line_Items' => new List<Object>{
                    line('Paid Credits', 'Credit Allocation / Credit Commitment Fee', 200000, null, 4000, 'Annual') } }));
        System.assertEquals(4000, perYear.Incremental_ARR__c);
        System.assertEquals(4000, perYear.Total_Contract_Value__c, 'Paid in full: not 4,000 x 9/12');
        System.assertEquals(0.02, perYear.Credit_Rate__c);
        System.assert(perYear.Extract_Evidence__c.contains('TCV = ARR'), perYear.Extract_Evidence__c);
    }

    // A row saved with its commitment grossed up to a year is put right from its stored reply.
    @isTest
    static void arrRederive_midTermCreditUpsellIsCountedAsItStands() {
        Account a = new Account(Name = 'Credit Top Up Co');
        insert a;
        Opportunity up = pairOpp(a.Id, 'Upsell', 5, 14000);
        Order_Form_Extraction__c saved = new Order_Form_Extraction__c(Opportunity__c = up.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Contract_Length_Months__c = 9, Total_Contract_Value__c = 14000, Credit_Commit_Fee__c = 18666.67,
            Credit_Rate__c = 0.026667, Credits_Added__c = 700000, Credits_Purchased__c = 700000, Extract_Evidence__c = '{}',
            Raw_Response__c = makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Term',
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-06-29',
                'Total_Contract_Value' => 14000, 'Credits_Added' => 700000, 'Credits_Period' => 'contract',
                'Line_Items' => new List<Object>{
                    line('Paid Credits', 'Credit Allocation', 700000, null, 14000, 'Term') } }));
        insert saved;

        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(true), 10);
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Incremental_ARR__c, Credit_Commit_Fee__c, Credit_Rate__c,
                                                 Total_Contract_Value__c
                                          FROM Order_Form_Extraction__c WHERE Id = :saved.Id];
        System.assertEquals(14000, after.Incremental_ARR__c);
        System.assertEquals(14000, after.Credit_Commit_Fee__c);
        System.assertEquals(0.02, after.Credit_Rate__c);
        System.assertEquals(14000, after.Total_Contract_Value__c);
        String report = [SELECT VersionData FROM ContentVersion WHERE Title LIKE 'ARR re-derivation report%' LIMIT 1]
            .VersionData.toString();
        System.assert(report.contains('Credit_Commit_Fee,18666.67,14000'), report);
    }

    // Seats added mid-term are prorated; a credit purchase aside from them counts as it stands
    // and is charged in full (Raheel, 18 Dec 2026). Cinven: nine users at $25,500 a year -
    // $21,250 for the ten months left, which the paper gives as its total - and a $20,000
    // Additional Credit Commitment for 1,000,000 credits.
    private static Map<String, Object> seatsAndCreditPurchasePaper() {
        return new Map<String, Object>{
            'Type' => 'Upsell', 'Value_Basis' => 'Annual',
            'Contract_Start_Date' => '2026-09-01', 'Contract_End_Date' => '2027-06-30',
            'Seats_Added' => 9, 'License_Fees' => 25500, 'Incremental_Recurring_Fees' => 25500,
            'Total_Contract_Value' => 21250, 'Credits_Added' => 1000000, 'Credits_Period' => 'contract',
            'Line_Items' => new List<Object>{
                line('Rogo Seats', 'Platform Fee', 9, null, 21250, 'Term'),
                line('Paid Credits', 'Additional Credit Commitment', 1000000, null, 20000, 'Term') } };
    }

    @isTest
    static void supplement_creditPurchaseAsideFromSeatsCountsAsItStands() {
        Opportunity up = coTermedSupplement(2250000, Date.newInstance(2026, 9, 1));
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(seatsAndCreditPurchasePaper()));
        System.assertEquals(10, row.Contract_Length_Months__c);
        System.assertEquals(20000, row.Credit_Commit_Fee__c, 'Not 20,000 x 12/10 = 24,000');
        System.assertEquals(45500, row.Incremental_ARR__c, 'Seats 25,500 a year + the credit purchase 20,000');
        System.assertEquals(0.02, row.Credit_Rate__c, '20,000 / 1,000,000');
        System.assertEquals(45500, row.Lines_Recurring_Annual__c, 'The seat line is a yearly fee again: 21,250 x 12/10');
        System.assertEquals(false, row.Lines_Mismatch__c);
        System.assertEquals(41250, row.Total_Contract_Value__c, 'Seats prorated 21,250 + the credit purchase in full');
        System.assert(row.Extract_Evidence__c.contains(OrderFormExtractionJob.CREDITS_ON_TOP), row.Extract_Evidence__c);

        // Credits that come with the seats, written per year and prorated with them (Aker: two
        // users at $11,000 and a $7,000 credit commitment a year, $15,000 for the ten months
        // left): everything stays a yearly figure and the paper's total is left as it is.
        Order_Form_Extraction__c bundled = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual',
                'Contract_Start_Date' => '2026-09-01', 'Contract_End_Date' => '2027-06-30',
                'Seats_Added' => 2, 'License_Fees' => 11000, 'Incremental_Recurring_Fees' => 18000,
                'Credit_Commit_Fee' => 7000, 'Total_Contract_Value' => 15000,
                'Credits_Added' => 350000, 'Credits_Period' => 'year',
                'Line_Items' => new List<Object>{
                    line('Rogo Seats', 'Platform Fee', 2, null, 11000, 'Annual'),
                    line('Paid Credits', 'Credit Commitment', 350000, null, 7000, 'Annual') } }));
        System.assertEquals(7000, bundled.Credit_Commit_Fee__c);
        System.assertEquals(18000, bundled.Incremental_ARR__c);
        System.assertEquals(15000, bundled.Total_Contract_Value__c, 'The paper prorates all of it: (11,000 + 7,000) x 10/12');
        System.assert(!bundled.Extract_Evidence__c.contains(OrderFormExtractionJob.CREDITS_ON_TOP), bundled.Extract_Evidence__c);
    }

    // A row saved with its credit purchase annualised and its total short of it is put right
    // from its stored reply.
    @isTest
    static void arrRederive_creditPurchaseBesideSeatsIsCountedAsItStands() {
        Account a = new Account(Name = 'Seats And Credits Co');
        insert a;
        Opportunity up = pairOpp(a.Id, 'Upsell', 5, 45500);
        Order_Form_Extraction__c saved = new Order_Form_Extraction__c(Opportunity__c = up.Id, Is_Current__c = true,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Contract_Length_Months__c = 10, Total_Contract_Value__c = 21250, License_Fees__c = 25500,
            Seats_Added__c = 9, Seat_Licenses__c = 9, Incremental_ARR__c = 49500, Credit_Commit_Fee__c = 24000,
            Credit_Rate__c = 0.024, Credits_Added__c = 1000000, Credits_Purchased__c = 1000000,
            Extract_Evidence__c = '{}', Raw_Response__c = makeAnthropicResponse(seatsAndCreditPurchasePaper()));
        insert saved;

        Test.startTest();
        Database.executeBatch(new OrderFormArrRederiveBatch(true), 10);
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Incremental_ARR__c, Credit_Commit_Fee__c, Credit_Rate__c,
                                                 Total_Contract_Value__c, License_Fees__c
                                          FROM Order_Form_Extraction__c WHERE Id = :saved.Id];
        System.assertEquals(45500, after.Incremental_ARR__c);
        System.assertEquals(20000, after.Credit_Commit_Fee__c);
        System.assertEquals(0.02, after.Credit_Rate__c);
        System.assertEquals(41250, after.Total_Contract_Value__c);
        System.assertEquals(25500, after.License_Fees__c, 'The seats are untouched');
    }

    @isTest
    static void supplement_seatCountGivenOnceIsTheChange() {
        // Goldman: 500 users added to a 500-user contract, the count reported as both
        // the total and the change on a paper that prices only the users it adds.
        Opportunity up = coTermedSupplement(null, Date.newInstance(2026, 11, 1));   // prior paper: 260 seats
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Incremental_Recurring_Fees' => 862789,
                'Contract_Start_Date' => '2026-11-01', 'Contract_End_Date' => '2027-06-30',
                'Seat_Licenses' => 260, 'Seats_Added' => 260 }));
        System.assertEquals(260, row.Seats_Added__c, 'Not 260 - 260 = 0');
        System.assertEquals(520, row.Resulting_Seats__c);
        System.assertEquals(260, row.Seat_Licenses__c, 'The seats on this order form');
        System.assertEquals(862789, row.Incremental_ARR__c);
    }

    // ---- Product lines (2026-11-12) ----

    private static Map<String, Object> line(String product, String label, Object quantity, Object unitPrice,
                                            Object amount, String basis) {
        return new Map<String, Object>{ 'product' => product, 'label' => label, 'quantity' => quantity,
            'unit_price' => unitPrice, 'amount' => amount, 'basis' => basis, 'quote' => label };
    }

    @isTest
    static void lines_rogoAndArvoOnOnePaper() {
        Opportunity opp = insertOpp('Mixed Paper', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Annual', 'Contract_Length_Months' => 12,
                'Seat_Licenses' => 10, 'License_Fees' => 50000, 'Recurring_Fees_Stated' => 74000,
                'Line_Items' => new List<Object>{
                    line('Rogo Seats', 'Platform Fee', 10, null, 50000, 'Annual'),
                    line('Rogo Notes', 'Arvo Subscription', 20, 100, null, 'per license per month'),
                    line('Free Credits', 'Incentive Credits', 100000, null, null, null),
                    line('Professional Services', 'CRM Integration', null, null, 4000, 'One-time') } }));

        System.assertEquals(10, row.Seat_Licenses__c, 'Rogo seats only');
        System.assertEquals(20, row.Arvo_Seats__c, 'Rogo Notes is Arvo');
        System.assertEquals(100000, row.Free_Credits__c);
        System.assertEquals(74000, row.Lines_Recurring_Annual__c, '50,000 + 100 x 20 x 12; the integration is one-time');
        System.assertEquals(false, row.Lines_Mismatch__c);
        List<OrderFormLines.Line> lines = OrderFormLines.fromJson(row.Line_Items__c);
        System.assertEquals(4, lines.size());
        System.assertEquals('Arvo Seats', lines[1].product);
        System.assertEquals(24000, lines[1].annualAmount);
        System.assertEquals(false, lines[3].recurring);
        System.assertNotEquals(null, row.Lines_Read_At__c);
    }

    @isTest
    static void lines_perLicensePriceIsNotTheFee() {
        // Haveli (Arvo): "Month 1-12 Fees (per license per month): $100" read as the
        // recurring fees and the licence fee - ARR came out at 1,200.
        Opportunity opp = insertOpp('Arvo Per License', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Value_Basis' => 'Monthly', 'Contract_Length_Months' => 12,
                'Seat_Licenses' => 20, 'Recurring_Fees_Stated' => 100, 'License_Fees' => 100, 'Unit_Price' => 100,
                'Line_Items' => new List<Object>{ line('Arvo Seats', 'Month 1-12 Fees', 20, 100, null, 'Monthly') } }));
        System.assertEquals(24000, row.Annual_Recurring_Revenue__c, '100 x 20 licenses x 12, not 100 x 12');
        System.assertEquals(null, row.License_Fees__c, 'A per-license price is not the licence fee');
        System.assertEquals(20, row.Arvo_Seats__c);
        System.assertEquals(false, row.Lines_Mismatch__c);
    }

    @isTest
    static void lines_auditAgainstTheArr() {
        // Peel Hunt with lines: the credit line supplies the missed commitment.
        Opportunity opp = insertOpp('Lines Audit', 'Closed Won');
        Map<String, Object> fields = new Map<String, Object>{
            'Type' => 'New Business', 'Value_Basis' => 'Annual', 'Contract_Length_Months' => 12,
            'Seat_Licenses' => 25, 'License_Fees' => 69000, 'Recurring_Fees_Stated' => 115000,
            'Credits_Purchased' => 2300000, 'Credits_Period' => 'contract',
            'Line_Items' => new List<Object>{
                line('Rogo Seats', 'Platform Fee', 25, null, 69000, 'Annual'),
                line('Paid Credits', 'Credit Commitment', 2300000, null, 46000, 'Annual') } };
        Order_Form_Extraction__c ok = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(fields));
        System.assertEquals(46000, ok.Credit_Commit_Fee__c, 'From the credit line');
        System.assertEquals(0.02, ok.Credit_Rate__c);
        System.assertEquals(115000, ok.Lines_Recurring_Annual__c);
        System.assertEquals(false, ok.Lines_Mismatch__c);

        // The read left the credits line out: it is added from the credit commitment.
        fields.put('Credit_Commit_Fee', 46000);
        fields.put('Line_Items', new List<Object>{ line('Rogo Seats', 'Platform Fee', 25, null, 69000, 'Annual') });
        Order_Form_Extraction__c filled = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(fields));
        System.assertEquals(115000, filled.Lines_Recurring_Annual__c, 'Seats 69,000 + the added 46,000 credits line');
        System.assertEquals(false, filled.Lines_Mismatch__c);
        System.assert(filled.Extract_Evidence__c.contains('Added a Paid Credits line'), filled.Extract_Evidence__c);

        // A misread seat amount: the lines no longer add up to the ARR.
        fields.put('Line_Items', new List<Object>{ line('Rogo Seats', 'Platform Fee', 25, null, 60000, 'Annual') });
        Order_Form_Extraction__c off = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(fields));
        System.assertEquals(true, off.Lines_Mismatch__c);
        System.assert(off.Extract_Evidence__c.contains('The lines add up to 106000'), off.Extract_Evidence__c);
    }

    // ---- Credit commitment missed by the read (Peel Hunt, 2026-11-12) ----

    @isTest
    static void creditCommit_recoveredFromTheStatedTotal() {
        // "Platform Fee: USD $69,000.00 per year ... Credit Commitment: USD $46,000.00 per year"
        // for 2,300,000 credits, read with no Credit_Commit_Fee.
        Opportunity opp = insertOpp('Peel Hunt Land', 'Closed Won');
        Map<String, Object> fields = new Map<String, Object>{
            'Type' => 'New Business', 'Value_Basis' => 'Annual', 'Contract_Length_Months' => 12,
            'License_Fees' => 69000, 'Recurring_Fees_Stated' => 115000,
            'Credits_Purchased' => 2300000, 'Credits_Period' => 'contract', 'Overage_Rate' => 0.02,
            'Extract_Evidence' => new Map<String, Object>{ 'Recurring_Fees_Stated' => new Map<String, Object>{
                'quote' => 'Platform Fee: USD $69,000.00 per year ... Credit Commitment: USD $46,000.00 per year',
                'clause' => 'Order Form - Platform Fee and Credit Commitment' } } };
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(fields));
        System.assertEquals(46000, row.Credit_Commit_Fee__c, '115,000 - 69,000');
        System.assertEquals(0.02, row.Credit_Rate__c, '46,000 / 2,300,000 - not the seats\' 69,000');
        System.assertEquals(115000, row.Annual_Recurring_Revenue__c);
        System.assert(row.Derived_Fields__c.contains('Credit_Commit_Fee'), row.Derived_Fields__c);

        // A total that does not quote a credit line says nothing about a commitment.
        fields.put('Extract_Evidence', new Map<String, Object>{ 'Recurring_Fees_Stated' => new Map<String, Object>{
            'quote' => 'Platform Fee: USD $69,000.00 per year; Data Fee: USD $46,000.00 per year', 'clause' => 'Fees' } });
        Order_Form_Extraction__c other = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(fields));
        System.assertEquals(null, other.Credit_Commit_Fee__c);
    }

    // ---- Credit rollover (2026-11-08) ----

    private static Order_Form_Extraction__c rolloverRead(Id oppId, Map<String, Object> fields) {
        Map<String, Object> f = new Map<String, Object>{ 'Type' => 'New Business' };
        f.putAll(fields);
        return OrderFormExtractionJob.buildFromResponseBody(oppId, new List<Id>(), makeAnthropicResponse(f));
    }

    @isTest
    static void creditRollover_readAndChecked() {
        Opportunity opp = insertOpp('Rollover', 'Closed Won');

        // DC Advisory: non-binding.
        Order_Form_Extraction__c dca = rolloverRead(opp.Id, new Map<String, Object>{ 'Credit_Rollover' => 'Negotiable',
            'Credit_Rollover_Terms' => 'Unused credits at term end may be negotiated to roll over into new term by mutual conversation.' });
        System.assertEquals('Negotiable', dca.Credit_Rollover__c);
        System.assertEquals(null, dca.Credit_Rollover_Percent__c);
        System.assert(dca.Credit_Rollover_Terms__c.startsWith('Unused credits at term end'), dca.Credit_Rollover_Terms__c);

        // LionTree: a capped share; the percent is read from the clause when not given.
        Order_Form_Extraction__c lionTree = rolloverRead(opp.Id, new Map<String, Object>{ 'Credit_Rollover' => 'Partial',
            'Credit_Rollover_Terms' => 'Up to 20% of unused Credits will roll over from a Subscription Period.' });
        System.assertEquals('Partial', lionTree.Credit_Rollover__c);
        System.assertEquals(20, lionTree.Credit_Rollover_Percent__c);

        // The usual clause.
        Order_Form_Extraction__c none = rolloverRead(opp.Id, new Map<String, Object>{ 'Credit_Rollover' => 'No rollover',
            'Credit_Rollover_Percent' => 15, 'Credit_Rollover_Terms' => 'Unused Credits do not roll over to a new term.' });
        System.assertEquals('No Rollover', none.Credit_Rollover__c);
        System.assertEquals(null, none.Credit_Rollover_Percent__c, 'Only a Partial answer carries a cap');

        // ATLAS: use any time within the term is not rollover.
        Order_Form_Extraction__c withinTerm = rolloverRead(opp.Id, new Map<String, Object>{ 'Credit_Rollover' => 'Full',
            'Credit_Rollover_Terms' => 'The Credit Allocation will carry forward for consumption at any point during the Initial Subscription Period.' });
        System.assertEquals('Not specified', withinTerm.Credit_Rollover__c);
        System.assertEquals(null, withinTerm.Credit_Rollover_Terms__c);
        System.assert(withinTerm.Derived_Fields__c.contains('Credit_Rollover'), withinTerm.Derived_Fields__c);

        // Silent.
        Order_Form_Extraction__c silent = rolloverRead(opp.Id, new Map<String, Object>{ 'Credit_Rollover' => 'Not specified' });
        System.assertEquals('Not specified', silent.Credit_Rollover__c);

        System.assertEquals('Full', OrderFormPicklistMapper.mapCreditRollover('Full'));
        System.assertEquals('Partial', OrderFormPicklistMapper.mapCreditRollover('up to 20%'));
        System.assertEquals(null, OrderFormPicklistMapper.mapCreditRollover('something else'));
        System.assertEquals(null, OrderFormPicklistMapper.mapCreditRollover(null));
    }

    // ---- Legal's "Model changes: notice or approval" column ----

    @isTest
    static void modelChange_headingAndCellAreCaptured() {
        Opportunity opp = insertOpp('Model Change', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business',
                'Model_Change_Requirement' => 'Approval + Notice',
                'Model_Change_Terms' => 'Approval + notice: 90 days\' notice for approval of a new model not covered by the AI Tools identified in the Transaction Document. §§1, 2.3.' }));
        System.assertEquals('Approval + notice', row.Model_Change_Requirement__c);
        System.assert(row.Model_Change_Terms__c.startsWith('Approval + notice: 90 days'), row.Model_Change_Terms__c);

        System.assertEquals('Notice', OrderFormPicklistMapper.mapModelChangeRequirement('Notice'));
        System.assertEquals('Approval', OrderFormPicklistMapper.mapModelChangeRequirement('approval'));
        System.assertEquals('Conditional', OrderFormPicklistMapper.mapModelChangeRequirement('Conditional notice / approval'));
        System.assertEquals('None identified', OrderFormPicklistMapper.mapModelChangeRequirement('None identified'));
        System.assertEquals('Unresolved', OrderFormPicklistMapper.mapModelChangeRequirement('Unresolved'));
        System.assertEquals(null, OrderFormPicklistMapper.mapModelChangeRequirement('maybe'));
        System.assertEquals(null, OrderFormPicklistMapper.mapModelChangeRequirement(null));

        // The heading comes from the three yes/no answers, not the model's label.
        System.assertEquals('Notice', OrderFormExtractionJob.modelChangeHeading('Approval', false, true, false),
            'BofA: notice only, whatever the label says');
        System.assertEquals('Approval + notice', OrderFormExtractionJob.modelChangeHeading('Approval', true, true, false),
            'Truist: notice ahead so the customer can approve');
        System.assertEquals('Approval', OrderFormExtractionJob.modelChangeHeading('Approval + notice', true, false, false),
            'Citizens: a deadline for the approval request is part of the approval');
        System.assertEquals('Conditional', OrderFormExtractionJob.modelChangeHeading('Approval + notice', true, true, true),
            'BNP: only when the agreed description / purpose / risk changes');
        System.assertEquals('Unresolved', OrderFormExtractionJob.modelChangeHeading('Unresolved', true, true, false));
        System.assertEquals('Notice', OrderFormExtractionJob.modelChangeHeading('Notice', null, null, null),
            'Missing answers keep the label');

        // A "yes" must be borne out by its quote.
        String bofa = 'Any initial use or material changes to any Model requires (ninety) 90 days\' prior written notice to the Relationship Manager and documentation';
        System.assertEquals(false, OrderFormExtractionJob.supportedConsent(true, bofa), 'Notice is not consent');
        System.assertEquals(true, OrderFormExtractionJob.supportedNotice(true, bofa));
        System.assertEquals(false, OrderFormExtractionJob.supportedConsent(true,
            'JPMC, upon notification of a Material Model Change, may reject the Material Model Change.'),
            'A right to reject is not consent');
        System.assertEquals(false, OrderFormExtractionJob.supportedNotice(true,
            'Provider shall not, without GS\'s prior written consent, materially change any AI System'),
            'No notice words');
        System.assertEquals(false, OrderFormExtractionJob.supportedNotice(true, 'Provider must promptly notify GS of any new AI Tool.'),
            'Notice without a stated period does not count');
        String citizens = 'Any Supplier request for consent to use an AI Tool will be provided on no less than 90 days\' prior written notice';
        System.assertEquals(true, OrderFormExtractionJob.supportedConsent(true, citizens));
        System.assertEquals(false, OrderFormExtractionJob.supportedNotice(true, citizens),
            'A lead time for the consent request is part of the approval');
        String truist = 'Supplier will also provide Truist with 90 days\' notice of any new AI Tools for Truist\'s approval';
        System.assertEquals(true, OrderFormExtractionJob.supportedConsent(true, truist));
        System.assertEquals(true, OrderFormExtractionJob.supportedNotice(true, truist), 'Notice so the customer can approve');
        System.assertEquals(true, OrderFormExtractionJob.supportedNotice(true, null), 'No quote: the answer stands');
        System.assertEquals(false, OrderFormExtractionJob.supportedConsent(false, truist), 'A no stays a no');

        // End to end: the derived heading also leads the cell.
        Order_Form_Extraction__c derived = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'New Business', 'Model_Change_Requirement' => 'Approval',
                'Model_Change_Consent' => true, 'Model_Change_Notice' => true, 'Model_Change_Conditional' => false,
                'Model_Change_Terms' => 'Approval: 90 days\' notice before initial use or a material change. §8.5.',
                'Extract_Evidence' => new Map<String, Object>{ 'Model_Change_Requirement' => new Map<String, Object>{
                    'clause' => '§8.5', 'quote' => 'Any initial use or material change requires 90 days\' prior written notice and documentation.' } } }));
        System.assertEquals('Notice', derived.Model_Change_Requirement__c);
        System.assert(derived.Model_Change_Terms__c.startsWith('Notice: 90 days'), derived.Model_Change_Terms__c);

        // The cell always leads with its heading, not a clause title.
        System.assertEquals('Notice: Any initial use or material change requires 90 days\' notice. §8.5.',
            OrderFormExtractionJob.modelChangeCell('Notice',
                'Use of Model (GPA Section 8.5): Any initial use or material change requires 90 days\' notice. §8.5.'));
        System.assertEquals('Approval + notice: 90 days\' notice for approval. §2.3.',
            OrderFormExtractionJob.modelChangeCell('Approval + notice', 'approval + notice: 90 days\' notice for approval. §2.3.'));
        System.assertEquals('Approval: Prior written consent; no fixed lead time.',
            OrderFormExtractionJob.modelChangeCell('Approval', 'Prior written consent; no fixed lead time.'));
        System.assertEquals(null, OrderFormExtractionJob.modelChangeCell('Notice', null));
    }

    // ---- 6. Clamp out-of-range numbers ----

    @isTest
    static void clamp_outOfRangeNumberKeepsRowAndRecordsRawValue() {
        Opportunity opp = insertOpp('Notice 2700', 'Closed Won');
        String body = makeAnthropicResponse(new Map<String, Object>{
            'Type' => 'New Business',
            'Subprocessor_Notice_Period_Days' => 2700,     // Number(3,0) holds 999
            'Renewal_Fee_Escalator_Percent' => 150          // Percent(2,0) holds 99
        });
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(), body);
        insert row;   // previously NUMBER_OUTSIDE_VALID_RANGE

        System.assertEquals('Success', row.Extraction_Status__c);
        System.assertEquals(999, row.Subprocessor_Notice_Period__c);
        System.assertEquals(99, row.Renewal_Fee_Escalator__c);
        System.assert(row.Derived_Fields__c.contains('Subprocessor_Notice_Period(clamped)'), row.Derived_Fields__c);
        System.assert(row.Extract_Evidence__c.contains('2700'), 'Raw value kept in evidence: ' + row.Extract_Evidence__c);
        System.assertEquals(999, OrderFormExtractionJob.maxForPrecision(3, 0));
        System.assertEquals(99999999999999.99, OrderFormExtractionJob.maxForPrecision(16, 2));
    }

    // ---- 7. Inclusive end date and its source ----

    @isTest
    static void endDate_sourceRecordsStatedNormalizedDerived() {
        Opportunity opp = insertOpp('End Date Sources', 'Closed Won');
        Order_Form_Extraction__c normalized = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-09-30' }));
        System.assertEquals(Date.newInstance(2027, 9, 29), normalized.Contract_End_Date__c);
        System.assertEquals('Normalized', normalized.End_Date_Source__c);
        System.assertEquals(12, normalized.Contract_Length_Months__c, 'Anniversary paper does not read as 12.03 months');

        Order_Form_Extraction__c derived = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Contract_Start_Date' => '2026-09-30', 'Contract_Length_Months' => 12 }));
        System.assertEquals(Date.newInstance(2027, 9, 29), derived.Contract_End_Date__c);
        System.assertEquals('Derived', derived.End_Date_Source__c);

        Order_Form_Extraction__c stated = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Contract_Start_Date' => '2026-09-30', 'Contract_End_Date' => '2027-09-29' }));
        System.assertEquals(Date.newInstance(2027, 9, 29), stated.Contract_End_Date__c);
        System.assertEquals('Stated', stated.End_Date_Source__c);
        System.assertEquals(12, stated.Contract_Length_Months__c);
    }

    // ---- 8. Metered-inference fields ----

    @isTest
    static void metered_statedCreditRateAndFreeTier() {
        Opportunity opp = insertOpp('Felix Light', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Recurring_Fees_Stated' => 10000, 'Value_Basis' => 'Annual',
                'Credits_Purchased' => 200000, 'Credits_Period' => 'year',
                'Credit_Rate_Stated' => 0.03, 'Free_Tier_Retained' => 'Yes'
            }));
        System.assertEquals(0.03, row.Credit_Rate__c, 'A stated rate wins over the derived one');
        System.assert(row.Derived_Fields__c == null || !row.Derived_Fields__c.contains('Credit_Rate'), row.Derived_Fields__c);
        System.assertEquals('Yes', row.Free_Tier_Retained__c);

        Order_Form_Extraction__c silent = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{ 'Type' => 'New Business' }));
        System.assertEquals('Not specified', silent.Free_Tier_Retained__c);
        System.assertEquals(null, silent.Overage_Rate__c);
    }

    // ---- 9. Version linking and the quality ladder ----

    private static Order_Form_Extraction__c completeRow(Id oppId, Boolean isCurrent) {
        return new Order_Form_Extraction__c(Opportunity__c = oppId, Extraction_Status__c = 'Success',
            Extracted_At__c = System.now().addDays(-1), Is_Current__c = isCurrent,
            Contract_Start_Date__c = Date.newInstance(2026, 1, 1), Contract_End_Date__c = Date.newInstance(2026, 12, 31),
            Annual_Recurring_Revenue__c = 1000);
    }

    @isTest
    static void versioning_thinReextractionDoesNotDisplaceCompleteRow() {
        Opportunity opp = insertOpp('Keep Complete', 'Closed Won');
        Order_Form_Extraction__c complete = completeRow(opp.Id, true);
        insert complete;
        // A screenshot re-extraction: order form seen, but no dates / ARR / TCV.
        Order_Form_Extraction__c thin = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponseRaw(new Map<String, Object>{
                'Documents' => new List<Object>{ doc(1, 'Current', 'Order Form') }, 'Seat_Licenses' => 3 }));
        System.assertEquals('Incomplete', thin.Extraction_Status__c);

        Test.startTest();
        OrderFormVersioning.insertWithVersioning(new List<Order_Form_Extraction__c>{ thin });
        Test.stopTest();

        System.assertEquals(true, [SELECT Is_Current__c FROM Order_Form_Extraction__c WHERE Id = :complete.Id].Is_Current__c,
            'The complete row stays current');
        Order_Form_Extraction__c t = [SELECT Is_Current__c, Supersedes__c FROM Order_Form_Extraction__c WHERE Id = :thin.Id];
        System.assertEquals(false, t.Is_Current__c);
        System.assertEquals(complete.Id, t.Supersedes__c, 'Still linked into the version history');
    }

    @isTest
    static void versioning_noOrderFormReplacesHollowLegacySuccess() {
        Opportunity opp = insertOpp('Hollow Legacy', 'Closed Won');
        // Pre-fix MidCap row: "Success" with every economic field null.
        Order_Form_Extraction__c hollow = new Order_Form_Extraction__c(Opportunity__c = opp.Id,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now().addDays(-1), Is_Current__c = true);
        insert hollow;
        Order_Form_Extraction__c fresh = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponseRaw(new Map<String, Object>{
                'Documents' => new List<Object>{ doc(1, 'Current', 'MNDA'), doc(2, 'Current', 'MSA') } }));

        Test.startTest();
        OrderFormVersioning.insertWithVersioning(new List<Order_Form_Extraction__c>{ fresh });
        Test.stopTest();

        System.assertEquals(false, [SELECT Is_Current__c FROM Order_Form_Extraction__c WHERE Id = :hollow.Id].Is_Current__c);
        Order_Form_Extraction__c f = [SELECT Is_Current__c, Supersedes__c, Extraction_Status__c FROM Order_Form_Extraction__c WHERE Id = :fresh.Id];
        System.assertEquals('No Order Form', f.Extraction_Status__c);
        System.assertEquals(true, f.Is_Current__c, 'The honest No Order Form row replaces the hollow Success');
        System.assertEquals(hollow.Id, f.Supersedes__c);
    }

    @isTest
    static void versioning_rankLadder() {
        Id oppId = insertOpp('Ladder', 'Closed Won').Id;
        System.assertEquals(3, OrderFormVersioning.rank(completeRow(oppId, false)));
        System.assertEquals(2, OrderFormVersioning.rank(new Order_Form_Extraction__c(Extraction_Status__c = 'Incomplete')));
        System.assertEquals(1, OrderFormVersioning.rank(new Order_Form_Extraction__c(Extraction_Status__c = 'No Order Form')));
        System.assertEquals(1, OrderFormVersioning.rank(new Order_Form_Extraction__c(Extraction_Status__c = 'Success')),
            'A legacy Success without the minimums ranks with No Order Form');
        System.assertEquals(0, OrderFormVersioning.rank(new Order_Form_Extraction__c(Extraction_Status__c = 'API Failed')));
        System.assertEquals(false, OrderFormVersioning.isAtLeastAsGood(
            new Order_Form_Extraction__c(Extraction_Status__c = 'Parse Failed'),
            new Order_Form_Extraction__c(Extraction_Status__c = 'API Failed')),
            'A failure never displaces anything');
        Order_Form_Extraction__c pilot = new Order_Form_Extraction__c(Extraction_Status__c = 'Success', Type__c = 'Pilot',
            Contract_Start_Date__c = Date.today(), Contract_End_Date__c = Date.today().addDays(30), Trial_Price__c = 0);
        System.assertEquals(3, OrderFormVersioning.rank(pilot), 'A pilot with dates and a stated fee (even 0) meets the minimums');
        pilot.Trial_Price__c = null;
        System.assertEquals(1, OrderFormVersioning.rank(pilot), 'A pilot whose fee was not read does not');
    }

    @isTest
    static void runRefresh_correctsHollowSuccessToNoOrderForm() {
        Opportunity opp = insertOpp('Refresh Hollow', 'Closed Won');
        attachSignedFile(opp.Id, 'signed__MNDA');
        Order_Form_Extraction__c hollow = new Order_Form_Extraction__c(Opportunity__c = opp.Id,
            Extraction_Status__c = 'Success', Extracted_At__c = System.now(), Is_Current__c = true);
        insert hollow;

        MockAnthropic mock = new MockAnthropic();
        mock.responseBody = makeAnthropicResponseRaw(new Map<String, Object>{
            'Documents' => new List<Object>{ doc(1, 'Current', 'MNDA') } });
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        OrderFormBackfillBatch.runRefresh(Datetime.now().addMinutes(1));
        Test.stopTest();

        Order_Form_Extraction__c after = [SELECT Id, Extraction_Status__c, Is_Current__c
                                          FROM Order_Form_Extraction__c WHERE Opportunity__c = :opp.Id];
        System.assertEquals(hollow.Id, after.Id, 'Updated in place');
        System.assertEquals('No Order Form', after.Extraction_Status__c);
        System.assertEquals(true, after.Is_Current__c);
    }

    @isTest
    static void amendment_reextractionExcludesItsOwnAppliedRow() {
        // After the amendment is applied, its own row (and the contract totals it
        // fed) must not become its baseline - a refresh would otherwise derive 0.
        Opportunity up = governedAmendment('Upsell');
        Id contractId = [SELECT ContractId FROM Opportunity WHERE Id = :[SELECT Base_Opportunity__c FROM Opportunity WHERE Id = :up.Id].Base_Opportunity__c].ContractId;
        insert new Order_Form_Extraction__c(Opportunity__c = up.Id, Extraction_Status__c = 'Success',
            Is_Current__c = true, Extracted_At__c = System.now().addDays(-1), Type__c = 'Upsell',
            Contract_Start_Date__c = Date.today(), Contract_End_Date__c = Date.today().addDays(364),
            Annual_Recurring_Revenue__c = 150000, Resulting_ARR__c = 150000, Resulting_Seats__c = 15,
            Credits_Purchased__c = 300000, Credits_Added__c = 100000, Applied_Contract__c = contractId);

        Order_Form_Extraction__c again = OrderFormExtractionJob.buildFromResponseBody(up.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Type' => 'Upsell', 'Value_Basis' => 'Annual', 'Recurring_Fees_Stated' => 150000,
                'Seat_Licenses' => 15, 'Credits_Purchased' => 300000, 'Credits_Period' => 'year' }));
        System.assertEquals(50000, again.Incremental_ARR__c, 'Same increment on re-extraction');
        System.assertEquals(5, again.Seats_Added__c);
        System.assertEquals(100000, again.Credits_Added__c);
    }

    @isTest
    static void endDate_dayTermAnniversaryIsNormalised() {
        Opportunity opp = insertOpp('90 Day Pilot', 'Closed Won');
        Order_Form_Extraction__c row = OrderFormExtractionJob.buildFromResponseBody(opp.Id, new List<Id>(),
            makeAnthropicResponse(new Map<String, Object>{
                'Contract_Start_Date' => '2026-01-01', 'Contract_Length_Days' => 90, 'Contract_End_Date' => '2026-04-01' }));
        System.assertEquals(Date.newInstance(2026, 3, 31), row.Contract_End_Date__c, 'start + 90 days stated -> inclusive end');
        System.assertEquals('Normalized', row.End_Date_Source__c);
    }

    @isTest
    static void valueBasisAndShortTerms() {
        System.assertEquals('Annual', OrderFormPicklistMapper.mapValueBasis('Annual contract value'));
        System.assertEquals('Term', OrderFormPicklistMapper.mapValueBasis('for the Subscription Period'));
        System.assertEquals(null, OrderFormPicklistMapper.mapValueBasis('unclear'));
        System.assertEquals(0.10, OrderFormExtractionJob.termMonths(Date.newInstance(2026, 1, 1), Date.newInstance(2026, 1, 3)),
            'A 3-day term is not snapped to 0 months');
    }

    @isTest
    static void opportunityApplier_incompleteRowFillsBlankSeats() {
        // An email seat-add is Incomplete (no ARR/TCV) but its seats still reach the Opp.
        Opportunity opp = insertOpp('Email Seat Add', 'Closed Won');
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Opportunity__c = opp.Id,
            Extraction_Status__c = 'Incomplete', Extracted_At__c = System.now(), Type__c = 'Upsell',
            Seat_Licenses__c = 5, Applied_To_Opportunity__c = false);
        insert row;
        OrderFormApplier.Request req = new OrderFormApplier.Request();
        req.extractionId = row.Id;
        Test.startTest();
        OrderFormApplier.apply(new List<OrderFormApplier.Request>{ req });
        Test.stopTest();
        System.assertEquals(5, [SELECT Seat_Licenses__c FROM Opportunity WHERE Id = :opp.Id].Seat_Licenses__c);
    }
}
