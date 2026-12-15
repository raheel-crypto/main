/**
 * The order form jobs that run on a schedule, called by name from
 * OrderFormJobsScheduler (so this class and everything it uses stay deployable
 * while the schedule is on - Salesforce blocks deploying a scheduled class and
 * the classes it references).
 *  - 'hourly': re-check recently changed deals (OrderFormVerificationBatch) and
 *    review the new or out-of-date extractions of the last Sweep_Days__c days
 *    (OrderFormReviewBatch, when the reviewer is on). A job still running is
 *    left to finish.
 *    While the extraction's structured output is on, it also keeps the schema
 *    compiled (OrderFormSchemaWarmJob).
 *  - 'digest': the morning summary alert (OrderFormVerification.dailyDigest).
 */
public with sharing class OrderFormScheduledWork implements Callable {

    public Object call(String action, Map<String, Object> args) {
        if (action == 'hourly') return hourly();
        if (action == 'digest') {
            Order_Form_Alert__c d = OrderFormVerification.dailyDigest();
            return d == null ? null : d.Id;
        }
        throw new IllegalArgumentException('Unknown action: ' + action);
    }

    public static String hourly() {
        List<String> started = new List<String>();
        if (!running('OrderFormVerificationBatch')) {
            Database.executeBatch(new OrderFormVerificationBatch(true), 200);
            started.add('verification');
        }
        if (OrderFormReviewer.isOn() && !running('OrderFormReviewBatch')) {
            Database.executeBatch(new OrderFormReviewBatch(), 1);
            started.add('review sweep');
        }
        if (OrderFormExtractionJob.structuredOn() && !Test.isRunningTest()) {
            System.enqueueJob(new OrderFormSchemaWarmJob());
            started.add('schema warm-up');
        }
        return started.isEmpty() ? 'Nothing started (jobs still running).' : 'Started: ' + String.join(started, ', ') + '.';
    }

    public static Boolean running(String className) {
        return [
            SELECT COUNT() FROM AsyncApexJob
            WHERE ApexClass.Name = :className AND JobType = 'BatchApex'
              AND Status IN ('Holding', 'Queued', 'Preparing', 'Processing')
        ] > 0;
    }
}
