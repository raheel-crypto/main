/**
 * Re-checks current extractions against their Opportunities (OrderFormVerification),
 * 200 at a time. recentOnly (the hourly run): deals whose extraction, Opportunity,
 * review or findings changed in the last two days, and any never checked. Otherwise
 * every current extraction (scripts/apex/scheduleOrderFormJobs.apex, VERIFY_ALL).
 */
public with sharing class OrderFormVerificationBatch implements Database.Batchable<Id>, Database.Stateful {

    private final Boolean recentOnly;
    public Integer checked = 0;

    public OrderFormVerificationBatch(Boolean recentOnly) {
        this.recentOnly = recentOnly == true;
    }

    public Iterable<Id> start(Database.BatchableContext bc) {
        Set<Id> ids = new Set<Id>();
        if (!recentOnly) {
            for (Order_Form_Extraction__c r : [SELECT Id FROM Order_Form_Extraction__c WHERE Is_Current__c = true]) {
                ids.add(r.Id);
            }
            return new List<Id>(ids);
        }
        Datetime since = System.now().addDays(-2);
        for (Order_Form_Extraction__c r : [
            SELECT Id FROM Order_Form_Extraction__c
            WHERE Is_Current__c = true AND (LastModifiedDate >= :since OR Verification_Checked_At__c = null
                OR Opportunity__r.LastModifiedDate >= :since)
        ]) {
            ids.add(r.Id);
        }
        for (Order_Form_Review__c rv : [SELECT Extraction__c FROM Order_Form_Review__c WHERE LastModifiedDate >= :since
                                        AND Extraction__r.Is_Current__c = true]) {
            ids.add(rv.Extraction__c);
        }
        for (Order_Form_Review_Finding__c f : [SELECT Extraction__c FROM Order_Form_Review_Finding__c
                                               WHERE LastModifiedDate >= :since AND Extraction__r.Is_Current__c = true]) {
            ids.add(f.Extraction__c);
        }
        ids.remove(null);
        return new List<Id>(ids);
    }

    public void execute(Database.BatchableContext bc, List<Id> scope) {
        OrderFormVerification.refresh(new Set<Id>(scope));
        checked += scope.size();
    }

    public void finish(Database.BatchableContext bc) {
        System.debug(LoggingLevel.INFO, 'Order form verification: ' + checked + ' extraction(s) checked.');
    }
}
