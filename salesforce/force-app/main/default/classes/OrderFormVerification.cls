/**
 * Verification of order form extractions: what the paper says against what
 * Salesforce says, and whether a person can rely on the extraction.
 *
 * Reconciliation compares the deal's current extraction with its Opportunity:
 *  - ARR: the paper's ARR (on an upsell, downsell or restructure, its incremental
 *    ARR) against the Opportunity's ARR and, when QuoteBot wrote Deal Products,
 *    their ARR (Deal Products Incremental ARR on an amendment);
 *  - TCV against the Opportunity's TCV; seats (on an amendment, seats added)
 *    against the Opportunity's seats; contract dates (noted, never alerted);
 *  - the paper's own product lines against its ARR (Lines_Mismatch__c).
 * Each difference on a Closed Won deal is an Order_Form_Alert__c, one per distinct
 * discrepancy (Key__c), resolved automatically when the values agree again. A
 * Closed Won deal whose paper could not be read is an alert too. The Merlin
 * integration sends New alerts to Slack. Deals closed more than BACKLOG_DAYS
 * before the check get Backlog alerts: listed, never sent.
 *
 * Verification_Status__c: Verified (the paper agrees with the Opportunity and the
 * current review is clear or its high findings were decided), Needs Review (an
 * open alert, an open high finding, an incomplete review), Unverified (not read,
 * or not reviewed yet / review out of date). Downstream users should rely on the
 * money fields of Verified extractions.
 *
 * Runs after an extraction is saved (trigger), after a review is saved, after a
 * finding is decided, and hourly over recently changed deals
 * (OrderFormVerificationBatch). Never fails the save that triggered it.
 */
public with sharing class OrderFormVerification {

    public static final Set<String> AMEND_TYPES = new Set<String>{ 'Upsell', 'Downsell', 'Contract Restructure' };
    private static final Set<String> READ_OK = new Set<String>{ 'Success', 'Incomplete' };
    private static final Set<String> READ_FAILED = new Set<String>{ 'API Failed', 'Parse Failed', 'No Document' };
    public static final Set<String> OPEN_ALERT = new Set<String>{ 'New', 'Sent', 'Failed', 'Backlog' };
    @TestVisible private static final Integer BACKLOG_DAYS = 14;
    // Fields whose change on a current extraction calls for a fresh check.
    private static final List<String> WATCHED = new List<String>{
        'Is_Current__c', 'Extraction_Status__c', 'Type__c', 'Annual_Recurring_Revenue__c', 'Incremental_ARR__c',
        'Total_Contract_Value__c', 'Seat_Licenses__c', 'Seats_Added__c', 'Contract_Start_Date__c',
        'Contract_End_Date__c', 'Lines_Mismatch__c', 'Lines_Recurring_Annual__c'
    };

    @TestVisible private static Boolean running = false;
    // Tests set this to see failures instead of having them logged.
    @TestVisible private static Boolean strict = false;

    public class Discrepancy {
        public String kind;
        public String severity;
        public String field;
        public String paper;
        public String salesforce;
        public String comparedWith;
        public Decimal difference;
        public String message;
    }

    // ===================================================================
    // Entry points

    /** Extraction trigger (after insert / update): check deals whose current extraction changed. */
    public static void afterSave(List<Order_Form_Extraction__c> rows, Map<Id, Order_Form_Extraction__c> oldMap) {
        if (running || rows == null) return;
        Set<Id> ids = new Set<Id>();
        for (Order_Form_Extraction__c r : rows) {
            if (r.Is_Current__c != true) continue;
            Order_Form_Extraction__c old = oldMap == null ? null : oldMap.get(r.Id);
            if (old == null) {
                ids.add(r.Id);
                continue;
            }
            for (String f : WATCHED) {
                if (r.get(f) != old.get(f)) {
                    ids.add(r.Id);
                    break;
                }
            }
        }
        if (!ids.isEmpty()) refresh(ids);
    }

    /** Re-check these extractions (non-current ones are ignored). Never throws, except in strict tests. */
    public static void refresh(Set<Id> extractionIds) {
        if (extractionIds == null || extractionIds.isEmpty()) return;
        // A limit can't be caught: leave a transaction that is close to one alone
        // (the hourly OrderFormVerificationBatch picks the deal up).
        if (Limits.getLimitQueries() - Limits.getQueries() < 15
                || Limits.getLimitDmlStatements() - Limits.getDmlStatements() < 5) {
            System.debug(LoggingLevel.WARN, 'Order form verification skipped (near a governor limit): ' + extractionIds);
            return;
        }
        Boolean was = running;
        running = true;
        try {
            check(extractionIds);
        } catch (Exception e) {
            if (strict) throw e;
            System.debug(LoggingLevel.ERROR, 'Order form verification failed: ' + e.getMessage() + '\n'
                + e.getStackTraceString());
        } finally {
            running = was;
        }
    }

    // ===================================================================
    // The check

    private static void check(Set<Id> extractionIds) {
        List<Order_Form_Extraction__c> rows = [
            SELECT Id, Name, Opportunity__c, Is_Current__c, Extraction_Status__c, Type__c, Error_Message__c,
                   Verification_Status__c, Verification_Notes__c, Reconciliation_Status__c, Reconciliation_Notes__c,
                   Verification_Checked_At__c,
                   Annual_Recurring_Revenue__c, Incremental_ARR__c, Total_Contract_Value__c,
                   Seat_Licenses__c, Seats_Added__c, Contract_Start_Date__c, Contract_End_Date__c,
                   Lines_Mismatch__c, Lines_Recurring_Annual__c,
                   Opportunity__r.Name, Opportunity__r.AccountId, Opportunity__r.Account.Name, Opportunity__r.Type,
                   Opportunity__r.IsWon, Opportunity__r.CloseDate,
                   Opportunity__r.Annual_Recurring_Revenue__c, Opportunity__r.Total_Contract_Value__c,
                   Opportunity__r.Seat_Licenses__c, Opportunity__r.Contract_Start_Date__c,
                   Opportunity__r.Contract_End_Date__c, Opportunity__r.Deal_Products_ARR__c,
                   Opportunity__r.Deal_Products_Incremental_ARR__c
            FROM Order_Form_Extraction__c
            WHERE Id IN :extractionIds AND Is_Current__c = true AND Opportunity__c != null
        ];
        if (rows.isEmpty()) return;
        Set<Id> ids = new Map<Id, Order_Form_Extraction__c>(rows).keySet();
        Set<Id> oppIds = new Set<Id>();
        for (Order_Form_Extraction__c r : rows) oppIds.add(r.Opportunity__c);

        Boolean reviewerOn = OrderFormReviewer.isOn();
        Map<Id, Order_Form_Review__c> reviewByExtraction = new Map<Id, Order_Form_Review__c>();
        for (Order_Form_Review__c rv : [
            SELECT Extraction__c, Status__c, Is_Stale__c FROM Order_Form_Review__c
            WHERE Extraction__c IN :ids AND Is_Current__c = true ORDER BY CreatedDate DESC
        ]) {
            if (!reviewByExtraction.containsKey(rv.Extraction__c)) reviewByExtraction.put(rv.Extraction__c, rv);
        }
        Map<Id, Integer> openHigh = new Map<Id, Integer>();
        for (AggregateResult ar : [
            SELECT Extraction__c ext, COUNT(Id) n FROM Order_Form_Review_Finding__c
            WHERE Extraction__c IN :ids AND Status__c = 'Open' AND Severity__c = 'High'
              AND Review__r.Is_Current__c = true
            GROUP BY Extraction__c
        ]) {
            openHigh.put((Id) ar.get('ext'), (Integer) ar.get('n'));
        }

        // Every alert already recorded for these deals (any status), by key.
        Map<String, Order_Form_Alert__c> existing = new Map<String, Order_Form_Alert__c>();
        for (Order_Form_Alert__c a : [
            SELECT Id, Key__c, Status__c, Opportunity__c, Severity__c FROM Order_Form_Alert__c
            WHERE Opportunity__c IN :oppIds AND Kind__c != 'Daily Digest'
        ]) {
            existing.put(a.Key__c, a);
        }

        String base = URL.getOrgDomainUrl().toExternalForm() + '/';
        List<Order_Form_Alert__c> upserts = new List<Order_Form_Alert__c>();
        Set<String> liveKeys = new Set<String>();
        List<Order_Form_Extraction__c> updates = new List<Order_Form_Extraction__c>();
        Date backlogBefore = Date.today().addDays(-BACKLOG_DAYS);

        for (Order_Form_Extraction__c r : rows) {
            Opportunity o = r.Opportunity__r;
            List<String> recon = new List<String>();
            List<Discrepancy> found = new List<Discrepancy>();
            Boolean readOk = READ_OK.contains(r.Extraction_Status__c);
            if (readOk) {
                found = compare(r, recon);
            } else if (READ_FAILED.contains(r.Extraction_Status__c)) {
                found.add(failedRead(r));
            }

            Boolean won = o != null && o.IsWon == true;
            if (won) {
                Boolean backlog = o.CloseDate != null && o.CloseDate < backlogBefore;
                for (Discrepancy dsc : found) {
                    Order_Form_Alert__c a = toAlert(r, dsc, base);
                    liveKeys.add(a.Key__c);
                    Order_Form_Alert__c prior = existing.get(a.Key__c);
                    if (prior == null) {
                        a.Status__c = backlog ? 'Backlog' : 'New';
                        upserts.add(a);
                    } else if (prior.Status__c == 'Resolved') {
                        // The values disagree again: alert again.
                        a.Status__c = backlog ? 'Backlog' : 'New';
                        a.Resolved_At__c = null;
                        a.Resolution__c = null;
                        upserts.add(a);
                    } else {
                        // Still open (or muted): keep its status, refresh what it points at.
                        upserts.add(a);
                    }
                }
            }

            // Verification.
            List<String> why = new List<String>();
            String status;
            if (!readOk) {
                status = 'Unverified';
                why.add('The paper was not read (' + r.Extraction_Status__c + ').');
            } else {
                Boolean needs = false;
                String unverified = null;
                for (Discrepancy dsc : found) {
                    why.add(dsc.message);
                    needs = true;
                }
                if (reviewerOn) {
                    Order_Form_Review__c rv = reviewByExtraction.get(r.Id);
                    Integer high = openHigh.containsKey(r.Id) ? openHigh.get(r.Id) : 0;
                    if (rv == null) {
                        unverified = 'Not reviewed yet.';
                    } else if (rv.Is_Stale__c == true) {
                        unverified = 'The review is out of date (the values changed since): review it again.';
                    } else if (rv.Status__c == 'Failed') {
                        unverified = 'The review failed: review it again.';
                    } else if (rv.Status__c == 'Incomplete') {
                        needs = true;
                        why.add('The review is incomplete (a required field or source was not covered).');
                    }
                    if (rv != null && high > 0) {
                        needs = true;
                        why.add(high + ' open high-severity review finding(s) to accept or dismiss.');
                    }
                }
                if (needs) {
                    status = 'Needs Review';
                } else if (unverified != null) {
                    status = 'Unverified';
                    why.add(unverified);
                } else {
                    status = 'Verified';
                    why.add(reviewerOn ? 'The paper agrees with the Opportunity and the review is clear.'
                        : 'The paper agrees with the Opportunity (the reviewer is off).');
                }
                if (!won && !found.isEmpty()) why.add('(Not alerted: the deal is not Closed Won.)');
            }
            String reconStatus = !readOk ? 'Not Compared'
                : (hasDifference(found) ? 'Differs' : (recon.isEmpty() ? 'Not Compared' : 'Matches'));
            String whyText = String.join(why, '\n').left(32768);
            String reconText = recon.isEmpty() ? null : String.join(recon, '\n').left(32768);
            // Saved only when something changed: a check that finds the same never touches the
            // extraction (the hourly run picks deals by LastModifiedDate, so it would loop).
            if (r.Verification_Checked_At__c == null || r.Verification_Status__c != status
                    || r.Verification_Notes__c != whyText || r.Reconciliation_Status__c != reconStatus
                    || r.Reconciliation_Notes__c != reconText) {
                updates.add(new Order_Form_Extraction__c(
                    Id = r.Id,
                    Verification_Status__c = status,
                    Verification_Notes__c = whyText,
                    Reconciliation_Status__c = reconStatus,
                    Reconciliation_Notes__c = reconText,
                    Verification_Checked_At__c = System.now()
                ));
            }
        }

        // Open alerts for these deals that no longer apply: resolved.
        for (Order_Form_Alert__c a : existing.values()) {
            if (liveKeys.contains(a.Key__c) || !OPEN_ALERT.contains(a.Status__c)) continue;
            upserts.add(new Order_Form_Alert__c(Key__c = a.Key__c, Status__c = 'Resolved',
                Resolved_At__c = System.now(), Resolution__c = 'The values agree now (or the deal was re-read).'));
        }
        if (!upserts.isEmpty()) Database.upsert(upserts, Order_Form_Alert__c.Key__c, false);
        if (!updates.isEmpty()) Database.update(updates, false);
    }

    private static Boolean hasDifference(List<Discrepancy> found) {
        for (Discrepancy d : found) if (d.kind != 'Extraction Failed') return true;
        return false;
    }

    /**
     * The paper against the Opportunity (row.Opportunity__r). Adds one line per
     * comparison to notes and returns the differences. No queries, no DML.
     */
    @TestVisible
    private static List<Discrepancy> compare(Order_Form_Extraction__c r, List<String> notes) {
        List<Discrepancy> out = new List<Discrepancy>();
        Opportunity o = r.Opportunity__r;
        if (o == null) return out;
        String type = o.Type != null ? o.Type : r.Type__c;
        Boolean amend = AMEND_TYPES.contains(type);
        String deal = dealLabel(r);

        if (type != 'Pilot') {
            String arrField = amend ? 'Incremental_ARR__c' : 'Annual_Recurring_Revenue__c';
            String arrLabel = amend ? 'incremental ARR' : 'ARR';
            Decimal paperArr = amend ? r.Incremental_ARR__c : r.Annual_Recurring_Revenue__c;
            money(out, notes, deal, 'ARR Mismatch', arrField, arrLabel, paperArr,
                o.Annual_Recurring_Revenue__c, 'Opportunity ARR', 0.005, 1);
            Decimal products = amend ? o.Deal_Products_Incremental_ARR__c : o.Deal_Products_ARR__c;
            if (products != null && products != 0) {
                money(out, notes, deal, 'ARR Mismatch', arrField, arrLabel, paperArr, products,
                    amend ? 'Deal Products incremental ARR' : 'Deal Products ARR', 0.005, 1);
            }
        }
        money(out, notes, deal, 'TCV Mismatch', 'Total_Contract_Value__c', 'TCV', r.Total_Contract_Value__c,
            o.Total_Contract_Value__c, 'Opportunity TCV', 0.005, 2);

        Decimal paperSeats = amend ? r.Seats_Added__c : r.Seat_Licenses__c;
        Decimal sfSeats = o.Seat_Licenses__c;
        // An upsell is booked with the seats it adds or, on a paper that restates the
        // contract (William Blair: 900 users, none added), with the paper's seat count.
        Boolean bookedAsTotal = amend && sfSeats != null && sfSeats != 0 && paperSeats != sfSeats
            && r.Seat_Licenses__c == sfSeats;
        if (sfSeats != null && sfSeats != 0) {
            if (bookedAsTotal) {
                notes.add('Seats: ' + sfSeats + ' on the paper and the Opportunity (the paper\'s seat count'
                    + (paperSeats == null ? '' : '; ' + paperSeats + ' added') + ') - match.');
            } else if (paperSeats == null) {
                notes.add('Seats: the Opportunity has ' + sfSeats + '; the paper states none' + (amend ? ' added' : '') + '.');
            } else if (paperSeats != sfSeats) {
                Discrepancy dsc = new Discrepancy();
                dsc.kind = 'Seats Mismatch';
                dsc.severity = 'Medium';
                dsc.field = amend ? 'Seats_Added__c' : 'Seat_Licenses__c';
                dsc.paper = String.valueOf(paperSeats);
                dsc.salesforce = String.valueOf(sfSeats);
                dsc.comparedWith = 'Opportunity seats';
                dsc.difference = paperSeats - sfSeats;
                dsc.message = deal + ': the order form has ' + paperSeats + (amend ? ' seats added' : ' seats')
                    + '; the Opportunity has ' + sfSeats + '.';
                out.add(dsc);
                notes.add('Seats' + (amend ? ' added' : '') + ': paper ' + paperSeats + ', Opportunity ' + sfSeats
                    + ' - differ.');
            } else {
                notes.add('Seats' + (amend ? ' added' : '') + ': ' + paperSeats + ' - match.');
            }
        }
        dates(notes, 'Start date', r.Contract_Start_Date__c, o.Contract_Start_Date__c);
        dates(notes, 'End date', r.Contract_End_Date__c, o.Contract_End_Date__c);
        // Oppenheimer: read as New Business, and the Opportunity became an Upsell eight
        // minutes later. The extraction's figures were worked out under the old Type.
        if (o.Type != null && r.Type__c != null && r.Type__c != o.Type && r.Type__c != 'Pilot' && o.Type != 'Pilot') {
            notes.add('Type: the extraction was worked out as ' + r.Type__c + '; the Opportunity is now ' + o.Type
                + ' - re-extract so its ARR fields follow.');
        }

        if (r.Lines_Mismatch__c == true) {
            Discrepancy dsc = new Discrepancy();
            dsc.kind = 'Lines Mismatch';
            dsc.severity = 'Medium';
            dsc.field = 'Lines_Recurring_Annual__c';
            dsc.paper = fmt(r.Lines_Recurring_Annual__c);
            Decimal against = amend ? r.Incremental_ARR__c : r.Annual_Recurring_Revenue__c;
            dsc.salesforce = fmt(against);
            dsc.comparedWith = 'the extraction\'s own ' + (amend ? 'incremental ARR' : 'ARR');
            dsc.message = deal + ': the order form\'s product lines add up to ' + fmt(r.Lines_Recurring_Annual__c)
                + ' a year, which does not match the extracted ' + (amend ? 'incremental ARR' : 'ARR') + ' of '
                + fmt(against) + ' - a line or the total was misread.';
            out.add(dsc);
            notes.add('Product lines: ' + fmt(r.Lines_Recurring_Annual__c) + ' a year against ' + fmt(against) + ' - differ.');
        }
        return out;
    }

    private static void money(List<Discrepancy> out, List<String> notes, String deal, String kind, String field,
                              String label, Decimal paper, Decimal sf, String sfLabel, Decimal share, Decimal floor) {
        if (sf == null) return;
        if (paper == null) {
            if (sf == 0) return;
            Discrepancy dsc = new Discrepancy();
            dsc.kind = kind;
            dsc.severity = kind == 'ARR Mismatch' ? 'High' : 'Medium';
            dsc.field = field;
            dsc.paper = 'none';
            dsc.salesforce = fmt(sf);
            dsc.comparedWith = sfLabel;
            dsc.message = deal + ': the order form gives no ' + label + '; the ' + sfLabel + ' is ' + fmt(sf) + '.';
            out.add(dsc);
            notes.add(capital(label) + ': paper none, ' + sfLabel + ' ' + fmt(sf) + ' - differ.');
            return;
        }
        Decimal diff = paper - sf;
        if (diff.abs() <= Math.max(floor, sf.abs() * share)) {
            notes.add(capital(label) + ': paper ' + fmt(paper) + ', ' + sfLabel + ' ' + fmt(sf) + ' - match.');
            return;
        }
        Discrepancy dsc = new Discrepancy();
        dsc.kind = kind;
        dsc.severity = kind == 'ARR Mismatch' && diff.abs() >= 1000 ? 'High' : 'Medium';
        dsc.field = field;
        dsc.paper = fmt(paper);
        dsc.salesforce = fmt(sf);
        dsc.comparedWith = sfLabel;
        dsc.difference = diff;
        dsc.message = deal + ': the order form\'s ' + label + ' is ' + fmt(paper) + '; the ' + sfLabel + ' is '
            + fmt(sf) + ' (' + (diff > 0 ? '+' : '') + fmt(diff) + ').';
        out.add(dsc);
        notes.add(capital(label) + ': paper ' + fmt(paper) + ', ' + sfLabel + ' ' + fmt(sf) + ' - differ by '
            + (diff > 0 ? '+' : '') + fmt(diff) + '.');
    }

    private static void dates(List<String> notes, String label, Date paper, Date sf) {
        if (paper == null || sf == null) return;
        Integer days = sf.daysBetween(paper);
        notes.add(label + ': paper ' + String.valueOf(paper) + ', Opportunity ' + String.valueOf(sf)
            + (days == 0 ? ' - match.' : ' - differ by ' + days + ' day(s) (noted, not alerted).'));
    }

    private static Discrepancy failedRead(Order_Form_Extraction__c r) {
        Discrepancy dsc = new Discrepancy();
        dsc.kind = 'Extraction Failed';
        dsc.severity = 'High';
        dsc.field = 'Extraction_Status__c';
        dsc.paper = r.Extraction_Status__c;
        dsc.comparedWith = 'the order form';
        String err = r.Error_Message__c == null ? '' : r.Error_Message__c.split('\n')[0].left(300);
        dsc.message = dealLabel(r) + ': the order form could not be read (' + r.Extraction_Status__c + ')'
            + (String.isBlank(err) ? '.' : ': ' + err)
            + ' Re-run it from the Opportunity (Rerun Order Form Extraction).';
        return dsc;
    }

    private static Order_Form_Alert__c toAlert(Order_Form_Extraction__c r, Discrepancy dsc, String base) {
        String keySource = r.Opportunity__c + '|' + dsc.kind + '|' + dsc.field + '|' + dsc.comparedWith + '|'
            + dsc.paper + '|' + dsc.salesforce;
        return new Order_Form_Alert__c(
            Key__c = EncodingUtil.convertToHex(Crypto.generateDigest('SHA-256', Blob.valueOf(keySource))),
            Extraction__c = r.Id,
            Opportunity__c = r.Opportunity__c,
            Account__c = r.Opportunity__r == null ? null : r.Opportunity__r.AccountId,
            Kind__c = dsc.kind,
            Severity__c = dsc.severity,
            Field__c = dsc.field,
            Paper_Value__c = dsc.paper == null ? null : dsc.paper.left(255),
            Salesforce_Value__c = dsc.salesforce == null ? null : dsc.salesforce.left(255),
            Compared_With__c = dsc.comparedWith == null ? null : dsc.comparedWith.left(80),
            Difference__c = dsc.difference,
            Message__c = (dsc.message + ' ' + r.Name + '.').left(32768),
            Record_Link__c = base + r.Id
        );
    }

    private static String dealLabel(Order_Form_Extraction__c r) {
        Opportunity o = r.Opportunity__r;
        if (o == null) return r.Name;
        String account = o.Account != null && o.Account.Name != null ? o.Account.Name : null;
        return o.Name + (account == null ? '' : ' (' + account + (o.Type == null ? '' : ', ' + o.Type) + ')');
    }

    private static String capital(String s) {
        return String.isBlank(s) ? s : s.substring(0, 1).toUpperCase() + s.substring(1);
    }

    /** $1,138,831.58 / $973,450 / -$1,782 */
    @TestVisible
    private static String fmt(Decimal v) {
        if (v == null) return 'none';
        Decimal r = v.setScale(2, RoundingMode.HALF_UP);
        Decimal a = r.abs();
        String digits = String.valueOf(a.setScale(0, RoundingMode.DOWN));
        String grouped = '';
        Integer n = digits.length();
        for (Integer i = 0; i < n; i++) {
            if (i > 0 && Math.mod(n - i, 3) == 0) grouped += ',';
            grouped += digits.substring(i, i + 1);
        }
        Decimal cents = a - a.setScale(0, RoundingMode.DOWN);
        String centText = cents == 0 ? '' : '.' + String.valueOf((cents * 100).setScale(0, RoundingMode.HALF_UP)).leftPad(2, '0');
        return (r < 0 ? '-' : '') + '$' + grouped + centText;
    }

    // ===================================================================
    // Daily digest

    /** The morning summary, one alert a day (Kind Daily Digest). Returns it, or the one already made today. */
    public static Order_Form_Alert__c dailyDigest() {
        String key = 'digest:' + String.valueOf(Date.today());
        List<Order_Form_Alert__c> made = [SELECT Id, Message__c FROM Order_Form_Alert__c WHERE Key__c = :key LIMIT 1];
        if (!made.isEmpty()) return made[0];
        Datetime since = System.now().addHours(-24);

        List<String> lines = new List<String>{ 'Order form extractions - daily summary' };
        Integer newReads = [SELECT COUNT() FROM Order_Form_Extraction__c WHERE CreatedDate >= :since];
        Integer failed = [SELECT COUNT() FROM Order_Form_Extraction__c WHERE CreatedDate >= :since
                          AND Extraction_Status__c IN :READ_FAILED];
        lines.add('Last 24 hours: ' + newReads + ' extraction(s) read, ' + failed + ' failed.');

        Map<String, Integer> byStatus = new Map<String, Integer>();
        for (AggregateResult ar : [
            SELECT Verification_Status__c s, COUNT(Id) n FROM Order_Form_Extraction__c
            WHERE Is_Current__c = true GROUP BY Verification_Status__c
        ]) {
            byStatus.put(ar.get('s') == null ? 'Not checked yet' : (String) ar.get('s'), (Integer) ar.get('n'));
        }
        List<String> parts = new List<String>();
        for (String s : new List<String>{ 'Verified', 'Needs Review', 'Unverified', 'Not checked yet' }) {
            if (byStatus.containsKey(s)) parts.add(byStatus.get(s) + ' ' + s);
        }
        lines.add('Current extractions: ' + (parts.isEmpty() ? 'none' : String.join(parts, ', ')) + '.');

        List<String> alertParts = new List<String>();
        for (AggregateResult ar : [
            SELECT Kind__c k, COUNT(Id) n FROM Order_Form_Alert__c
            WHERE Status__c IN ('New', 'Sent', 'Failed') AND Kind__c != 'Daily Digest' GROUP BY Kind__c
        ]) {
            alertParts.add(ar.get('n') + ' ' + ar.get('k'));
        }
        Integer backlog = [SELECT COUNT() FROM Order_Form_Alert__c WHERE Status__c = 'Backlog'];
        lines.add('Open alerts: ' + (alertParts.isEmpty() ? 'none' : String.join(alertParts, ', '))
            + (backlog == 0 ? '' : ' (+' + backlog + ' backlog on older deals)') + '.');

        Integer high = [SELECT COUNT() FROM Order_Form_Review_Finding__c WHERE Status__c = 'Open'
                        AND Severity__c = 'High' AND Review__r.Is_Current__c = true
                        AND Extraction__r.Is_Current__c = true];
        AggregateResult reviews = [SELECT COUNT(Id) n, SUM(Cost_USD__c) c FROM Order_Form_Review__c
                                   WHERE CreatedDate >= :since];
        Decimal cost = (Decimal) reviews.get('c');
        lines.add('Reviews in the last 24 hours: ' + reviews.get('n')
            + (cost == null ? '' : ' (' + fmt(cost) + ')') + '; ' + high + ' open high-severity finding(s).');

        Order_Form_Alert__c digest = new Order_Form_Alert__c(
            Key__c = key, Kind__c = 'Daily Digest', Severity__c = 'Info', Status__c = 'New',
            Message__c = String.join(lines, '\n'),
            Record_Link__c = URL.getOrgDomainUrl().toExternalForm() + '/lightning/o/Order_Form_Alert__c/list'
        );
        insert digest;
        return digest;
    }
}
