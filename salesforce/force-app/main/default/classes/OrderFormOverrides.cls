/**
 * Human overrides: values a person set by accepting a review finding
 * (OrderFormFindingActions). They are kept in Human_Overrides__c as JSON
 * (field -> value, previous value, who, when, finding) and re-applied whenever
 * the extraction is saved - an in-place re-read, a backfill, a script - and
 * carried to the deal's next version when it is read again, so a re-read never
 * undoes a correction. To drop one, accept or edit the field again, or clear
 * Human_Overrides__c.
 */
public with sharing class OrderFormOverrides {

    public class OverrideException extends Exception {}

    public class Entry {
        public String value;      // as text; typed per field when applied
        public String was;        // the value before the correction
        public String byName;
        public Id byId;
        public String at;
        public Id finding;
    }

    private static Map<String, Schema.SObjectField> fieldMap;

    public static Schema.DescribeFieldResult describe(String apiField) {
        if (fieldMap == null) fieldMap = Schema.SObjectType.Order_Form_Extraction__c.fields.getMap();
        Schema.SObjectField f = apiField == null ? null : fieldMap.get(apiField.toLowerCase());
        return f == null ? null : f.getDescribe();
    }

    public static Map<String, Entry> parse(String json) {
        Map<String, Entry> out = new Map<String, Entry>();
        if (String.isBlank(json)) return out;
        try {
            Map<String, Object> raw = (Map<String, Object>) System.JSON.deserializeUntyped(json);
            for (String k : raw.keySet()) {
                out.put(k, (Entry) System.JSON.deserialize(System.JSON.serialize(raw.get(k)), Entry.class));
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.WARN, 'Unreadable Human_Overrides__c: ' + e.getMessage());
        }
        return out;
    }

    /** Extraction trigger (before insert / update). */
    public static void beforeSave(List<Order_Form_Extraction__c> rows, Map<Id, Order_Form_Extraction__c> oldMap) {
        if (rows == null || rows.isEmpty()) return;
        if (oldMap == null) {
            // A new version of a deal takes the corrections made on its current version.
            Set<Id> opps = new Set<Id>();
            for (Order_Form_Extraction__c r : rows) {
                if (String.isBlank(r.Human_Overrides__c) && r.Opportunity__c != null) opps.add(r.Opportunity__c);
            }
            if (!opps.isEmpty() && Limits.getLimitQueries() - Limits.getQueries() > 5) {
                Map<Id, String> byOpp = new Map<Id, String>();
                for (Order_Form_Extraction__c c : [
                    SELECT Opportunity__c, Human_Overrides__c FROM Order_Form_Extraction__c
                    WHERE Opportunity__c IN :opps AND Is_Current__c = true
                ]) {
                    if (String.isNotBlank(c.Human_Overrides__c)) byOpp.put(c.Opportunity__c, c.Human_Overrides__c);
                }
                for (Order_Form_Extraction__c r : rows) {
                    if (String.isBlank(r.Human_Overrides__c) && byOpp.containsKey(r.Opportunity__c)) {
                        r.Human_Overrides__c = byOpp.get(r.Opportunity__c);
                    }
                }
            }
        }
        for (Order_Form_Extraction__c r : rows) {
            if (String.isNotBlank(r.Human_Overrides__c)) apply(r);
        }
    }

    /** Put each override's value on the row (in place). */
    public static void apply(Order_Form_Extraction__c r) {
        Map<String, Entry> entries = parse(r.Human_Overrides__c);
        for (String f : entries.keySet()) {
            Schema.DescribeFieldResult d = describe(f);
            if (d == null || !d.isUpdateable()) continue;
            Object v;
            try {
                v = typed(d, entries.get(f).value);
            } catch (Exception e) {
                continue;   // a value that no longer fits the field (e.g. a retired picklist value)
            }
            if (r.get(f) != v) r.put(f, v);
        }
    }

    /** A text value as the field's type. Throws OverrideException when it does not fit. */
    public static Object typed(Schema.DescribeFieldResult d, String raw) {
        Schema.DisplayType t = d.getType();
        if (raw == null || String.isBlank(raw.trim())) return t == Schema.DisplayType.BOOLEAN ? (Object) false : null;
        String s = raw.trim();
        Object result;
        try {
            switch on t {
                when CURRENCY, DOUBLE, PERCENT {
                    result = Decimal.valueOf(s.replaceAll('[$,%\\s]', ''));
                }
                when INTEGER {
                    result = Integer.valueOf(s.replaceAll('[,\\s]', ''));
                }
                when DATE {
                    result = Date.valueOf(s.left(10));
                }
                when BOOLEAN {
                    String l = s.toLowerCase();
                    result = l == 'true' || l == 'yes' || l == '1';
                }
                when PICKLIST {
                    for (Schema.PicklistEntry pe : d.getPicklistValues()) {
                        if (pe.isActive() && pe.getValue().equalsIgnoreCase(s)) result = pe.getValue();
                    }
                    if (result == null) {
                        throw new OverrideException('"' + s + '" is not a value of ' + d.getLabel() + '.');
                    }
                }
                when STRING, TEXTAREA, MULTIPICKLIST, EMAIL, URL, PHONE {
                    result = s.left(d.getLength());
                }
                when else {
                    throw new OverrideException(d.getLabel() + ' cannot be set from a review finding.');
                }
            }
        } catch (OverrideException e) {
            throw e;
        } catch (Exception e) {
            throw new OverrideException('"' + s + '" is not a valid ' + d.getLabel() + ' (' + t.name().toLowerCase() + ').');
        }
        return result;
    }
}
