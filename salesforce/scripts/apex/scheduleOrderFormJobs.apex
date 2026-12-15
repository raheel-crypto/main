// =============================================================================
// Order form verification, reviews and the daily digest: schedule, check, run
// =============================================================================
// Two schedules (OrderFormJobsScheduler -> OrderFormScheduledWork, looked up by
// name so the classes stay deployable while scheduled):
//   'Order form jobs (hourly)'  at :15 every hour - re-checks deals that changed
//       in the last two days against their Opportunities (alerts, Verification
//       Status), and reviews new or out-of-date extractions from the last
//       Sweep_Days days (when the reviewer is on; about $0.28 a review).
//   'Order form daily digest'   at DIGEST_HOUR:DIGEST_MINUTE - one Daily Digest
//       alert (the morning summary sent to Slack).
//
// ACTION
//   'STATUS'      (default) - schedules, verification counts, open alerts. Changes nothing.
//   'SCHEDULE'    - schedule both.
//   'UNSCHEDULE'  - stop both (do this before deploying OrderFormJobsScheduler itself).
//   'VERIFY_ALL'  - check every current extraction now (first run after deploying;
//                   about 6 background batches). Deals closed more than 14 days
//                   ago get Backlog alerts: listed, never sent to Slack.
//   'RUN_HOURLY'  - run the hourly work once now.
//   'DIGEST_NOW'  - make today's digest now.
//
// Run: sf apex run --target-org rogo --file scripts/apex/scheduleOrderFormJobs.apex
// =============================================================================

String ACTION = 'STATUS';     // <-- 'STATUS', 'SCHEDULE', 'UNSCHEDULE', 'VERIFY_ALL', 'RUN_HOURLY' or 'DIGEST_NOW'
Integer DIGEST_HOUR = 7;      // 7:41 am, your Salesforce time zone
Integer DIGEST_MINUTE = 41;

String HOURLY = 'Order form jobs (hourly)';
String DIGEST = 'Order form daily digest';
List<CronTrigger> jobs = [
    SELECT Id, State, NextFireTime, PreviousFireTime, CronExpression, CronJobDetail.Name FROM CronTrigger
    WHERE CronJobDetail.Name IN (:HOURLY, :DIGEST)
];
Map<String, CronTrigger> byName = new Map<String, CronTrigger>();
for (CronTrigger ct : jobs) byName.put(ct.CronJobDetail.Name, ct);

if (ACTION == 'SCHEDULE') {
    if (!byName.containsKey(HOURLY)) {
        System.schedule(HOURLY, '0 15 * * * ?', new OrderFormJobsScheduler('hourly'));
        System.debug('--- Scheduled ' + HOURLY + ' (every hour at :15).');
    } else {
        System.debug('--- ' + HOURLY + ' already scheduled.');
    }
    if (!byName.containsKey(DIGEST)) {
        String cron = '0 ' + DIGEST_MINUTE + ' ' + DIGEST_HOUR + ' * * ?';
        System.schedule(DIGEST, cron, new OrderFormJobsScheduler('digest'));
        System.debug('--- Scheduled ' + DIGEST + ' (' + cron + ').');
    } else {
        System.debug('--- ' + DIGEST + ' already scheduled.');
    }
    return;
}
if (ACTION == 'UNSCHEDULE') {
    for (CronTrigger ct : jobs) System.abortJob(ct.Id);
    System.debug('--- ' + (jobs.isEmpty() ? 'Nothing was scheduled.' : 'Stopped ' + jobs.size() + ' schedule(s).'));
    return;
}
if (ACTION == 'VERIFY_ALL') {
    Id jobId = Database.executeBatch(new OrderFormVerificationBatch(false), 200);
    System.debug('--- Checking every current extraction (job ' + jobId + '). Progress: Setup > Apex Jobs, '
        + 'OrderFormVerificationBatch. Run STATUS when it finishes.');
    return;
}
if (ACTION == 'RUN_HOURLY') {
    System.debug('--- ' + OrderFormScheduledWork.hourly());
    return;
}
if (ACTION == 'DIGEST_NOW') {
    Order_Form_Alert__c d = OrderFormVerification.dailyDigest();
    System.debug('--- Digest ' + d.Id + ':\n' + d.Message__c);
    return;
}

// STATUS
for (String n : new List<String>{ HOURLY, DIGEST }) {
    CronTrigger ct = byName.get(n);
    System.debug('--- ' + n + ': ' + (ct == null ? 'not scheduled.'
        : ct.State + ', ' + ct.CronExpression + ', last ' + ct.PreviousFireTime + ', next ' + ct.NextFireTime + '.'));
}
System.debug('--- Reviewer: ' + (OrderFormReviewer.isOn() ? 'on' : 'off') + '.');
for (AggregateResult ar : [SELECT Verification_Status__c s, COUNT(Id) n FROM Order_Form_Extraction__c
                           WHERE Is_Current__c = true GROUP BY Verification_Status__c]) {
    System.debug('   ' + ar.get('n') + ' current extraction(s): ' + (ar.get('s') == null ? 'not checked yet' : ar.get('s')));
}
for (AggregateResult ar : [SELECT Status__c s, Kind__c k, COUNT(Id) n FROM Order_Form_Alert__c
                           WHERE Kind__c != 'Daily Digest' GROUP BY Status__c, Kind__c ORDER BY Status__c, Kind__c]) {
    System.debug('   Alerts ' + ar.get('s') + ': ' + ar.get('n') + ' ' + ar.get('k'));
}
for (Order_Form_Alert__c a : [SELECT Name, Kind__c, Message__c FROM Order_Form_Alert__c
                              WHERE Status__c IN ('New', 'Sent', 'Failed') AND Kind__c != 'Daily Digest'
                              ORDER BY CreatedDate DESC LIMIT 10]) {
    System.debug('   ' + a.Name + ' ' + a.Kind__c + ': ' + a.Message__c.left(220));
}
