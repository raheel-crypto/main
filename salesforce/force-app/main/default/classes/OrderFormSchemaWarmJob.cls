/**
 * Keeps the extraction's structured-output schema compiled. Anthropic compiles a
 * new schema on its first use (extra seconds on that call) and keeps it for 24
 * hours from the last use; an extraction runs against Salesforce's 120-second
 * callout limit, so the hourly job (OrderFormScheduledWork) sends one tiny
 * request with the schema while Extraction_Structured_Output__c is on - a few
 * dozen tokens.
 */
public with sharing class OrderFormSchemaWarmJob implements Queueable, Database.AllowsCallouts {

    public void execute(QueueableContext ctx) {
        warm();
    }

    public static Integer warm() {
        String body = JSON.serialize(new Map<String, Object>{
            'model' => OrderFormExtractionJob.modelName(),
            'max_tokens' => 16,
            'thinking' => new Map<String, Object>{ 'type' => 'disabled' },
            'messages' => new List<Object>{
                new Map<String, Object>{ 'role' => 'user', 'content' => 'Schema warm-up: no documents. Reply with the format only.' }
            },
            'output_config' => new Map<String, Object>{
                'format' => new Map<String, Object>{ 'type' => 'json_schema', 'schema' => OrderFormOutputSchema.schema() }
            }
        });
        try {
            HttpResponse r = OrderFormExtractionJob.callAnthropic(body, null, 100000);
            if (r.getStatusCode() != 200) {
                System.debug(LoggingLevel.ERROR, 'Schema warm-up: HTTP ' + r.getStatusCode() + ' ' + r.getBody().left(500));
            }
            return r.getStatusCode();
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Schema warm-up failed: ' + e.getMessage());
            return null;
        }
    }
}
