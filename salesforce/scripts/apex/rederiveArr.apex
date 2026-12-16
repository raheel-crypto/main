// =============================================================================
// Re-derive the money fields of existing extractions with the current rules -
// no re-reading
// =============================================================================
// The rules: credit commitments are always ARR; a multi-year deal's ARR is its
// terminal ARR (the run rate of its last phase); a hosting fee the stated fees
// include is filled in; an Upsell on an order form of its own, with no prior
// position, counts in full as its increase (not one sold with a renewal - the
// renewal + upsell split sets that); a paper that restates its contract states
// the contract's seats, not seats added on top.
// Extractions made before those rules keep the old figures until they are
// re-read. This applies the rules from each deal's STORED reply instead (no API
// call, no cost) and, with WRITE, copies the changes back with their notes.
//
// It changes only what the rules change - not what the org has done since:
//   - the prior ARR is the one each extraction was saved against, and so is the
//     seat count of a prior paper;
//   - increments set by the renewal + upsell split are left to the split. It runs
//     again for the changed deals at the end, and each increment it moves is
//     listed as "Incremental_ARR (renewal + upsell split)" - planned on a
//     DRY_RUN, saved on a WRITE;
//   - a deal saved with no prior ARR, for which one is findable today, is listed
//     "re-extract to apply" and not written;
//   - a saved number, money or seats, is never blanked;
//   - a person's accepted correction (Human Overrides) still wins.
// Candidates: current extractions with a term over 12 months, a credit
// commitment, or an Upsell on an order form of its own.
//
// ACTION
//   'DRY_RUN' (default) - work out the changes in the background, write nothing.
//   'WRITE'             - the same, and save them. Review a DRY_RUN report first.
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
for (Integer i = 0; i < Math.min(lines.size(), 300); i++) System.debug('   ' + lines[i]);
// The summary is the report's last line: shown even when the list above was cut.
if (lines.size() > 300) System.debug('   ... ' + (lines.size() - 300) + ' more line(s) in the CSV. ' + lines[lines.size() - 1]);
