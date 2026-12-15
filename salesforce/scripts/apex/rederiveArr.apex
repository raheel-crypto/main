// =============================================================================
// Re-derive ARR on existing extractions with the current rules - no re-reading
// =============================================================================
// Credit commitments are always ARR, and a multi-year deal's ARR is its terminal
// ARR (the fees in force in its last phase). Extractions made before those rules
// keep the old figure until they are re-read. This applies them from each deal's
// STORED reply instead (no API call, no cost): the current code re-reads the
// reply and only ARR, Incremental ARR, Resulting ARR and Base ARR are compared -
// and, with WRITE, copied back with their derivation notes. A person's accepted
// correction (Human Overrides) still wins. Candidates: current extractions with a
// term over 12 months or a credit commitment (about 190).
//
// ACTION
//   'DRY_RUN' (default) - work out the changes in the background, write nothing.
//   'WRITE'             - the same, and save them.
//   'REPORT'            - print the latest report (run it when Setup > Apex Jobs
//                         shows OrderFormArrRederiveBatch finished).
// Each run saves its report in Files ("ARR re-derivation report ...", a CSV).
//
// Run: sf apex run --target-org rogo --file scripts/apex/rederiveArr.apex
// =============================================================================

String ACTION = 'DRY_RUN';   // <-- 'DRY_RUN', 'WRITE' or 'REPORT'

if (ACTION == 'DRY_RUN' || ACTION == 'WRITE') {
    Id jobId = Database.executeBatch(new OrderFormArrRederiveBatch(ACTION == 'WRITE'), 5);
    System.debug('--- Started (' + (ACTION == 'WRITE' ? 'writing' : 'dry run') + ', job ' + jobId
        + '). A few minutes; then set ACTION = \'REPORT\'.');
    return;
}

List<ContentVersion> reports = [
    SELECT Title, VersionData, CreatedDate FROM ContentVersion
    WHERE Title LIKE 'ARR re-derivation report%' AND IsLatest = true ORDER BY CreatedDate DESC LIMIT 1
];
if (reports.isEmpty()) {
    System.debug('--- No report yet. Run DRY_RUN first.');
    return;
}
List<String> lines = reports[0].VersionData.toString().split('\n');
System.debug('--- ' + reports[0].Title + ' (' + (lines.size() - 3) + ' change line(s); full CSV in Files)');
for (Integer i = 0; i < Math.min(lines.size(), 120); i++) System.debug('   ' + lines[i]);
