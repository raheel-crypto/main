/**
 * The product lines of an order form: what was sold, line by line - Rogo seats,
 * Arvo seats (sold as Rogo Notes), free seats, paid / included / free credits,
 * hosting, data connections, services, pilot fees, true-ups.
 *
 * The extractor reads them as Line_Items (OrderFormPrompt, LINE ITEMS); parse()
 * maps each to a product and works out its annual amount. The normalised list
 * is kept on the extraction (Line_Items__c) and sync() - run by the
 * Order_Form_Extraction__c trigger - keeps one Order_Form_Line__c per line, so
 * every path that writes an extraction (reads, reruns, refreshes, the
 * large-document script, backfills) gets its lines the same way.
 *
 * Each line record also carries the period it covers (Start_Date__c,
 * End_Date__c) and where those dates come from (Dates_From__c): the line's own
 * dates when the order form gives it a period inside the term (a ramp, a
 * contract year), else the contract year its wording names, else the contract
 * term - spanOf(). The period is when the customer HAS the line (access), not
 * when it is billed: TD's 492 users with "complimentary access for first 3
 * months" run from the contract start, though their fee is for nine months.
 */
public with sharing class OrderFormLines {

    public static final List<String> PRODUCTS = new List<String>{
        'Rogo Seats', 'Arvo Seats', 'Free Seats', 'Paid Credits', 'Included Credits', 'Free Credits',
        'Hosting', 'Data Connection', 'Professional Services', 'Pilot Fee', 'True-Up', 'Other'
    };
    // Charged every period, unless the paper says otherwise (basis One-time).
    private static final Set<String> RECURRING_PRODUCTS = new Set<String>{
        'Rogo Seats', 'Arvo Seats', 'Paid Credits', 'Hosting', 'Data Connection', 'Other'
    };
    // Come with something else and carry no price of their own.
    private static final Set<String> UNPRICED = new Set<String>{ 'Free Seats', 'Included Credits', 'Free Credits' };
    // Recurring lines outside the licence fee, credit commitment and hosting -
    // part of the stated recurring total that those three fields do not hold.
    public static final Set<String> OTHER_RECURRING = new Set<String>{ 'Arvo Seats', 'Data Connection', 'Other' };
    // Where a line's dates come from (Order_Form_Line__c.Dates_From__c).
    public static final String FROM_PAPER = 'Order form';
    public static final String FROM_YEAR = 'Contract year';
    public static final String FROM_TERM = 'Contract term';
    // Charged once: no period of their own unless the paper gives one.
    private static final Set<String> ONE_TIME_PRODUCTS = new Set<String>{ 'Professional Services', 'True-Up' };

    public class Line {
        public Integer lineNo;
        public String product;
        public String label;
        public Decimal quantity;
        public Decimal unitPrice;
        public Decimal amount;
        public String basis;
        public String period;
        public String change;
        public Decimal creditsPerSeat;
        public Decimal annualAmount;
        public Boolean recurring;
        public String quote;
        public String note;
        // The line's own dates (YYYY-MM-DD), only when the paper gives the line a
        // period inside the term. The dates on its record come from spanOf().
        public String startDate;
        public String endDate;
    }

    /**
     * The model's Line_Items, normalised: product and basis mapped to their
     * picklist values, the annual amount of each recurring line worked out
     * (amount as written, else unit price x quantity; per month x 12, per quarter
     * x 4, per term x 12 / term months - or the months of the line's own dates,
     * when the paper gives it both). Empty when the reply has none.
     */
    public static List<Line> parse(Object raw, Decimal termMonths) {
        List<Line> out = new List<Line>();
        if (!(raw instanceof List<Object>)) return out;
        Integer n = 0;
        for (Object o : (List<Object>) raw) {
            if (!(o instanceof Map<String, Object>)) continue;
            Map<String, Object> m = (Map<String, Object>) o;
            Line l = new Line();
            l.lineNo = ++n;
            l.label = text(m.get('label'), 255);
            l.product = mapProduct(str(m.get('product')), l.label);
            l.quantity = num(m.get('quantity'));
            l.unitPrice = num(m.get('unit_price'));
            l.amount = num(m.get('amount'));
            l.basis = mapBasis(str(m.get('basis')));
            l.period = mapPeriod(str(m.get('period')));
            l.change = mapChange(str(m.get('change')));
            l.creditsPerSeat = num(m.get('credits_per_seat'));
            l.quote = text(m.get('quote'), 2000);
            l.startDate = isoDay(m.get('start_date'));
            l.endDate = isoDay(m.get('end_date'));
            if (l.startDate != null && l.endDate != null && l.startDate.compareTo(l.endDate) > 0) {
                l.startDate = null;
                l.endDate = null;
            }
            annualise(l, termMonths);
            out.add(l);
        }
        return out;
    }

    private static void annualise(Line l, Decimal termMonths) {
        annualise(l, termMonths, false);
    }

    private static void annualise(Line l, Decimal termMonths, Boolean midTermUpsell) {
        l.recurring = RECURRING_PRODUCTS.contains(l.product) && l.basis != 'One-time';
        if (UNPRICED.contains(l.product) || !l.recurring) return;
        Decimal value = l.amount;
        String how = null;
        if (value == null && l.unitPrice != null && l.quantity != null) {
            value = l.unitPrice * l.quantity;
            how = l.unitPrice + ' x ' + l.quantity;
        }
        if (value == null || l.basis == null) return;
        // A fee for the line's own period (a stub first year, seats added part-way) is
        // spread over that period, not over the whole contract term.
        Decimal own = l.basis == 'Term' ? ownMonths(l) : null;
        Decimal months = own != null ? own : termMonths;
        Decimal annual;
        // On a mid-term upsell a credit commitment written for the term counts as it stands
        // (isMidTermUpsell); seats on the same paper are still spread over a year.
        Boolean asItStands = midTermUpsell == true && l.product == 'Paid Credits' && l.basis == 'Term';
        if (l.basis == 'Annual' || asItStands) annual = value;
        else if (l.basis == 'Monthly') annual = value * 12;
        else if (l.basis == 'Quarterly') annual = value * 4;
        else if (l.basis == 'Term' && months != null && months > 0) annual = (value * 12).divide(months, 2);
        if (annual == null) return;
        l.annualAmount = annual.setScale(2, RoundingMode.HALF_UP);
        if (asItStands) {
            l.note = (how != null ? how : String.valueOf(value)) + ' for the term, counted as it stands: a credit '
                + 'purchase on a mid-term upsell is its ARR, not annualised or prorated';
        } else if (how != null || l.basis != 'Annual') {
            l.note = (how != null ? how : String.valueOf(value)) + ' ' + l.basis.toLowerCase()
                + (l.basis == 'Monthly' ? ' x 12' : l.basis == 'Quarterly' ? ' x 4'
                    : l.basis == 'Term' ? ' x 12/' + months + (own != null ? ' (the months the line itself covers)' : '')
                    : '') + ' = ' + l.annualAmount + ' a year';
        }
    }

    // The months a line's own dates cover, when the paper gives both sides: whole
    // months when the period is month-aligned, else days x 12 / 365.25, snapped to
    // the whole month within 0.1 (as the contract term is). Null under a month.
    private static Decimal ownMonths(Line l) {
        Date startD = toDate(l.startDate);
        Date endD = toDate(l.endDate);
        if (startD == null || endD == null || endD < startD) return null;
        Date after = endD.addDays(1);
        Integer k = startD.monthsBetween(after);
        if (k > 0 && startD.addMonths(k) == after) return k;
        Decimal f = (Decimal.valueOf(startD.daysBetween(endD) + 1) * 12).divide(365.25, 6, RoundingMode.HALF_UP);
        if (f < 1) return null;
        Decimal whole = f.setScale(0, RoundingMode.HALF_UP);
        return (f - whole).abs() <= 0.1 ? whole : f.setScale(2, RoundingMode.HALF_UP);
    }

    /**
     * A mid-term upsell: an Upsell on a term under a year. Seats added part-way through
     * are prorated - a seat fee given for the months left is a yearly fee spread over them.
     * A credit purchase aside from the seats is not: a commitment written for the term is a
     * block of credits bought for the months left, so the figure on the paper is its ARR
     * and its total as it stands (Deal Desk and Raheel, 18 Dec 2026). Oppenheimer: "Credit
     * Commitment: USD $628,450 for the Initial Subscription Period" beside a $345,000-a-year
     * platform fee is $973,450 of ARR - not $345,000 + $628,450 x 12/9.5 = $1,138,831.58.
     */
    public static Boolean isMidTermUpsell(String dealType, Decimal termMonths) {
        return dealType == 'Upsell' && termMonths != null && termMonths > 0 && termMonths < 12;
    }

    private static Boolean isPriced(Line l) {
        return (l.amount != null && l.amount != 0) || (l.unitPrice != null && l.unitPrice != 0);
    }

    /** Does a mid-term upsell price a credit commitment for the term - one counted as it stands? */
    public static Boolean hasCreditBlock(List<Line> lines, String dealType, Decimal termMonths) {
        if (lines == null || !isMidTermUpsell(dealType, termMonths)) return false;
        for (Line l : lines) {
            if (l.product == 'Paid Credits' && l.basis == 'Term' && isPriced(l)) return true;
        }
        return false;
    }

    /**
     * A mid-term credit upsell: a mid-term upsell whose only priced lines are paid credits.
     * Nothing on it is prorated, so its commitment is also the deal's total ("TCV = ARR for
     * mid-term credit upsells", Deal Desk, 18 Dec 2026). ATLAS SP: "$80,000" for 4,000,000
     * credits over the nine months left was annualised to $106,666.67; the deal is booked
     * at $80,000.
     */
    public static Boolean isCreditTopUp(List<Line> lines, String dealType, Decimal termMonths) {
        if (lines == null || !isMidTermUpsell(dealType, termMonths)) return false;
        Boolean pricesCredits = false;
        for (Line l : lines) {
            if (!isPriced(l)) continue;
            if (l.product != 'Paid Credits') return false;
            pricesCredits = true;
        }
        return pricesCredits;
    }

    /** On a mid-term upsell, counts each credit commitment written for the term as it stands. */
    public static void countCreditBlocksAsStated(List<Line> lines, String dealType, Decimal termMonths) {
        if (lines == null || !isMidTermUpsell(dealType, termMonths)) return;
        for (Line l : lines) annualise(l, termMonths, true);
    }

    /** The annual amount of the recurring lines of these products (null when there are none). */
    public static Decimal annualFor(List<Line> lines, Set<String> products) {
        Decimal total;
        for (Line l : lines) {
            if (l.recurring != true || l.annualAmount == null || !products.contains(l.product)) continue;
            total = (total == null ? 0 : total) + l.annualAmount;
        }
        return total;
    }

    /** The quantity on the lines of this product (null when there are none). */
    public static Decimal quantityOf(List<Line> lines, String product) {
        return quantityOf(lines, product, null, null);
    }

    /**
     * The quantity of this product the customer has at one time (null when there
     * are none): lines for the same period add up, lines for different periods
     * do not (100 intern seats in each of two contract years are 100, not 200).
     */
    public static Decimal quantityOf(List<Line> lines, String product, Date termStart, Date termEnd) {
        List<Decimal> counts = new List<Decimal>();
        for (Line l : lines) counts.add(l.product == product ? l.quantity : null);
        return mostAtOnce(lines, counts, termStart, termEnd);
    }

    /**
     * The most of these counts (one per line; null = not counted) in force on any
     * one day, each line counted over the period spanOf() gives it and a line with
     * no period counted throughout. Periods that only share a boundary day (a year
     * that ends the day the next begins) do not add up. Null when nothing is counted.
     */
    public static Decimal mostAtOnce(List<Line> lines, List<Decimal> counts, Date termStart, Date termEnd) {
        List<Span> spans = new List<Span>();
        Set<Date> days = new Set<Date>();
        Decimal sum;
        Decimal largest;
        for (Integer i = 0; i < lines.size(); i++) {
            Span s = counts[i] == null ? null : spanOf(lines[i], termStart, termEnd);
            spans.add(s);
            if (s == null) continue;
            sum = (sum == null ? 0 : sum) + counts[i];
            if (largest == null || counts[i] > largest) largest = counts[i];
            // The total only changes at a start or after an end: a day just inside each is enough.
            if (s.startDate != null) days.add(s.startDate.addDays(1));
            if (s.endDate != null) days.add(s.endDate.addDays(-1));
        }
        if (sum == null || days.isEmpty()) return sum;
        Decimal most = largest;
        for (Date d : days) {
            Decimal onDay = 0;
            for (Integer i = 0; i < spans.size(); i++) {
                Span s = spans[i];
                if (s == null || (s.startDate != null && s.startDate > d) || (s.endDate != null && s.endDate < d)) continue;
                onDay += counts[i];
            }
            if (onDay > most) most = onDay;
        }
        return most;
    }

    /** The seats on the Rogo / Arvo seat lines priced at this unit price (null when none). */
    public static Decimal seatsAt(List<Line> lines, Decimal unitPrice) {
        Decimal total;
        for (Line l : lines) {
            if ((l.product != 'Rogo Seats' && l.product != 'Arvo Seats') || l.quantity == null
                    || l.unitPrice == null || l.unitPrice != unitPrice) continue;
            total = (total == null ? 0 : total) + l.quantity;
        }
        return total;
    }

    /** The annual amount of every recurring line (null when none is priced). */
    public static Decimal recurringAnnual(List<Line> lines) {
        return annualFor(lines, new Set<String>(PRODUCTS));
    }

    /** Whether any line restates a total (on an amendment) rather than listing a change. */
    public static Boolean restatesTotal(List<Line> lines) {
        for (Line l : lines) if (l.change == 'Total') return true;
        return false;
    }

    public static String toJson(List<Line> lines) {
        return (lines == null || lines.isEmpty()) ? null : JSON.serialize(lines);
    }

    public static List<Line> fromJson(String serialized) {
        if (String.isBlank(serialized)) return new List<Line>();
        try {
            return (List<Line>) JSON.deserialize(serialized, List<Line>.class);
        } catch (Exception e) {
            return new List<Line>();
        }
    }

    // ===== Aligning the lines with the extraction's seat fee / credit split =====

    private static final Set<String> AMEND_TYPES = new Set<String>{ 'Upsell', 'Downsell', 'Contract Restructure' };

    /**
     * Make the lines tell the same story as the extraction's fields, which split
     * the seat fee (License_Fees__c) from the credits (Credit_Commit_Fee__c when
     * the paper prices them on their own; none when they come with the seats):
     *  - a credit commitment is a Paid Credits line priced at it; credits with no
     *    commitment are an Included Credits line with no price of its own;
     *  - a seat line that holds seats + credits in one amount is split into the
     *    seat fee and the credits line;
     *  - a line the read left out (seats, credits, free credits) is added from the
     *    extraction's own figures.
     * A line's own figures are never overwritten - only filled or split. Returns
     * what was changed, for the evidence.
     */
    public static List<String> alignWith(List<Line> lines, Order_Form_Extraction__c row, Decimal termMonths) {
        List<String> notes = new List<String>();
        // A meeting assistant line read as "Other" (stored before the name was known) is Arvo;
        // a hosting fee read as seats is Hosting; complimentary credits read as "Included
        // Credits" are free credits.
        Boolean amend = AMEND_TYPES.contains(row.Type__c);
        Decimal seats = (amend && row.Seats_Added__c != null) ? row.Seats_Added__c : row.Seat_Licenses__c;
        for (Line l : lines) {
            if (l.product == 'Other' && namesArvo(l.label)) {
                l.product = 'Arvo Seats';
                l.annualAmount = null;
                annualise(l, termMonths);
                notes.add('Line ' + l.lineNo + ' ("' + l.label + '") is Rogo\'s meeting assistant (Arvo / Rogo Notes), '
                    + 'not Other.');
            }
            if (l.product == 'Rogo Seats' && namesHostingOnly(l.label)) {
                l.product = 'Hosting';
                // The extraction's seat count, put on it as the first seats line, goes with the product.
                if (l.quantity != null && l.quantity == seats) l.quantity = null;
                l.annualAmount = null;
                annualise(l, termMonths);
                notes.add('Line ' + l.lineNo + ' ("' + l.label + '") is a hosting fee, not seats.');
            }
            if (l.product == 'Included Credits' && namesFreeCredits(l.label)) {
                l.product = 'Free Credits';
                notes.add('Line ' + l.lineNo + ' ("' + l.label + '") is complimentary credits, not credits that come '
                    + 'with the seats.');
            }
        }
        String basis = mapBasis(row.Value_Basis__c);
        Decimal seatFee = row.License_Fees__c;
        Decimal commitFee = row.Credit_Commit_Fee__c;
        Decimal credits = (amend && row.Credits_Added__c != null) ? row.Credits_Added__c : row.Credits_Purchased__c;

        // Credits: paid by a commitment, or included with the seats.
        Line paid = first(lines, 'Paid Credits');
        Line included = first(lines, 'Included Credits');
        if (commitFee != null && commitFee > 0) {
            Line target = paid != null ? paid : included;
            if (target == null) {
                target = added(lines, 'Paid Credits', 'Credit Commitment', credits, row.Credits_Period__c, amend);
                notes.add('Added a Paid Credits line for the ' + commitFee + ' credit commitment.');
            } else if (target.product != 'Paid Credits') {
                target.product = 'Paid Credits';
                notes.add('Line ' + target.lineNo + ' is paid by the ' + commitFee + ' credit commitment, not included.');
            }
            if (target.amount == null && target.unitPrice == null) { target.amount = commitFee; target.basis = 'Annual'; }
            if (target.quantity == null) target.quantity = credits;
        } else if (credits != null && credits > 0) {
            Line target = included;
            if (target == null && paid != null && paid.amount == null && paid.unitPrice == null) {
                target = paid;
                target.product = 'Included Credits';
                notes.add('Line ' + target.lineNo + ' has no price of its own: the credits come with the seats.');
            }
            if (target == null && paid == null) {
                target = added(lines, 'Included Credits', 'Credit Allocation', credits, row.Credits_Period__c, amend);
                notes.add('Added an Included Credits line for the ' + credits + ' credits that come with the seats.');
            }
            if (target != null && target.quantity == null) target.quantity = credits;
        }
        if (row.Free_Credits__c != null && row.Free_Credits__c > 0 && first(lines, 'Free Credits') == null) {
            added(lines, 'Free Credits', 'Free Credits', row.Free_Credits__c, row.Credits_Period__c, false);
            notes.add('Added a Free Credits line for ' + row.Free_Credits__c + ' complimentary credits.');
        }

        // Seats: the seat fee, split out of a seats + credits amount.
        Line rogo = first(lines, 'Rogo Seats');
        Line arvo = first(lines, 'Arvo Seats');
        Boolean arvoOnly = rogo == null && arvo != null && (seats == null || arvo.quantity == seats);
        if (rogo == null && !arvoOnly && seats != null && seats > 0) {
            rogo = added(lines, 'Rogo Seats', 'Seats', seats, null, amend);
            notes.add('Added a Rogo Seats line for ' + seats + ' seats.');
        }
        if (rogo != null && seatFee != null) {
            if (rogo.amount == null && rogo.unitPrice == null) {
                rogo.amount = seatFee;
                rogo.basis = basis;
            } else if (commitFee != null && rogo.amount != null && (rogo.amount - (seatFee + commitFee)).abs() <= 1) {
                notes.add('Line ' + rogo.lineNo + ' held seats and credits together (' + rogo.amount + '); split into the '
                    + seatFee + ' seat fee and the ' + commitFee + ' credit commitment.');
                rogo.amount = seatFee;
            }
            if (rogo.quantity == null) rogo.quantity = seats;
        }
        // A pilot's priced seats are its pilot fee, not recurring seats (Interpath: a 32-day
        // fee annualised as recurring seats).
        if (row.Type__c == 'Pilot') {
            for (Line l : lines) {
                if ((l.product == 'Rogo Seats' || l.product == 'Arvo Seats' || l.product == 'Other')
                        && (l.amount != null || l.unitPrice != null)) {
                    notes.add('Line ' + l.lineNo + ' ("' + l.label + '") is the pilot\'s fee, not recurring '
                        + l.product + '.');
                    l.product = 'Pilot Fee';
                    l.annualAmount = null;
                }
            }
        }
        Boolean midTerm = isMidTermUpsell(row.Type__c, termMonths);
        for (Line l : lines) annualise(l, termMonths, midTerm);
        return notes;
    }

    private static Line first(List<Line> lines, String product) {
        for (Line l : lines) if (l.product == product) return l;
        return null;
    }

    private static Line added(List<Line> lines, String product, String label, Decimal quantity, String period, Boolean amend) {
        Line l = new Line();
        l.lineNo = lines.size() + 1;
        l.product = product;
        l.label = label;
        l.quantity = quantity;
        l.period = mapPeriod(period);
        l.change = amend ? 'Added' : null;
        l.quote = 'Not listed as its own line by the read; from the extraction\'s fields.';
        lines.add(l);
        return l;
    }

    // ===== The period a line covers =====

    public class Span {
        public Date startDate;
        public Date endDate;
        public String source;   // FROM_PAPER, FROM_YEAR or FROM_TERM; null when the line has no period
    }

    // "Contract Year 2", "Year 2" (never "per year 2 users" or "Year 2027"), "second contract year".
    private static final Pattern YEAR_NAMED = Pattern.compile(
        '(?i)(?:\\bcontract\\s+year\\s*|(?<!\\bper\\s)(?<!\\beach\\s)(?<!\\ba\\s)\\byear\\s*)'
        + '(1|2|3|4|5|one|two|three|four|five)\\b(?![,.]\\d|-time)'
        + '|\\b(first|second|third|fourth|fifth)\\s+(?:contract\\s+)?year\\b');
    private static final Map<String, Integer> YEAR_WORDS = new Map<String, Integer>{
        '1' => 1, 'one' => 1, 'first' => 1, '2' => 2, 'two' => 2, 'second' => 2, '3' => 3, 'three' => 3, 'third' => 3,
        '4' => 4, 'four' => 4, 'fourth' => 4, '5' => 5, 'five' => 5, 'fifth' => 5
    };

    /**
     * The period a line covers, for its record:
     *  - the line's own dates, when the read took them from the order form (a side
     *    the paper leaves open is the contract's);
     *  - else the contract year its label or quote names ("12 months Contract Year
     *    2"), when the term is a whole number of years from the contract start;
     *  - else the contract term.
     * No dates for a one-time charge the paper does not date, for a contract year
     * the term cannot place (an amendment part-way through a year), or when the
     * extraction has no contract dates.
     */
    public static Span spanOf(Line l, Date termStart, Date termEnd) {
        Span s = new Span();
        Date ownStart = toDate(l.startDate);
        Date ownEnd = toDate(l.endDate);
        if (ownStart != null || ownEnd != null) {
            s.startDate = ownStart != null ? ownStart : termStart;
            s.endDate = ownEnd != null ? ownEnd : termEnd;
            // A contract date that contradicts the paper's side is dropped, not kept.
            if (s.startDate != null && s.endDate != null && s.startDate > s.endDate) {
                if (ownStart == null) s.startDate = null; else s.endDate = null;
            }
            s.source = FROM_PAPER;
            return s;
        }
        Integer year = contractYear(l);
        if (year != null) {
            Integer years = wholeYears(termStart, termEnd);
            if (years != null && year <= years) {
                Date yearEnd = termStart.addYears(year).addDays(-1);
                s.startDate = termStart.addYears(year - 1);
                s.endDate = (year == years || yearEnd > termEnd) ? termEnd : yearEnd;
                s.source = FROM_YEAR;
                return s;
            }
            if (termStart != null && termEnd != null && termStart.daysBetween(termEnd) > 366) return s;
        }
        if (l.basis == 'One-time' || ONE_TIME_PRODUCTS.contains(l.product)) return s;
        if (termStart == null && termEnd == null) return s;
        s.startDate = termStart;
        s.endDate = termEnd;
        s.source = FROM_TERM;
        return s;
    }

    /** The one contract year (1-5) a line names - in its label, else in its quote; null when none or several. */
    @TestVisible
    private static Integer contractYear(Line l) {
        Integer inLabel = yearNamed(l.label);
        return inLabel != null ? inLabel : yearNamed(l.quote);
    }

    private static Integer yearNamed(String wording) {
        if (String.isBlank(wording)) return null;
        Matcher m = YEAR_NAMED.matcher(wording);
        Integer found;
        while (m.find()) {
            String word = m.group(1) != null ? m.group(1) : m.group(2);
            Integer n = word == null ? null : YEAR_WORDS.get(word.toLowerCase());
            if (n == null) continue;
            if (found != null && found != n) return null;
            found = n;
        }
        return found;
    }

    // The number of whole years in the term (start to the day before its
    // anniversary, give or take a day); null when it is not a whole number.
    private static Integer wholeYears(Date termStart, Date termEnd) {
        if (termStart == null || termEnd == null) return null;
        for (Integer k = 1; k <= 5; k++) {
            if (Math.abs(termStart.addYears(k).addDays(-1).daysBetween(termEnd)) <= 1) return k;
        }
        return null;
    }

    private static Date toDate(String iso) {
        if (String.isBlank(iso)) return null;
        try {
            return Date.valueOf(iso);
        } catch (Exception e) {
            return null;
        }
    }

    // A date as the read gave it, kept only when it is a real YYYY-MM-DD day.
    private static String isoDay(Object v) {
        String s = str(v);
        if (s == null || !Pattern.matches('\\d{4}-\\d{2}-\\d{2}.*', s)) return null;
        s = s.left(10);
        return toDate(s) == null ? null : s;
    }

    // ===== Keeping Order_Form_Line__c in step (Order_Form_Extraction__c trigger) =====

    public static void sync(List<Order_Form_Extraction__c> rows, Map<Id, Order_Form_Extraction__c> oldMap) {
        Map<Id, List<Line>> linesByRow = new Map<Id, List<Line>>();
        Map<Id, Order_Form_Extraction__c> terms = new Map<Id, Order_Form_Extraction__c>();
        List<Order_Form_Extraction__c> moved = new List<Order_Form_Extraction__c>();
        for (Order_Form_Extraction__c r : rows) {
            Order_Form_Extraction__c old = (oldMap == null || !oldMap.containsKey(r.Id)) ? null : oldMap.get(r.Id);
            String before = old == null ? null : old.Line_Items__c;
            if (oldMap == null && String.isBlank(r.Line_Items__c)) continue;
            if (oldMap != null && r.Line_Items__c == before) {
                // The same lines under contract dates that moved: their dates follow.
                if (old != null && String.isNotBlank(r.Line_Items__c)
                        && (r.Contract_Start_Date__c != old.Contract_Start_Date__c
                            || r.Contract_End_Date__c != old.Contract_End_Date__c)) {
                    moved.add(r);
                }
                continue;
            }
            linesByRow.put(r.Id, fromJson(r.Line_Items__c));
            terms.put(r.Id, r);
        }
        if (!moved.isEmpty()) redateRecords(moved);
        if (linesByRow.isEmpty()) return;
        List<Order_Form_Line__c> stale = [SELECT Id FROM Order_Form_Line__c WHERE Extraction__c IN :linesByRow.keySet()];
        if (!stale.isEmpty()) delete stale;
        List<Order_Form_Line__c> fresh = new List<Order_Form_Line__c>();
        for (Id rowId : linesByRow.keySet()) {
            Order_Form_Extraction__c term = terms.get(rowId);
            for (Line l : linesByRow.get(rowId)) {
                fresh.add(toRecord(rowId, l, spanOf(l, term.Contract_Start_Date__c, term.Contract_End_Date__c)));
            }
        }
        if (!fresh.isEmpty()) insert fresh;
    }

    /**
     * Set the dates on the line records of these extractions from what is stored -
     * each extraction's lines and its contract dates. No re-reading. Returns the
     * number of line records changed. (OrderFormLineDatesBatch, for lines written
     * before they carried dates.)
     */
    public static Integer redate(Set<Id> extractionIds) {
        if (extractionIds == null || extractionIds.isEmpty()) return 0;
        return redateRecords([
            SELECT Id, Line_Items__c, Contract_Start_Date__c, Contract_End_Date__c
            FROM Order_Form_Extraction__c WHERE Id IN :extractionIds
        ]);
    }

    private static Integer redateRecords(List<Order_Form_Extraction__c> rows) {
        Map<Id, Order_Form_Extraction__c> byId = new Map<Id, Order_Form_Extraction__c>();
        Map<Id, Map<Integer, Line>> byNumber = new Map<Id, Map<Integer, Line>>();
        for (Order_Form_Extraction__c r : rows) {
            Map<Integer, Line> numbered = new Map<Integer, Line>();
            for (Line l : fromJson(r.Line_Items__c)) if (l.lineNo != null) numbered.put(l.lineNo, l);
            if (numbered.isEmpty()) continue;
            byId.put(r.Id, r);
            byNumber.put(r.Id, numbered);
        }
        if (byId.isEmpty()) return 0;
        List<Order_Form_Line__c> changed = new List<Order_Form_Line__c>();
        for (Order_Form_Line__c rec : [
            SELECT Id, Extraction__c, Line_Number__c, Start_Date__c, End_Date__c, Dates_From__c
            FROM Order_Form_Line__c WHERE Extraction__c IN :byId.keySet()
        ]) {
            if (rec.Line_Number__c == null) continue;
            Line l = byNumber.get(rec.Extraction__c).get(rec.Line_Number__c.intValue());
            if (l == null) continue;
            Order_Form_Extraction__c term = byId.get(rec.Extraction__c);
            Span s = spanOf(l, term.Contract_Start_Date__c, term.Contract_End_Date__c);
            if (rec.Start_Date__c == s.startDate && rec.End_Date__c == s.endDate && rec.Dates_From__c == s.source) continue;
            rec.Start_Date__c = s.startDate;
            rec.End_Date__c = s.endDate;
            rec.Dates_From__c = s.source;
            changed.add(rec);
        }
        if (!changed.isEmpty()) update changed;
        return changed.size();
    }

    private static Order_Form_Line__c toRecord(Id rowId, Line l, Span s) {
        return new Order_Form_Line__c(
            Extraction__c = rowId,
            Line_Number__c = l.lineNo,
            Product__c = l.product,
            Label__c = l.label,
            Quantity__c = l.quantity,
            Unit_Price__c = l.unitPrice,
            Amount__c = l.amount,
            Basis__c = l.basis,
            Period__c = l.period,
            Start_Date__c = s.startDate,
            End_Date__c = s.endDate,
            Dates_From__c = s.source,
            Change__c = l.change,
            Credits_Per_Seat__c = l.creditsPerSeat,
            Annual_Amount__c = l.annualAmount,
            Recurring__c = l.recurring == true,
            Evidence__c = l.quote,
            Notes__c = text(l.note, 255)
        );
    }

    // ===== Mapping =====

    // Rogo's AI meeting assistant is one product sold under three names: Arvo,
    // Rogo Notes and the Rogo Meeting Assistant (RKS: "Rogo Meeting Assistant Fee").
    @TestVisible private static final Pattern ARVO_NAME = Pattern.compile(
        '(?i)(arvo|rogo notes|notes seat|meeting assistant|ai meeting|note-?taker)');

    /** Whether a line's own name says it is Rogo's meeting assistant (Arvo / Rogo Notes). */
    @TestVisible
    private static Boolean namesArvo(String label) {
        return label != null && ARVO_NAME.matcher(label).find();
    }

    // A credits line whose own name LEADS with complimentary / bonus / incentive /
    // promotional / free is free credits, even when the paper says they are "included"
    // (TD: "Complimentary Credits included for Contract Year 1 only") - never one that
    // only mentions them ("Credit Allocation (incl. any free credits)").
    @TestVisible private static final Pattern FREE_CREDITS_NAME = Pattern.compile(
        '(?i)^\\W*(complimentary|bonus|incentive|promotional|free)\\b');

    @TestVisible
    private static Boolean namesFreeCredits(String label) {
        return label != null && FREE_CREDITS_NAME.matcher(label).find();
    }

    // A hosting fee read as seats (Nomura: "Deployment & Hosting Fees (Year 1 - JPY
    // tenant)" came back as Rogo Seats on two reads): the line's own name says hosting
    // and names no seats, users, licences, subscription or platform.
    @TestVisible private static final Pattern HOSTING_NAME = Pattern.compile('(?i)\\bhost(ing|ed)\\b');
    private static final Pattern SEAT_WORDS = Pattern.compile('(?i)(seat|user|licen[cs]|subscription|platform)');

    @TestVisible
    private static Boolean namesHostingOnly(String label) {
        return label != null && HOSTING_NAME.matcher(label).find() && !SEAT_WORDS.matcher(label).find();
    }

    @TestVisible
    private static String mapProduct(String raw, String label) {
        String s = ((raw == null ? '' : raw) + ' | ' + (label == null ? '' : label)).toLowerCase();
        // The line's own name beats a catch-all "Other" (or an unknown product).
        if (namesArvo(label) && (raw == null || raw.equalsIgnoreCase('Other') || !PRODUCTS.contains(raw))) {
            return 'Arvo Seats';
        }
        if (raw != null && raw.equalsIgnoreCase('Included Credits') && namesFreeCredits(label)) return 'Free Credits';
        if (raw != null && raw.equalsIgnoreCase('Rogo Seats') && namesHostingOnly(label)) return 'Hosting';
        for (String p : PRODUCTS) if (raw != null && raw.equalsIgnoreCase(p)) return p;
        if (ARVO_NAME.matcher(s).find()) return 'Arvo Seats';
        if (s.contains('free seat') || s.contains('complimentary seat') || s.contains('free user')) return 'Free Seats';
        if (s.contains('included credit')) return 'Included Credits';
        if (s.contains('credit') && (s.contains('free') || s.contains('complimentary') || s.contains('incentive')
                || s.contains('bonus'))) return 'Free Credits';
        if (s.contains('credit')) return 'Paid Credits';
        if (s.contains('hosting') || s.contains('single-tenant') || s.contains('dedicated')) return 'Hosting';
        if (s.contains('data connection') || s.contains('platform connection') || s.contains('data feed')) return 'Data Connection';
        if (s.contains('professional') || s.contains('implementation') || s.contains('integration')
                || s.contains('training') || s.contains('onboarding')) return 'Professional Services';
        if (s.contains('pilot') || s.contains('trial')) return 'Pilot Fee';
        if (s.contains('true-up') || s.contains('true up')) return 'True-Up';
        if (s.contains('seat') || s.contains('user') || s.contains('licen') || s.contains('platform')
                || s.contains('subscription')) return 'Rogo Seats';
        return 'Other';
    }

    @TestVisible
    private static String mapBasis(String raw) {
        if (String.isBlank(raw)) return null;
        String s = raw.toLowerCase();
        if (s.contains('one') && s.contains('time') || s.contains('once') || s.contains('upfront')) return 'One-time';
        if (s.contains('month')) return 'Monthly';
        if (s.contains('quarter')) return 'Quarterly';
        if (s.contains('term') || s.contains('period') || s.contains('contract')) return 'Term';
        if (s.contains('year') || s.contains('annual')) return 'Annual';
        return null;
    }

    private static String mapPeriod(String raw) {
        if (String.isBlank(raw)) return null;
        String s = raw.toLowerCase();
        if (s.contains('month')) return 'month';
        if (s.contains('quarter')) return 'quarter';
        if (s.contains('year') || s.contains('annual')) return 'year';
        if (s.contains('contract') || s.contains('term') || s.contains('period')) return 'contract';
        return null;
    }

    private static String mapChange(String raw) {
        if (String.isBlank(raw)) return null;
        String s = raw.toLowerCase();
        if (s.contains('add') || s.contains('change') || s.contains('increment')) return 'Added';
        if (s.contains('total') || s.contains('restat')) return 'Total';
        return null;
    }

    private static String str(Object v) { return v == null ? null : String.valueOf(v).trim(); }

    private static String text(Object v, Integer max) {
        String s = str(v);
        return String.isBlank(s) ? null : s.left(max);
    }

    private static Decimal num(Object v) {
        if (v == null) return null;
        if (v instanceof Decimal) return (Decimal) v;
        if (v instanceof Integer) return Decimal.valueOf((Integer) v);
        if (v instanceof Long) return Decimal.valueOf((Long) v);
        if (v instanceof Double) return Decimal.valueOf((Double) v);
        String s = String.valueOf(v).replaceAll('[^0-9.\\-]', '');
        if (String.isBlank(s)) return null;
        try { return Decimal.valueOf(s); } catch (Exception e) { return null; }
    }
}
