// Before: re-applies human overrides (values a person set by accepting a review
// finding - OrderFormOverrides), so a re-read never undoes a correction.
// After: keeps each extraction's Order_Form_Line__c records in step with its
// Line_Items__c (OrderFormLines.sync) - whichever path wrote the extraction -
// marks a review stale when the values it reviewed change
// (OrderFormReviewStaleness), and re-checks the deal against its Opportunity
// (OrderFormVerification: reconciliation, alerts, verification status).
trigger OrderFormExtractionTrigger on Order_Form_Extraction__c (before insert, before update, after insert, after update) {
    if (Trigger.isBefore) {
        OrderFormOverrides.beforeSave(Trigger.new, Trigger.isUpdate ? Trigger.oldMap : null);
        return;
    }
    OrderFormLines.sync(Trigger.new, Trigger.isUpdate ? Trigger.oldMap : null);
    if (Trigger.isUpdate) OrderFormReviewStaleness.afterUpdate(Trigger.new, Trigger.oldMap);
    OrderFormVerification.afterSave(Trigger.new, Trigger.isUpdate ? Trigger.oldMap : null);
}
