/**
 * Structured outputs for the extraction call: the JSON schema sent as
 * output_config.format, and the conversion of a reply in that format back to the
 * shape the rest of the code reads.
 *
 * The schema is built from the prompt's own JSON SCHEMA block (one source of
 * truth: a key added to the prompt is in the schema). Structured outputs allow
 * at most 24 optional and 16 union-typed (nullable) properties, and the
 * extraction has ~170 keys that are mostly nullable, so the format avoids both:
 *  - every property is required and has one type;
 *  - scalars are strings, "" meaning "not stated" (null): numbers as plain
 *    digits, dates YYYY-MM-DD; a "boolean | null" key is "true" / "false" / "";
 *    a picklist key is an enum of its values, plus "" when it can be null;
 *  - a list that can be null is an empty list instead;
 *  - Extract_Evidence (a map keyed by field) is a list of {field, clause, quote,
 *    note}; Sub_Processor_List is the list of named subprocessors, with the
 *    statement it can be instead ("By reference: <url>", ...) in
 *    Sub_Processor_List_Note;
 *  - "_format": "structured-v1" marks the reply.
 * normalize() turns such a reply back into the usual shape (nulls, Decimals,
 * Booleans, the evidence map, the subprocessor list or statement), so the
 * mapping, the reviewer and every re-run from a stored reply are unchanged.
 */
public with sharing class OrderFormOutputSchema {

    public static final String FORMAT_KEY = '_format';
    public static final String FORMAT_TAG = 'structured-v1';
    public static final String SUBPROCESSOR_NOTE_KEY = 'Sub_Processor_List_Note';

    /** Appended to the final instruction when the reply format is enforced. */
    public static final String INSTRUCTION =
        ' The reply format is enforced by a schema: write every value as text - numbers as plain digits '
        + '(no currency symbols or thousands separators, e.g. 12500.50), yes/no flags as "true" or "false", dates as '
        + 'YYYY-MM-DD - and "" wherever the field definitions say null; an empty list where a list would be null. '
        + 'Extract_Evidence is a list of {field, clause, quote, note} entries, one per field (use "" for a part you do '
        + 'not have). Sub_Processor_List lists the named subprocessors; when the definitions call for a statement instead '
        + '("By reference: <url>", "No sub-processors named in the document(s)", "No DPA or data-protection terms in '
        + 'the provided document(s)"), leave the list empty and put the statement in Sub_Processor_List_Note.';

    // Keys with their own (list / object) shapes; everything else is a scalar.
    private static final Set<String> SHAPED = new Set<String>{
        'Documents', 'Ramp_Schedule', 'Usage_Allocations', 'Line_Items', 'Sub_Processor_List', 'Issues',
        'Extract_Evidence'
    };
    private static final List<String> DOC_CLASSES = new List<String>{ 'Order Form', 'MSA', 'MNDA', 'DPA', 'Other' };
    private static final List<String> PERIODS = new List<String>{ 'month', 'quarter', 'year', 'contract', '' };
    private static final List<String> LINE_PRODUCTS = new List<String>{
        'Rogo Seats', 'Arvo Seats', 'Free Seats', 'Paid Credits', 'Included Credits', 'Free Credits', 'Hosting',
        'Data Connection', 'Professional Services', 'Pilot Fee', 'True-Up', 'Other'
    };
    private static final List<String> LINE_BASES = new List<String>{ 'Monthly', 'Quarterly', 'Annual', 'Term', 'One-time', '' };
    private static final List<String> LINE_PERIODS = new List<String>{ 'year', 'month', 'quarter', 'contract', '' };
    private static final List<String> LINE_CHANGES = new List<String>{ 'Added', 'Total', '' };
    private static final List<String> ISSUE_KINDS = new List<String>{
        'source_conflict', 'enum_gap', 'missing_referenced_terms', 'ambiguous'
    };
    private static final List<String> BOOL_TEXT = new List<String>{ 'true', 'false', '' };
    // Numeric fields inside list items.
    private static final Set<String> ITEM_NUMBERS = new Set<String>{
        'seats', 'platform_fee_annual', 'credit_commit_annual', 'credits', 'quantity', 'unit_price', 'amount',
        'credits_per_seat'
    };

    private static final Pattern KEY_LINE = Pattern.compile('(?m)^  "([A-Za-z_]+)": (.*)$');
    private static final Pattern QUOTED = Pattern.compile('"((?:[^"\\\\]|\\\\.)*)"');

    private static Map<String, Object> schemaCache;
    private static Map<String, String> kindCache;

    // ===================================================================
    // The schema

    /** The schema for the deployed extraction prompt (cached per transaction). */
    public static Map<String, Object> schema() {
        if (schemaCache == null) schemaCache = schemaFor(OrderFormExtractionJob.extractionPrompt());
        return schemaCache;
    }

    @TestVisible
    private static Map<String, Object> schemaFor(String prompt) {
        Map<String, Object> props = new Map<String, Object>();
        props.put(FORMAT_KEY, new Map<String, Object>{ 'type' => 'string', 'enum' => new List<String>{ FORMAT_TAG } });
        for (List<String> kv : schemaLines(prompt)) {
            String key = kv[0];
            String spec = kv[1];
            if (SHAPED.contains(key)) {
                props.put(key, shaped(key));
                if (key == 'Sub_Processor_List') props.put(SUBPROCESSOR_NOTE_KEY, str());
            } else {
                props.put(key, scalar(spec));
            }
        }
        return obj(props);
    }

    // [key, spec] for each line of the prompt's JSON SCHEMA block.
    private static List<List<String>> schemaLines(String prompt) {
        List<List<String>> out = new List<List<String>>();
        if (prompt == null) return out;
        Integer start = prompt.indexOf('JSON SCHEMA');
        if (start < 0) return out;
        Integer open = prompt.indexOf('\n{', start);
        Integer close = prompt.indexOf('\n}', open + 1);
        if (open < 0 || close < 0) return out;
        Matcher m = KEY_LINE.matcher(prompt.substring(open, close));
        while (m.find()) {
            String spec = m.group(2).trim();
            if (spec.endsWith(',')) spec = spec.removeEnd(',').trim();
            out.add(new List<String>{ m.group(1), spec });
        }
        return out;
    }

    // 'number' | 'bool' (true/false/"") | 'boolean' (strict) | 'enum' | 'text'
    @TestVisible
    private static String kindOf(String spec) {
        String s = spec.trim();
        if (s == 'boolean') return 'boolean';
        if (s == 'boolean | null') return 'bool';
        if (s.startsWith('number') || s.startsWith('"number')) return 'number';
        if (quoted(s).size() >= 2) return 'enum';
        return 'text';
    }

    private static Map<String, Object> scalar(String spec) {
        String kind = kindOf(spec);
        if (kind == 'boolean') return new Map<String, Object>{ 'type' => 'boolean' };
        if (kind == 'bool') return new Map<String, Object>{ 'type' => 'string', 'enum' => BOOL_TEXT };
        if (kind == 'enum') {
            List<String> values = quoted(spec);
            if (spec.contains('| null') && !values.contains('')) values.add('');
            return new Map<String, Object>{ 'type' => 'string', 'enum' => values };
        }
        return str();
    }

    private static List<String> quoted(String spec) {
        List<String> out = new List<String>();
        Matcher m = QUOTED.matcher(spec);
        while (m.find()) out.add(m.group(1));
        return out;
    }

    private static Map<String, Object> shaped(String key) {
        if (key == 'Documents') {
            return arr(obj(new Map<String, Object>{
                'file' => str(),
                'group' => en(new List<String>{ 'Current', 'Parent' }),
                'class' => en(DOC_CLASSES),
                'components' => arr(en(DOC_CLASSES))
            }));
        }
        if (key == 'Ramp_Schedule') {
            return arr(obj(new Map<String, Object>{
                'effective_date' => str(), 'seats' => str(), 'platform_fee_annual' => str(), 'credit_commit_annual' => str()
            }));
        }
        if (key == 'Usage_Allocations') {
            return arr(obj(new Map<String, Object>{
                'group' => str(), 'credits' => str(), 'period' => en(PERIODS), 'quote' => str()
            }));
        }
        if (key == 'Line_Items') {
            return arr(obj(new Map<String, Object>{
                'product' => en(LINE_PRODUCTS), 'label' => str(), 'quantity' => str(), 'unit_price' => str(),
                'amount' => str(), 'basis' => en(LINE_BASES), 'period' => en(LINE_PERIODS), 'change' => en(LINE_CHANGES),
                'credits_per_seat' => str(), 'start_date' => str(), 'end_date' => str(), 'quote' => str()
            }));
        }
        if (key == 'Sub_Processor_List') {
            return arr(obj(new Map<String, Object>{ 'name' => str(), 'scope' => str(), 'is_ai' => en(BOOL_TEXT) }));
        }
        if (key == 'Issues') {
            return arr(obj(new Map<String, Object>{
                'kind' => en(ISSUE_KINDS), 'field' => str(), 'stated' => str(), 'note' => str(), 'files' => str()
            }));
        }
        // Extract_Evidence
        return arr(obj(new Map<String, Object>{ 'field' => str(), 'clause' => str(), 'quote' => str(), 'note' => str() }));
    }

    private static Map<String, Object> str() {
        return new Map<String, Object>{ 'type' => 'string' };
    }

    private static Map<String, Object> en(List<String> values) {
        return new Map<String, Object>{ 'type' => 'string', 'enum' => values };
    }

    private static Map<String, Object> arr(Map<String, Object> items) {
        return new Map<String, Object>{ 'type' => 'array', 'items' => items };
    }

    // Every property required, nothing else allowed (no optional properties).
    private static Map<String, Object> obj(Map<String, Object> properties) {
        return new Map<String, Object>{
            'type' => 'object',
            'properties' => properties,
            'required' => new List<String>(properties.keySet()),
            'additionalProperties' => false
        };
    }

    // ===================================================================
    // Reading a reply

    public static Boolean isStructured(Map<String, Object> reply) {
        return reply != null && reply.get(FORMAT_KEY) == FORMAT_TAG;
    }

    /** A reply in the structured format, in the usual shape. Any other reply is returned as it is. */
    public static Map<String, Object> normalize(Map<String, Object> reply) {
        if (!isStructured(reply)) return reply;
        if (kindCache == null) kindCache = kindsFor(OrderFormExtractionJob.extractionPrompt());
        return normalize(reply, kindCache);
    }

    @TestVisible
    private static Map<String, String> kindsFor(String prompt) {
        Map<String, String> out = new Map<String, String>();
        for (List<String> kv : schemaLines(prompt)) {
            if (!SHAPED.contains(kv[0])) out.put(kv[0], kindOf(kv[1]));
        }
        return out;
    }

    @TestVisible
    private static Map<String, Object> normalize(Map<String, Object> reply, Map<String, String> kinds) {
        Map<String, Object> out = new Map<String, Object>();
        for (String key : reply.keySet()) {
            if (key == FORMAT_KEY || key == SUBPROCESSOR_NOTE_KEY) continue;
            Object v = reply.get(key);
            if (key == 'Extract_Evidence') {
                out.put(key, evidenceMap(v));
            } else if (key == 'Sub_Processor_List') {
                out.put(key, subprocessors(v, reply.get(SUBPROCESSOR_NOTE_KEY)));
            } else if (key == 'Documents') {
                out.put(key, v);
            } else if (SHAPED.contains(key)) {
                out.put(key, items(v));
            } else {
                out.put(key, scalarValue(v, kinds.get(key)));
            }
        }
        return out;
    }

    private static Object scalarValue(Object v, String kind) {
        if (!(v instanceof String)) return v;
        String s = ((String) v).trim();
        if (s == '') return null;
        if (kind == 'number') {
            String digits = s.replaceAll('[$,%\\s]', '');
            try {
                return Decimal.valueOf(digits);
            } catch (Exception e) {
                return s;   // left as written: the mapping records it as unreadable
            }
        }
        if (kind == 'bool') {
            if (s.equalsIgnoreCase('true')) return true;
            if (s.equalsIgnoreCase('false')) return false;
            return null;
        }
        return s;
    }

    // A list of objects: "" -> null, numbers and true/false typed; an empty list -> null.
    private static Object items(Object v) {
        if (!(v instanceof List<Object>)) return v;
        List<Object> rows = (List<Object>) v;
        if (rows.isEmpty()) return null;
        List<Object> out = new List<Object>();
        for (Object o : rows) {
            if (!(o instanceof Map<String, Object>)) {
                out.add(o);
                continue;
            }
            Map<String, Object> m = (Map<String, Object>) o;
            Map<String, Object> clean = new Map<String, Object>();
            for (String k : m.keySet()) {
                Object x = m.get(k);
                if (k == 'is_ai') clean.put(k, scalarValue(x, 'bool'));
                else clean.put(k, scalarValue(x, ITEM_NUMBERS.contains(k) ? 'number' : 'text'));
            }
            out.add(clean);
        }
        return out;
    }

    private static Object subprocessors(Object named0, Object note) {
        Object named = items(named0);
        if (named != null) return named;
        String s = note instanceof String ? ((String) note).trim() : null;
        return String.isBlank(s) ? null : s;
    }

    // [{field, clause, quote, note}] -> {field: {clause, quote, note}} (blank parts left out; first entry wins).
    private static Object evidenceMap(Object v) {
        if (!(v instanceof List<Object>)) return v;
        Map<String, Object> out = new Map<String, Object>();
        for (Object o : (List<Object>) v) {
            if (!(o instanceof Map<String, Object>)) continue;
            Map<String, Object> e = (Map<String, Object>) o;
            String field = e.get('field') instanceof String ? ((String) e.get('field')).trim() : null;
            if (String.isBlank(field) || out.containsKey(field)) continue;
            Map<String, Object> entry = new Map<String, Object>();
            for (String part : new List<String>{ 'clause', 'quote', 'note' }) {
                Object x = e.get(part);
                if (x instanceof String && String.isNotBlank((String) x)) entry.put(part, ((String) x).trim());
            }
            out.put(field, entry);
        }
        return out.isEmpty() ? null : out;
    }
}
