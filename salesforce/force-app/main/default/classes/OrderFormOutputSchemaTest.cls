@isTest
private class OrderFormOutputSchemaTest {

    // Every object: all properties required, nothing else allowed; no unions anywhere.
    private static void walk(Object node, List<String> problems, String path) {
        if (node instanceof Map<String, Object>) {
            Map<String, Object> m = (Map<String, Object>) node;
            if (m.containsKey('anyOf') || m.containsKey('oneOf')) problems.add(path + ': union');
            if (m.get('type') instanceof List<Object>) problems.add(path + ': type list');
            if (m.get('type') == 'object') {
                Map<String, Object> props = (Map<String, Object>) m.get('properties');
                List<Object> required = (List<Object>) m.get('required');
                if (m.get('additionalProperties') != false) problems.add(path + ': additionalProperties');
                if (required == null || required.size() != props.size()) problems.add(path + ': optional properties');
                for (String k : props.keySet()) walk(props.get(k), problems, path + '.' + k);
            }
            if (m.get('type') == 'array') walk(m.get('items'), problems, path + '[]');
        }
    }

    @isTest
    static void schema_fitsTheStructuredOutputLimits() {
        Map<String, Object> schema = OrderFormOutputSchema.schema();
        // Round-trip as the API sees it.
        schema = (Map<String, Object>) JSON.deserializeUntyped(JSON.serialize(schema));
        List<String> problems = new List<String>();
        walk(schema, problems, '$');
        System.assert(problems.isEmpty(), String.join(problems, '\n'));

        Map<String, Object> props = (Map<String, Object>) schema.get('properties');
        Set<String> expected = new Set<String>(OrderFormExtractionJob.promptSchemaKeys());
        expected.add(OrderFormOutputSchema.FORMAT_KEY);
        expected.add(OrderFormOutputSchema.SUBPROCESSOR_NOTE_KEY);
        System.assertEquals(expected, props.keySet(), 'one property per prompt key, plus the format tag and the subprocessor note');

        Map<String, Object> type = (Map<String, Object>) props.get('Type');
        List<Object> typeValues = (List<Object>) type.get('enum');
        System.assert(typeValues.contains('Pilot') && typeValues.contains(''), typeValues);
        List<Object> freeTier = (List<Object>) ((Map<String, Object>) props.get('Free_Tier_Retained')).get('enum');
        System.assert(!freeTier.contains(''), 'no blank where the prompt does not allow null: ' + freeTier);
        System.assertEquals('string', ((Map<String, Object>) props.get('Contract_Length_Months')).get('type'));
        System.assertEquals('boolean', ((Map<String, Object>) props.get('_is_amendment')).get('type'));
        System.assertEquals(new List<Object>{ 'true', 'false', '' }, ((Map<String, Object>) props.get('ELA')).get('enum'));
        System.assertEquals('array', ((Map<String, Object>) props.get('Extract_Evidence')).get('type'));
        System.debug('Schema: ' + props.size() + ' properties, ' + JSON.serialize(schema).length() + ' characters.');
    }

    @isTest
    static void kinds() {
        System.assertEquals('number', OrderFormOutputSchema.kindOf('number | null'));
        System.assertEquals('number', OrderFormOutputSchema.kindOf('"number - ONLY if a term length is written" | null'));
        System.assertEquals('bool', OrderFormOutputSchema.kindOf('boolean | null'));
        System.assertEquals('boolean', OrderFormOutputSchema.kindOf('boolean'));
        System.assertEquals('enum', OrderFormOutputSchema.kindOf('"Yes" | "No" | "Not specified"'));
        System.assertEquals('text', OrderFormOutputSchema.kindOf('"YYYY-MM-DD" | null'));
        System.assertEquals('text', OrderFormOutputSchema.kindOf('"that contact\'s phone number, as written" | null'));
    }

    @isTest
    static void normalize_backToTheUsualShape() {
        Map<String, String> kinds = new Map<String, String>{
            'License_Fees' => 'number', 'Seat_Licenses' => 'number', 'ELA' => 'bool', 'Paid_Trial' => 'bool',
            'Type' => 'enum', 'Renewal_Terms' => 'enum', 'Special_Terms' => 'text', 'Contract_Start_Date' => 'text'
        };
        Map<String, Object> reply = (Map<String, Object>) JSON.deserializeUntyped(JSON.serialize(new Map<String, Object>{
            '_format' => 'structured-v1',
            '_is_amendment' => false,
            'License_Fees' => '$345,000',
            'Seat_Licenses' => '230',
            'ELA' => 'false',
            'Paid_Trial' => '',
            'Type' => 'New Business',
            'Renewal_Terms' => '',
            'Special_Terms' => '',
            'Contract_Start_Date' => '2026-12-15',
            'Documents' => new List<Object>{ new Map<String, Object>{ 'file' => 'FILE 1', 'group' => 'Current',
                'class' => 'Order Form', 'components' => new List<Object>{ 'Order Form' } } },
            'Ramp_Schedule' => new List<Object>(),
            'Line_Items' => new List<Object>{ new Map<String, Object>{ 'product' => 'Paid Credits', 'label' => 'Credit Commitment',
                'quantity' => '34564765', 'unit_price' => '', 'amount' => '628,450', 'basis' => 'Term', 'period' => 'contract',
                'change' => '', 'credits_per_seat' => '', 'quote' => 'Credit Commitment: USD $628,450' } },
            'Sub_Processor_List' => new List<Object>(),
            'Sub_Processor_List_Note' => 'By reference: https://rogo.ai/subprocessors',
            'Issues' => new List<Object>{ new Map<String, Object>{ 'kind' => 'enum_gap', 'field' => 'Renewal_Terms',
                'stated' => '45 days', 'note' => 'not an allowed value', 'files' => '' } },
            'Extract_Evidence' => new List<Object>{
                new Map<String, Object>{ 'field' => 'License_Fees', 'clause' => 'Fees', 'quote' => 'USD $345,000 per year', 'note' => '' },
                new Map<String, Object>{ 'field' => 'License_Fees', 'clause' => 'dup', 'quote' => 'ignored', 'note' => '' }
            }
        }));
        System.assert(OrderFormOutputSchema.isStructured(reply));
        Map<String, Object> out = OrderFormOutputSchema.normalize(reply, kinds);

        System.assert(!out.containsKey('_format') && !out.containsKey('Sub_Processor_List_Note'), out.keySet());
        System.assert((Decimal) out.get('License_Fees') == 345000, out.get('License_Fees'));
        System.assert((Decimal) out.get('Seat_Licenses') == 230, out.get('Seat_Licenses'));
        System.assertEquals(false, out.get('ELA'));
        System.assertEquals(null, out.get('Paid_Trial'));
        System.assertEquals('New Business', out.get('Type'));
        System.assertEquals(null, out.get('Renewal_Terms'));
        System.assertEquals(null, out.get('Special_Terms'));
        System.assertEquals('2026-12-15', out.get('Contract_Start_Date'));
        System.assertEquals(false, out.get('_is_amendment'));
        System.assertEquals(null, out.get('Ramp_Schedule'), 'an empty list is null, as before');
        Map<String, Object> line = (Map<String, Object>) ((List<Object>) out.get('Line_Items'))[0];
        System.assert((Decimal) line.get('amount') == 628450, line.get('amount'));
        System.assert((Decimal) line.get('quantity') == 34564765, line.get('quantity'));
        System.assertEquals(null, line.get('unit_price'));
        System.assertEquals(null, line.get('change'));
        System.assertEquals('By reference: https://rogo.ai/subprocessors', out.get('Sub_Processor_List'));
        Map<String, Object> issue = (Map<String, Object>) ((List<Object>) out.get('Issues'))[0];
        System.assertEquals(null, issue.get('files'));
        Map<String, Object> evidence = (Map<String, Object>) out.get('Extract_Evidence');
        Map<String, Object> fees = (Map<String, Object>) evidence.get('License_Fees');
        System.assertEquals('Fees', fees.get('clause'), 'the first entry for a field wins');
        System.assert(!fees.containsKey('note'), 'blank parts are left out');

        // A named list wins over the note.
        reply.put('Sub_Processor_List', new List<Object>{ new Map<String, Object>{ 'name' => 'AWS', 'scope' => '', 'is_ai' => 'false' } });
        out = OrderFormOutputSchema.normalize(reply, kinds);
        Map<String, Object> aws = (Map<String, Object>) ((List<Object>) out.get('Sub_Processor_List'))[0];
        System.assertEquals(false, aws.get('is_ai'));
        System.assertEquals(null, aws.get('scope'));
    }

    @isTest
    static void normalize_leavesAFreeJsonReplyAlone() {
        Map<String, Object> legacy = new Map<String, Object>{ 'Type' => 'Upsell', 'License_Fees' => 100 };
        System.assert(!OrderFormOutputSchema.isStructured(legacy));
        System.assertEquals(legacy, OrderFormOutputSchema.normalize(legacy));
    }

    public class WarmMock implements HttpCalloutMock {
        public String body;
        public HttpResponse respond(HttpRequest req) {
            body = req.getBody();
            HttpResponse r = new HttpResponse();
            r.setStatusCode(200);
            r.setBody('{"type":"message","content":[{"type":"text","text":"{}"}],"stop_reason":"max_tokens"}');
            return r;
        }
    }

    @isTest
    static void warmUp_sendsTheSchema() {
        WarmMock mock = new WarmMock();
        Test.setMock(HttpCalloutMock.class, mock);
        Test.startTest();
        System.enqueueJob(new OrderFormSchemaWarmJob());
        Test.stopTest();
        System.assert(mock.body.contains('"json_schema"') && mock.body.contains('structured-v1'), mock.body.left(300));
        System.assert(mock.body.contains('"max_tokens":16'), mock.body.left(300));
    }
}
