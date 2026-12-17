// =============================================================================
// Clear the credit rates the extractor worked out for papers where one fee buys
// the seats and the credits that come with them - no re-reading
// =============================================================================
// The rule (17 Dec 2026): the credit rate is left blank when the paper prices no
// credits on their own. Montgomery Street's paper is $200,475 a year for 27 users
// and 7,000,000 credits; $200,475 / 7,000,000 = $0.0286 a credit is a price nobody
// agreed (its overage is $0.02). New extractions follow the rule once deployed.
// This applies it to the ones already saved, from each deal's STORED reply (no
// API call, no cost), and to the Contracts that rolled those rates up.
//
// Cleared:   a rate the extractor worked out, where the current rules leave it
//            blank because the fee buys seats and credits together.
// Kept:      a rate the paper states; one a credit commitment prices; one worked
//            out on a paper with no seats priced with its credits (a credit
//            top-up, or a licence with no seat count); one a person set by
//            accepting a review finding (Human Overrides).
// Contracts: each cleared row's Contract has its blended rate recomputed from
//            the papers that still price credits - blank where none does. A
//            Contract whose rate is not the roll-up of its papers is kept and
//            listed for a hand check.
//
// ACTION
//   'DRY_RUN' (default) - work out the changes in the background, write nothing.
//   'WRITE'             - the same, and save them. Review a DRY_RUN report first.
//   'REPORT'            - print the latest report (run it when Setup > Apex Jobs
//                         shows OrderFormCreditRateBackfillBatch finished).
// Each run saves its report in Files ("Credit rate clean-up report ...", a CSV).
// The summary prints first. Then, in order: anything NOT SAVED, Contracts kept
// for a hand check, extractions kept, Contracts changed, extractions cleared.
//
// Run: sf apex run --target-org rogo --file scripts/apex/clearBundledCreditRates.apex
// =============================================================================

String ACTION = 'DRY_RUN';   // <-- 'DRY_RUN', 'WRITE' or 'REPORT'

if (ACTION == 'DRY_RUN' || ACTION == 'WRITE') {
    Id jobId = Database.executeBatch(new OrderFormCreditRateBackfillBatch(ACTION == 'WRITE'), 5);
    System.debug('--- Started (' + (ACTION == 'WRITE' ? 'writing' : 'dry run') + ', job ' + jobId
        + '). About ten minutes; then set ACTION = \'REPORT\'.');
    return;
}

List<ContentVersion> reports = [
    SELECT Title, VersionData, CreatedDate FROM ContentVersion
    WHERE Title LIKE 'Credit rate clean-up report%' AND IsLatest = true ORDER BY CreatedDate DESC LIMIT 1
];
if (reports.isEmpty()) {
    System.debug('--- No report yet. Run DRY_RUN first.');
    return;
}
List<String> lines = reports[0].VersionData.toString().split('\n');
System.debug('--- ' + reports[0].Title + ' (full CSV in Files)');
// The summary is the report's last line.
System.debug('   ' + lines[lines.size() - 1]);
Integer shown = Math.min(lines.size() - 2, 900);
for (Integer i = 0; i < shown; i++) System.debug('   ' + lines[i]);
if (lines.size() - 2 > shown) System.debug('   ... ' + (lines.size() - 2 - shown) + ' more line(s) in the CSV.');
