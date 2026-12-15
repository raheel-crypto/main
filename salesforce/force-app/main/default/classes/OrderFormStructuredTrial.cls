/**
 * Side-by-side trial of structured outputs on real deals, before turning on
 * Extraction_Structured_Output__c: each deal is read twice - free JSON and the
 * enforced format - one read per job (the 120-second callout limit), and both
 * reads are saved as NON-current versions of the deal (nothing current, no
 * contract, no review changes) with Model__c "<model> [trial: free JSON]" /
 * "[trial: structured]". scripts/apex/trialStructuredOutputs.apex starts it,
 * compares the pairs and deletes the trial rows.
 */
public with sharing class OrderFormStructuredTrial implements Queueable, Database.AllowsCallouts {

    public static final String TAG_FREE = '[trial: free JSON]';
    public static final String TAG_STRUCTURED = '[trial: structured]';

    private final List<Id> oppIds;
    private final Integer index;   // read number: deal = index / 2, mode = index mod 2 (0 free, 1 structured)

    public OrderFormStructuredTrial(List<Id> oppIds) {
        this(oppIds, 0);
    }

    private OrderFormStructuredTrial(List<Id> oppIds, Integer index) {
        this.oppIds = oppIds;
        this.index = index;
    }

    public void execute(QueueableContext ctx) {
        if (oppIds == null || index >= oppIds.size() * 2) return;
        Id oppId = oppIds[index / 2];
        Boolean structured = Math.mod(index, 2) == 1;
        try {
            List<Id> docs = docsOf(oppId);
            if (!docs.isEmpty()) {
                Order_Form_Extraction__c row;
                OrderFormExtractionJob.structuredOverride = structured;
                try {
                    row = OrderFormExtractionJob.buildExtraction(oppId, docs);
                } finally {
                    OrderFormExtractionJob.structuredOverride = null;
                }
                row.Is_Current__c = false;
                row.Model__c = (OrderFormExtractionJob.modelName() + ' ' + (structured ? TAG_STRUCTURED : TAG_FREE)).left(80);
                insert row;
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Structured trial read failed for ' + oppId + ': ' + e.getMessage());
        }
        if (index + 1 < oppIds.size() * 2 && !Test.isRunningTest()) {
            System.enqueueJob(new OrderFormStructuredTrial(oppIds, index + 1));
        }
    }

    /** The deal's files, found the same way as a rerun (OrderFormExtractor.findAllDocuments). */
    public static List<Id> docsOf(Id oppId) {
        List<Id> docs = OrderFormExtractor.findAllDocuments(new Set<Id>{ oppId }).get(oppId);
        return docs == null ? new List<Id>() : docs;
    }
}
