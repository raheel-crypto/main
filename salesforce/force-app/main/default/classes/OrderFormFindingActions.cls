/**
 * The review screen on an Order Form Extraction (LWC orderFormReview): its
 * verification status, open alerts, and the current review's findings, each
 * with Accept / Dismiss.
 *
 * Accept on a finding that proposes a value (Set Value / Clear Value) for an
 * extraction field writes that value - or one the person typed instead - to the
 * extraction, keeps it as a human override (OrderFormOverrides: a re-read never
 * undoes it), and rebuilds the contract the deal is applied to. A product-line
 * or document finding is accepted without writing anything (fix those on the
 * lines). Dismiss needs a reason. Either way the decision is stamped and
 * carries over to the same finding on later reviews (Fingerprint__c).
 * Accepting changes the reviewed values, so the review goes out of date: use
 * Re-review when done.
 */
public with sharing class OrderFormFindingActions {

    public class FindingView {
        @AuraEnabled public Id id;
        @AuraEnabled public String name;
        @AuraEnabled public String field;
        @AuraEnabled public String fieldLabel;
        @AuraEnabled public String severity;
        @AuraEnabled public String category;
        @AuraEnabled public String origin;
        @AuraEnabled public String action;
        @AuraEnabled public String currentValue;
        @AuraEnabled public String proposedValue;
        @AuraEnabled public String evidence;
        @AuraEnabled public String explanation;
        @AuraEnabled public String productRef;
        @AuraEnabled public String status;
        @AuraEnabled public String note;
        @AuraEnabled public Boolean canApply;
    }

    public class AlertView {
        @AuraEnabled public Id id;
        @AuraEnabled public String kind;
        @AuraEnabled public String severity;
        @AuraEnabled public String status;
        @AuraEnabled public String message;
    }

    public class Screen {
        @AuraEnabled public Id extractionId;
        @AuraEnabled public String verification;
        @AuraEnabled public String verificationNotes;
        @AuraEnabled public String reconciliation;
        @AuraEnabled public String reconciliationNotes;
        @AuraEnabled public String reviewStatus;
        @AuraEnabled public Boolean reviewStale;
        @AuraEnabled public String reviewSummary;
        @AuraEnabled public List<FindingView> findings = new List<FindingView>();
        @AuraEnabled public List<AlertView> alerts = new List<AlertView>();
        @AuraEnabled public Integer decided = 0;
    }

    private static final Set<String> APPLYING = new Set<String>{ 'Set Value', 'Clear Value' };

    @AuraEnabled
    public static Screen load(Id extractionId) {
        Screen s = new Screen();
        s.extractionId = extractionId;
        List<Order_Form_Extraction__c> rows = [
            SELECT Id, Opportunity__c, Verification_Status__c, Verification_Notes__c, Reconciliation_Status__c,
                   Reconciliation_Notes__c
            FROM Order_Form_Extraction__c WHERE Id = :extractionId
        ];
        if (rows.isEmpty()) return s;
        Order_Form_Extraction__c r = rows[0];
        s.verification = r.Verification_Status__c;
        s.verificationNotes = r.Verification_Notes__c;
        s.reconciliation = r.Reconciliation_Status__c;
        s.reconciliationNotes = r.Reconciliation_Notes__c;

        List<Order_Form_Review__c> reviews = [
            SELECT Id, Status__c, Is_Stale__c, Summary__c FROM Order_Form_Review__c
            WHERE Extraction__c = :extractionId AND Is_Current__c = true ORDER BY CreatedDate DESC LIMIT 1
        ];
        if (!reviews.isEmpty()) {
            s.reviewStatus = reviews[0].Status__c;
            s.reviewStale = reviews[0].Is_Stale__c == true;
            s.reviewSummary = reviews[0].Summary__c;
            for (Order_Form_Review_Finding__c f : [
                SELECT Id, Name, Field__c, Severity__c, Category__c, Origin__c, Correction_Action__c, Current_Value__c,
                       Proposed_Value__c, Evidence__c, Explanation__c, Product_Ref__c, Status__c, Disposition_Note__c
                FROM Order_Form_Review_Finding__c WHERE Review__c = :reviews[0].Id
                ORDER BY Status__c DESC, Severity__c ASC, Name ASC
            ]) {
                if (f.Status__c != 'Open') s.decided++;
                s.findings.add(view(f));
            }
        }
        if (r.Opportunity__c != null) {
            for (Order_Form_Alert__c a : [
                SELECT Id, Kind__c, Severity__c, Status__c, Message__c FROM Order_Form_Alert__c
                WHERE Opportunity__c = :r.Opportunity__c AND Status__c IN :OrderFormVerification.OPEN_ALERT
                  AND Kind__c != 'Daily Digest'
                ORDER BY CreatedDate DESC LIMIT 50
            ]) {
                AlertView v = new AlertView();
                v.id = a.Id;
                v.kind = a.Kind__c;
                v.severity = a.Severity__c;
                v.status = a.Status__c;
                v.message = a.Message__c;
                s.alerts.add(v);
            }
        }
        return s;
    }

    @AuraEnabled
    public static Screen accept(Id findingId, String value, String note) {
        try {
            Order_Form_Review_Finding__c f = finding(findingId);
            Boolean applies = canApply(f);
            if (applies) {
                String apiField = apiFieldOf(f.Field__c);
                Schema.DescribeFieldResult d = OrderFormOverrides.describe(apiField);
                String raw = f.Correction_Action__c == 'Clear Value' ? null
                    : (String.isNotBlank(value) ? value : f.Proposed_Value__c);
                Object newValue = OrderFormOverrides.typed(d, raw);
                Id extractionId = f.Extraction__c;
                List<SObject> found = Database.query(
                    'SELECT Id, Human_Overrides__c, Applied_Contract__c, ' + apiField
                    + ' FROM Order_Form_Extraction__c WHERE Id = :extractionId'
                );
                Order_Form_Extraction__c cur = (Order_Form_Extraction__c) found[0];
                Map<String, OrderFormOverrides.Entry> entries = OrderFormOverrides.parse(cur.Human_Overrides__c);
                OrderFormOverrides.Entry entry = new OrderFormOverrides.Entry();
                entry.value = raw;
                entry.was = entries.containsKey(apiField) ? entries.get(apiField).was : str(cur.get(apiField));
                entry.byId = UserInfo.getUserId();
                entry.byName = UserInfo.getName();
                entry.at = System.now().formatGmt('yyyy-MM-dd\'T\'HH:mm:ss\'Z\'');
                entry.finding = f.Id;
                entries.put(apiField, entry);
                Order_Form_Extraction__c upd = new Order_Form_Extraction__c(Id = cur.Id,
                    Human_Overrides__c = System.JSON.serialize(entries));
                upd.put(apiField, newValue);
                update upd;
                if (cur.Applied_Contract__c != null && !Test.isRunningTest()) {
                    System.enqueueJob(new ContractRebuildJob(null, new Set<Id>{ cur.Applied_Contract__c }));
                }
            }
            update new Order_Form_Review_Finding__c(Id = f.Id, Status__c = 'Accepted', Applied__c = applies,
                Disposition_Note__c = String.isBlank(note) ? null : note.trim().left(2000),
                Decided_By__c = UserInfo.getUserId(), Decided_At__c = System.now());
            OrderFormVerification.refresh(new Set<Id>{ f.Extraction__c });
            return load(f.Extraction__c);
        } catch (AuraHandledException e) {
            throw e;
        } catch (Exception e) {
            throw handled(e);
        }
    }

    @AuraEnabled
    public static Screen dismiss(Id findingId, String note) {
        if (String.isBlank(note)) throw handled(new OrderFormOverrides.OverrideException('Say why it is dismissed.'));
        try {
            Order_Form_Review_Finding__c f = finding(findingId);
            update new Order_Form_Review_Finding__c(Id = f.Id, Status__c = 'Dismissed', Applied__c = false,
                Disposition_Note__c = note.trim().left(2000),
                Decided_By__c = UserInfo.getUserId(), Decided_At__c = System.now());
            OrderFormVerification.refresh(new Set<Id>{ f.Extraction__c });
            return load(f.Extraction__c);
        } catch (Exception e) {
            throw handled(e);
        }
    }

    /** Review the extraction again (after corrections); the result lands in a minute or two. */
    @AuraEnabled
    public static Screen rereview(Id extractionId) {
        try {
            String message = OrderFormReviewJob.enqueue(new List<Id>{ extractionId }, true);
            if (!message.startsWith('Review started')) throw new OrderFormOverrides.OverrideException(message);
            return load(extractionId);
        } catch (Exception e) {
            throw handled(e);
        }
    }

    /** Stop alerting about this discrepancy (it stays listed as Muted). */
    @AuraEnabled
    public static Screen muteAlert(Id alertId, Id extractionId) {
        try {
            update new Order_Form_Alert__c(Id = alertId, Status__c = 'Muted',
                Resolution__c = ('Muted by ' + UserInfo.getName()).left(255));
            OrderFormVerification.refresh(new Set<Id>{ extractionId });
            return load(extractionId);
        } catch (Exception e) {
            throw handled(e);
        }
    }

    // ===================================================================

    private static Order_Form_Review_Finding__c finding(Id findingId) {
        List<Order_Form_Review_Finding__c> fs = [
            SELECT Id, Field__c, Product_Ref__c, Correction_Action__c, Proposed_Value__c, Status__c, Extraction__c
            FROM Order_Form_Review_Finding__c WHERE Id = :findingId
        ];
        if (fs.isEmpty()) throw new OrderFormOverrides.OverrideException('Finding not found.');
        return fs[0];
    }

    @TestVisible
    private static Boolean canApply(Order_Form_Review_Finding__c f) {
        if (String.isBlank(f.Field__c) || String.isNotBlank(f.Product_Ref__c)) return false;
        if (!APPLYING.contains(f.Correction_Action__c)) return false;
        String apiField = apiFieldOf(f.Field__c);
        if (!OrderFormReviewCoverage.PAYLOAD_FIELDS.contains(apiField)) return false;
        Schema.DescribeFieldResult d = OrderFormOverrides.describe(apiField);
        return d != null && d.isUpdateable();
    }

    private static String apiFieldOf(String field) {
        return field.endsWith('__c') ? field : field + '__c';
    }

    private static FindingView view(Order_Form_Review_Finding__c f) {
        FindingView v = new FindingView();
        v.id = f.Id;
        v.name = f.Name;
        v.field = f.Field__c;
        Schema.DescribeFieldResult d = String.isBlank(f.Field__c) ? null : OrderFormOverrides.describe(apiFieldOf(f.Field__c));
        v.fieldLabel = d != null ? d.getLabel() : (String.isNotBlank(f.Product_Ref__c) ? 'Product line ' + f.Product_Ref__c
            : (String.isBlank(f.Field__c) ? 'Document' : f.Field__c));
        v.severity = f.Severity__c;
        v.category = f.Category__c;
        v.origin = f.Origin__c;
        v.action = f.Correction_Action__c;
        v.currentValue = f.Current_Value__c;
        v.proposedValue = f.Proposed_Value__c;
        v.evidence = f.Evidence__c;
        v.explanation = f.Explanation__c;
        v.productRef = f.Product_Ref__c;
        v.status = f.Status__c;
        v.note = f.Disposition_Note__c;
        v.canApply = canApply(f);
        return v;
    }

    private static String str(Object v) {
        return v == null ? null : String.valueOf(v);
    }

    private static AuraHandledException handled(Exception e) {
        String msg = e.getMessage();
        if (e instanceof DmlException) msg = ((DmlException) e).getDmlMessage(0);
        AuraHandledException a = new AuraHandledException(msg);
        a.setMessage(msg);
        return a;
    }
}
