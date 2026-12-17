/**
 * Dates the Order Form Line records written before lines carried a start and an
 * end date. scripts/apex/dateOrderFormLines.apex runs it.
 *
 * Works from what is already stored - each extraction's lines and its contract
 * dates (OrderFormLines.redate): a line whose wording names a contract year
 * gets that year, every other recurring or unpriced line the contract term. No
 * re-reading, no API call, and nothing on the extraction itself changes. Safe
 * to run again: a line whose dates are already right is left alone.
 *
 * A ramp inside a contract year (users who start in April) is only on the
 * paper: those deals need their lines re-read
 * (scripts/apex/rereadOrderFormLines.apex).
 */
public with sharing class OrderFormLineDatesBatch implements Database.Batchable<SObject>, Database.Stateful {

    private Integer extractions = 0;
    private Integer changed = 0;

    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator(
            'SELECT Id FROM Order_Form_Extraction__c WHERE Id IN (SELECT Extraction__c FROM Order_Form_Line__c)');
    }

    public void execute(Database.BatchableContext bc, List<Order_Form_Extraction__c> scope) {
        extractions += scope.size();
        changed += OrderFormLines.redate(new Map<Id, Order_Form_Extraction__c>(scope).keySet());
    }

    public void finish(Database.BatchableContext bc) {
        System.debug(LoggingLevel.INFO, 'OrderFormLineDatesBatch finished. Extractions: ' + extractions
            + '; line records dated: ' + changed);
    }
}
