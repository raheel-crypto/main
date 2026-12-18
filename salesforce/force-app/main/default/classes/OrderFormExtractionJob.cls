public with sharing class OrderFormExtractionJob implements Queueable, Database.AllowsCallouts {

    @TestVisible private static final String NAMED_CRED = 'callout:Anthropic_Claude';
    // Sonnet 5: newer generation and cheaper than Sonnet 4.6 ($2/$10 vs $3/$15
    // per MTok). Extraction is a scan-and-pull workload, so a newer-gen model at
    // lower cost is the right tier (Opus is overkill; Haiku under-judges the
    // strictest-gate roll-up). The callout sends no prefill/budget_tokens/thinking,
    // so this is a clean model swap. NOTE: Sonnet 5 runs adaptive thinking by
    // default; validated on the SG/Macquarie/WF/BofA set before fleet-wide use.
    @TestVisible private static final String MODEL = 'claude-sonnet-5';
    // v2 gate spec adds ~21 fields plus an Extract_Evidence JSON object, so the
    // response JSON roughly doubled. 4096 was truncating output on rich contracts.
    // Dec 2026: with the cancellation and usage terms (Nov 2026) the largest deals
    // (TD's CIB expansion, Wells Fargo's renewals) ran past 8192 and stopped
    // mid-JSON. A call writing 8192 tokens took under a minute, so 16000 still
    // fits one call in Salesforce's 120-second callout limit.
    @TestVisible private static final Integer MAX_TOKENS = 16000;
    @TestVisible private static final String PROMPT_RESOURCE = 'OrderFormPrompt';
    // Oct 14 2026: the ramp schedule / free credits / credit commit fee keys live
    // in a second resource appended at load time, so the production prompt stays
    // byte-identical and the addendum can be deployed and reverted on its own.
    @TestVisible private static final String PROMPT_ADDENDUM_RESOURCE = 'OrderFormPromptAddendum';
    @TestVisible private static final String FOLDED_ADDENDUM_KEY = '"Ramp_Schedule"';
    @TestVisible private static final Integer RAW_RESPONSE_LIMIT = 131072;
    @TestVisible private static final Integer EXTRACTED_JSON_LIMIT = 32768;
    @TestVisible private static final Integer ERROR_MESSAGE_LIMIT = 32768;
    @TestVisible private static final Integer FILE_NAME_LIMIT = 255;
    @TestVisible private static final Integer DOC_ID_LIMIT = 255;
    // Files are chosen from metadata (ContentSize) and each one's bytes are
    // loaded, base64-encoded and released one at a time, so peak heap is the
    // encoded files plus the joined request body that repeats them (~2.7x the
    // raw bytes). The old path held every raw blob, every encoded copy and the
    // serialized body at once (~3.7x), which capped it at 3MB; 4MB now peaks no
    // higher than 3MB did. Async heap ceiling is 12MB. A runtime check against
    // the live heap (see encodeWithinHeap) is the backstop: a file that would
    // not fit is dropped and recorded instead of hitting the uncatchable limit.
    @TestVisible private static final Integer MAX_TOTAL_PDF_BYTES = 4 * 1024 * 1024;
    @TestVisible private static final Integer MAX_PER_FILE_BYTES = 4 * 1024 * 1024;
    // Headroom kept free at the peak for the response, parsing and the row.
    @TestVisible private static final Integer HEAP_RESERVE_BYTES = 750000;
    // Request text around the files beyond the system prompt (deal context,
    // labels, JSON framing) - generous so the heap projection stays safe.
    @TestVisible private static final Integer SKELETON_SLACK_CHARS = 20000;
    // Tests lower this to exercise the drop path; null = the real heap limit.
    @TestVisible private static Integer heapLimitOverride;

    private final Id opportunityId;
    private final List<Id> contentDocumentIds;

    public OrderFormExtractionJob(Id opportunityId, List<Id> contentDocumentIds) {
        this.opportunityId = opportunityId;
        this.contentDocumentIds = contentDocumentIds == null ? new List<Id>() : contentDocumentIds;
    }

    public void execute(QueueableContext ctx) {
        runOnce(opportunityId, contentDocumentIds);
    }

    /**
     * Insert one extraction row for this Opp + docs. Use when caller only
     * needs to extract one Opp in the current transaction. For multi-Opp
     * paths (batch backfill), call buildExtraction(...) per Opp first, then
     * bulk-insert at the end to keep callouts and DML in separate phases.
     */
    public static void runOnce(Id opportunityId, List<Id> contentDocumentIds) {
        Order_Form_Extraction__c row = buildExtraction(opportunityId, contentDocumentIds);
        try {
            OrderFormVersioning.insertWithVersioning(new List<Order_Form_Extraction__c>{ row });
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Failed to insert extraction row: ' + e.getMessage());
        }
        splitRenewalUpsellPairs(new Set<Id>{ opportunityId });
    }

    // A renewal and an upsell sold together: the expansion counts on the upsell
    // (RenewalUpsellSplit). Never blocks the extraction itself.
    public static void splitRenewalUpsellPairs(Set<Id> oppIds) {
        try {
            RenewalUpsellSplit.applyForOpportunities(oppIds);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Renewal + upsell split failed: ' + e.getMessage());
        }
    }

    /**
     * Build a populated Order_Form_Extraction__c row in memory by doing the
     * Anthropic callout and parsing the result. NO DML - caller is
     * responsible for inserting the returned row. Required for batch paths
     * that process multiple Opps per transaction (no DML between callouts).
     */
    public static Order_Form_Extraction__c buildExtraction(Id opportunityId, List<Id> contentDocumentIds) {
        List<Id> docIds = contentDocumentIds == null ? new List<Id>() : contentDocumentIds;
        // Metadata only - file bytes are loaded one file at a time later.
        Map<Id, ContentVersion> versionByDocId = loadLatestVersionsByDoc(docIds);
        Opportunity parentOpp = loadParentOpp(opportunityId);

        Order_Form_Extraction__c row = new Order_Form_Extraction__c(
            Opportunity__c = opportunityId,
            Content_Document_Id__c = truncate(joinIds(docIds), DOC_ID_LIMIT),
            File_Name__c = truncate(joinFileNames(versionByDocId, docIds), FILE_NAME_LIMIT),
            Extracted_At__c = System.now(),
            Model__c = MODEL
        );

        try {
            // Rank the usable files and pick what fits the size budget (from
            // metadata - no file bytes loaded yet).
            List<RankedDoc> chosen = new List<RankedDoc>();
            List<String> skipped = new List<String>();
            classifyFilesBySource(docIds, versionByDocId, opportunityId,
                parentOpp == null ? null : parentOpp.Base_Opportunity__c,
                chosen, skipped);

            // Split the files actually sent by source so Claude can be told which
            // are the CURRENT deal and which are PARENT CONTRACT context. The
            // body build can still drop a file if the live heap is short.
            List<ContentVersion> currentFiles = new List<ContentVersion>();
            List<ContentVersion> baseFiles = new List<ContentVersion>();
            String body = chosen.isEmpty() ? null
                : buildRequestBody(chosen, opportunityId, parentOpp, currentFiles, baseFiles, skipped);
            if (body != null && structuredOn()) row.Model__c = (MODEL + ' (structured)').left(80);

            // Flag the row whenever any file was excluded (unsupported type, over
            // the per-file cap, or dropped for the size/heap budget) so a possibly
            // incomplete extraction - e.g. a null Sub_Processor_List__c because
            // the DPA got dropped - is queryable, not buried in Error_Message__c.
            row.Docs_Dropped__c = !skipped.isEmpty();

            if (body == null) {
                row.Extraction_Status__c = 'No Document';
                row.Error_Message__c = skipped.isEmpty()
                    ? 'No ContentVersion data found for the supplied ContentDocument Ids.'
                    : truncate('No usable files. Skipped: ' + String.join(skipped, ', '), ERROR_MESSAGE_LIMIT);
                return row;
            }

            HttpResponse resp = callAnthropic(body);
            row.HTTP_Status_Code__c = resp.getStatusCode();
            row.Raw_Response__c = truncate(resp.getBody(), RAW_RESPONSE_LIMIT);

            if (resp.getStatusCode() < 200 || resp.getStatusCode() >= 300) {
                row.Extraction_Status__c = 'API Failed';
                row.Error_Message__c = truncate('HTTP ' + resp.getStatusCode() + ': ' + resp.getBody(), ERROR_MESSAGE_LIMIT);
                return row;
            }

            Map<String, Object> extracted;
            try {
                extracted = parseAssistantJson(resp.getBody());
            } catch (Exception e) {
                // Cut off at the output limit: the JSON is incomplete, and the same
                // request stops in the same place, so a retry only doubles the cost
                // and the callout time.
                if (stopReason(resp.getBody()) == 'max_tokens') {
                    row.Extraction_Status__c = 'Parse Failed';
                    row.Error_Message__c = truncate('The reply was cut off at the ' + MAX_TOKENS
                        + '-token output limit (stop_reason max_tokens), so its JSON is incomplete. Not retried: '
                        + 'the same request stops in the same place. ' + e.getMessage(), ERROR_MESSAGE_LIMIT);
                    return row;
                }
                // The model occasionally emits a single malformed-JSON character
                // on a complex doc (e.g. a semicolon joining two strings inside an
                // evidence quote), which fails the whole row even though the
                // content is fine. Re-issue the same request once - a fresh
                // generation almost always returns valid JSON. Reuses the already
                // built body, so no VersionData reload.
                try {
                    HttpResponse retryResp = callAnthropic(body);
                    row.HTTP_Status_Code__c = retryResp.getStatusCode();
                    row.Raw_Response__c = truncate(retryResp.getBody(), RAW_RESPONSE_LIMIT);
                    if (retryResp.getStatusCode() < 200 || retryResp.getStatusCode() >= 300) {
                        row.Extraction_Status__c = 'API Failed';
                        row.Error_Message__c = truncate('Retry HTTP ' + retryResp.getStatusCode() + ': ' + retryResp.getBody(), ERROR_MESSAGE_LIMIT);
                        return row;
                    }
                    extracted = parseAssistantJson(retryResp.getBody());
                } catch (Exception e2) {
                    row.Extraction_Status__c = 'Parse Failed';
                    row.Error_Message__c = truncate('Parse failed on original and retry. ' + e2.getMessage() + '\n' + e2.getStackTraceString(), ERROR_MESSAGE_LIMIT);
                    return row;
                }
            }

            row.Extracted_JSON__c = truncate(JSON.serializePretty(extracted), EXTRACTED_JSON_LIMIT);
            finishRow(row, extracted, parentOpp, currentFiles.size(), skipped);
            return row;

        } catch (Exception e) {
            row.Extraction_Status__c = 'API Failed';
            row.Error_Message__c = truncate(e.getMessage() + '\n' + e.getStackTraceString(), ERROR_MESSAGE_LIMIT);
            return row;
        }
    }

    /**
     * Build a row from an Anthropic Messages response obtained OUTSIDE Apex - for
     * documents too large for the Apex heap, extracted by the local large-doc script.
     * No callout and NO VersionData load here (so the file size is irrelevant);
     * it reuses the exact same parsing + field mapping as buildExtraction, so the
     * resulting row is identical to an in-platform one. Caller inserts it.
     */
    public static Order_Form_Extraction__c buildFromResponseBody(
            Id opportunityId, List<Id> contentDocumentIds, String responseBody) {
        List<Id> docIds = contentDocumentIds == null ? new List<Id>() : contentDocumentIds;
        Opportunity parentOpp = loadParentOpp(opportunityId);

        // Titles only - never select VersionData (would blow heap on a big file).
        List<String> names = new List<String>();
        if (!docIds.isEmpty()) {
            Map<Id, String> titleByDoc = new Map<Id, String>();
            for (ContentVersion cv : [
                SELECT ContentDocumentId, Title FROM ContentVersion
                WHERE ContentDocumentId IN :docIds AND IsLatest = true
            ]) {
                titleByDoc.put(cv.ContentDocumentId, cv.Title);
            }
            for (Id d : docIds) if (titleByDoc.containsKey(d)) names.add(titleByDoc.get(d));
        }

        Order_Form_Extraction__c row = new Order_Form_Extraction__c(
            Opportunity__c = opportunityId,
            Content_Document_Id__c = truncate(joinIds(docIds), DOC_ID_LIMIT),
            File_Name__c = truncate(String.join(names, '; '), FILE_NAME_LIMIT),
            Extracted_At__c = System.now(),
            Model__c = MODEL
        );
        row.Raw_Response__c = truncate(responseBody, RAW_RESPONSE_LIMIT);

        try {
            Map<String, Object> extracted = parseAssistantJson(responseBody);
            row.Extracted_JSON__c = truncate(JSON.serializePretty(extracted), EXTRACTED_JSON_LIMIT);
            // The off-platform job may run a different model than MODEL; record
            // the one that actually produced this response.
            String served = responseModel(responseBody);
            if (String.isNotBlank(served)) row.Model__c = served;
            // File groups are not known here (the local script sends one group).
            finishRow(row, extracted, parentOpp, null, new List<String>());
        } catch (Exception e) {
            row.Extraction_Status__c = 'Parse Failed';
            row.Error_Message__c = truncate(e.getMessage() + '\n' + e.getStackTraceString(), ERROR_MESSAGE_LIMIT);
        }
        return row;
    }

    // ===== Focused re-reads (field backfills such as CreditRolloverBackfillBatch) =====

    /**
     * Ask the model about a deal's files with a focused system prompt: the same
     * file choice, deal context and file labels as buildExtraction. Returns the
     * reply's JSON object, or null when no file could be sent or the reply was
     * unusable; skippedOut lists the files left out. A callout, NO DML.
     */
    public static Map<String, Object> readWithPrompt(Id opportunityId, List<Id> contentDocumentIds,
                                                     String systemPrompt, List<String> skippedOut) {
        List<Id> docIds = contentDocumentIds == null ? new List<Id>() : contentDocumentIds;
        Map<Id, ContentVersion> versionByDocId = loadLatestVersionsByDoc(docIds);
        Opportunity parentOpp = loadParentOpp(opportunityId);
        List<RankedDoc> chosen = new List<RankedDoc>();
        classifyFilesBySource(docIds, versionByDocId, opportunityId,
            parentOpp == null ? null : parentOpp.Base_Opportunity__c, chosen, skippedOut);
        if (chosen.isEmpty()) return null;
        String body = buildRequestBody(chosen, opportunityId, parentOpp, new List<ContentVersion>(),
            new List<ContentVersion>(), skippedOut, systemPrompt);
        if (body == null) return null;
        HttpResponse resp = callAnthropic(body);
        if (resp.getStatusCode() < 200 || resp.getStatusCode() >= 300) return null;
        try {
            return parseAssistantJson(resp.getBody());
        } catch (Exception e) {
            return null;
        }
    }

    // ===== Reviewer support (OrderFormReviewer) =====

    /** What the reviewer request carried: the body, and the files sent / left out. */
    public class SourceRequest {
        public String body;
        public List<String> sentLabels = new List<String>();
        public List<String> sentTitles = new List<String>();
        public List<Boolean> sentIsCurrent = new List<Boolean>();
        public List<Id> sentVersionIds = new List<Id>();
        public List<String> skipped = new List<String>();
        public Integer currentCount = 0;
        public Integer parentCount = 0;
    }

    /**
     * A request over the deal's files chosen and labelled exactly as extraction
     * does (classifyFilesBySource, the heap-safe encoder, FILE n (CURRENT DEAL /
     * PARENT CONTEXT) labels), with the caller's shell, extra blocks and final
     * instruction. The original PDFs / images are sent, not extracted text. No callout.
     */
    public static SourceRequest buildSourceRequest(Id opportunityId, List<Id> contentDocumentIds,
            Map<String, Object> shell, List<Object> extraBlocks, String finalInstruction) {
        SourceRequest out = new SourceRequest();
        List<Id> docIds = contentDocumentIds == null ? new List<Id>() : contentDocumentIds;
        Map<Id, ContentVersion> versionByDocId = loadLatestVersionsByDoc(docIds);
        Opportunity parentOpp = loadParentOpp(opportunityId);
        List<RankedDoc> chosen = new List<RankedDoc>();
        classifyFilesBySource(docIds, versionByDocId, opportunityId,
            parentOpp == null ? null : parentOpp.Base_Opportunity__c, chosen, out.skipped);
        if (chosen.isEmpty()) return out;
        List<ContentVersion> cur = new List<ContentVersion>();
        List<ContentVersion> base = new List<ContentVersion>();
        out.body = assembleBody(chosen, opportunityId, parentOpp, cur, base, out.skipped, shell, extraBlocks,
            finalInstruction);
        Integer n = 0;
        for (ContentVersion cv : cur) {
            n++;
            out.sentLabels.add(fileLabel(n, true, cv.Title));
            out.sentTitles.add(cv.Title);
            out.sentIsCurrent.add(true);
            out.sentVersionIds.add(cv.Id);
        }
        for (ContentVersion cv : base) {
            n++;
            out.sentLabels.add(fileLabel(n, false, cv.Title));
            out.sentTitles.add(cv.Title);
            out.sentIsCurrent.add(false);
            out.sentVersionIds.add(cv.Id);
        }
        out.currentCount = cur.size();
        out.parentCount = base.size();
        return out;
    }

    /** The extraction prompt as sent (the field definitions the reviewer reuses). */
    public static String extractionPrompt() {
        return loadPrompt();
    }

    /** The keys of the prompt's JSON SCHEMA block, in order - the one authoritative key list. */
    public static List<String> promptSchemaKeys() {
        String prompt = loadPrompt();
        List<String> keys = new List<String>();
        Integer start = prompt.indexOf('JSON SCHEMA');
        if (start < 0) return keys;
        Integer open = prompt.indexOf('\n{', start);
        Integer close = prompt.indexOf('\n}', open + 1);
        if (open < 0 || close < 0) return keys;
        Matcher m = Pattern.compile('(?m)^  "([A-Za-z_]+)":').matcher(prompt.substring(open, close));
        while (m.find()) keys.add(m.group(1));
        return keys;
    }

    /** The assistant JSON of a Messages reply (text blocks; tolerant of prose / fences). */
    public static Map<String, Object> replyJson(String responseBody) {
        return parseAssistantJson(responseBody);
    }

    /** The extraction's own reading of a stored reply, rebuilt with the current code - no callout, no DML. */
    public static Order_Form_Extraction__c rebuildFromReply(Id opportunityId, List<Id> contentDocumentIds,
                                                            String responseBody) {
        return buildFromResponseBody(opportunityId, contentDocumentIds, responseBody);
    }

    /** The non-renewal notice period a renewal clause states, in days (null when none). */
    public static Integer statedNonRenewalDays(String quote) {
        return nonRenewalNoticeDays(quote);
    }

    /** One section of the extraction prompt ("CREDIT ROLLOVER"), heading included, so a focused read uses the same rules. */
    public static String promptSection(String heading) {
        String prompt = loadPrompt();
        Integer start = prompt.indexOf('\n' + heading + ':\n');
        if (start < 0) throw new OrderFormException('Prompt section "' + heading + '" not found.');
        Integer stop = prompt.indexOf('\n\n', start + 1);
        return (stop < 0 ? prompt.substring(start) : prompt.substring(start, stop)).trim();
    }

    /** One key's line of the prompt's JSON schema ("Line_Items"), so a focused read asks for the same shape. */
    public static String promptSchemaLine(String key) {
        String prompt = loadPrompt();
        Integer start = prompt.indexOf('\n  "' + key + '":');
        if (start < 0) throw new OrderFormException('Prompt schema key "' + key + '" not found.');
        Integer stop = prompt.indexOf('\n', start + 1);
        return (stop < 0 ? prompt.substring(start) : prompt.substring(start, stop)).trim().removeEnd(',');
    }

    /** The credit rollover fields for this extraction from a reply, checked as in a full read (populateCreditRollover). */
    public static Order_Form_Extraction__c creditRolloverFrom(Id extractionId, Map<String, Object> reply) {
        Order_Form_Extraction__c row = new Order_Form_Extraction__c(Id = extractionId);
        populateCreditRollover(row, reply == null ? new Map<String, Object>() : reply,
            new Derivations(reply == null ? null : reply.get('Extract_Evidence')));
        return row;
    }

    @TestVisible
    private static Opportunity loadParentOpp(Id opportunityId) {
        if (opportunityId == null) return null;
        List<Opportunity> opps = [
            SELECT Id, Name, Type, CloseDate, CreatedDate, AccountId, Annual_Recurring_Revenue__c, ContractId,
                   Expected_Renewal__c,
                   Base_Opportunity__c,
                   Base_Opportunity__r.Name, Base_Opportunity__r.CloseDate,
                   Base_Opportunity__r.Annual_Recurring_Revenue__c, Base_Opportunity__r.ContractId
            FROM Opportunity WHERE Id = :opportunityId LIMIT 1
        ];
        return opps.isEmpty() ? null : opps[0];
    }

    @TestVisible
    private static void classifyFilesBySource(
        List<Id> docIds,
        Map<Id, ContentVersion> versionByDocId,
        Id currentOppId,
        Id baseOppId,
        List<RankedDoc> chosenOut,
        List<String> skippedOut
    ) {
        if (docIds == null || docIds.isEmpty()) return;

        // Look up which Opp each ContentDocument is linked to. A single doc
        // can be linked to multiple parents; prefer the current Opp.
        Map<Id, Id> sourceByDoc = new Map<Id, Id>();
        Set<Id> scopeEntityIds = new Set<Id>{ currentOppId };
        if (baseOppId != null) scopeEntityIds.add(baseOppId);

        for (ContentDocumentLink cdl : [
            SELECT ContentDocumentId, LinkedEntityId
            FROM ContentDocumentLink
            WHERE ContentDocumentId IN :docIds
              AND LinkedEntityId IN :scopeEntityIds
        ]) {
            // Prefer current Opp if a doc is linked to both.
            Id existing = sourceByDoc.get(cdl.ContentDocumentId);
            if (existing == currentOppId) continue;
            sourceByDoc.put(cdl.ContentDocumentId, cdl.LinkedEntityId);
        }

        // First pass: filter out unsupported types and files bigger than the
        // per-file cap, using ContentSize - no file bytes are loaded here.
        List<ContentVersion> candidates = new List<ContentVersion>();
        Set<Id> currentIds = new Set<Id>();
        Set<Id> seen = new Set<Id>();
        for (Id docId : docIds) {
            if (seen.contains(docId)) continue;
            seen.add(docId);
            ContentVersion cv = versionByDocId.get(docId);
            if (cv == null || cv.ContentSize == null || cv.ContentSize == 0) continue;
            if (getMediaType(cv) == null) {
                skippedOut.add(displayName(cv) + ' (unsupported: ' + cv.FileExtension + ')');
                continue;
            }
            if (cv.ContentSize > MAX_PER_FILE_BYTES) {
                skippedOut.add(displayName(cv) +
                    ' (too large: ' + cv.ContentSize + ' bytes; cap ' + MAX_PER_FILE_BYTES + ')');
                continue;
            }
            // Base only when linked to the base Opp (a doc on both counts as
            // current); unknown linkage defaults to "current deal".
            Id linkedTo = sourceByDoc.get(docId);
            if (baseOppId == null || linkedTo != baseOppId) currentIds.add(cv.Id);
            candidates.add(cv);
        }

        // An unsigned copy of a file that is also attached signed (billing's
        // "signed__" prefix, "Executed", "Countersigned") repeats it - rank it
        // with the incidental files so it is the first to go.
        Set<String> signedKeys = new Set<String>();
        for (ContentVersion cv : candidates) {
            if (isSignedCopy(cv.Title)) signedKeys.add(twinKey(cv.Title));
        }
        signedKeys.remove('');

        // Second pass: fit EVERY file (current + base) within MAX_TOTAL_PDF_BYTES,
        // most extraction-relevant first (see dropPriority). Whatever does not
        // fit is dropped and recorded (Docs_Dropped__c flags it).
        List<RankedDoc> ordered = new List<RankedDoc>();
        for (ContentVersion cv : candidates) {
            Integer rank = docRelevanceRank(cv);
            if (!isSignedCopy(cv.Title) && signedKeys.contains(twinKey(cv.Title))) rank = UNSIGNED_TWIN_RANK;
            Boolean isCurrent = currentIds.contains(cv.Id);
            ordered.add(new RankedDoc(dropPriority(rank, isCurrent), cv.ContentSize, cv, isCurrent));
        }
        ordered.sort();

        Integer usedBytes = 0;
        for (RankedDoc rd : ordered) {
            if (usedBytes + rd.size > MAX_TOTAL_PDF_BYTES) {
                skippedOut.add(displayName(rd.cv) +
                    ' (dropped to fit size budget: ' + rd.size + ' bytes would put the request over the ' +
                    MAX_TOTAL_PDF_BYTES + '-byte cap)');
                continue;
            }
            chosenOut.add(rd);
            usedBytes += rd.size;
        }
    }

    private static String displayName(ContentVersion cv) {
        return cv.Title == null ? String.valueOf(cv.Id) : cv.Title;
    }

    // Relevance of a file by its title. Lower = keep first. Compliance-relevant
    // docs (order form, DPA/subprocessor, MSA) rank ahead of incidental
    // attachments so, when we must drop something, an NDA/W-9/invoice goes
    // before a contract. Keyword-based and deliberately forgiving - it only
    // orders the drop queue, it does not decide what gets extracted.
    @TestVisible
    private static Integer docRelevanceRank(ContentVersion cv) {
        String t = (cv != null && cv.Title != null) ? cv.Title.toLowerCase() : '';
        if (t.contains('order form') || t.contains('order_form') || t.contains('orderform')
            || t.contains('order-form') || t.contains('customer agreement form')) {
            return 0; // commercial terms - usually the primary doc
        }
        if (t.contains('dpa') || t.contains('data processing') || t.contains('data protection')
            || t.contains('subprocessor') || t.contains('sub-processor') || t.contains('sub processor')) {
            return 1; // data-protection / subprocessor text - compliance critical
        }
        if (t.contains('invoice') || t.contains('receipt') || t.contains('remittance')) {
            return 8; // billing paperwork - checked before "subscription" below
        }
        if (t.contains('msa') || t.contains('mssa') || t.contains('master') || t.contains('agreement')
            || t.contains('schedule') || t.contains('addendum') || t.contains('rider')
            || t.contains('amendment') || t.contains('saas') || t.contains('subscription')) {
            return 2; // master / services / subscription agreements and riders
        }
        if (t.contains('nda') || t.contains('non-disclosure') || t.contains('nondisclosure')
            || t.contains('w-9') || t.contains('w9') || t.contains('coi') || t.contains('insurance')
            || t.contains('logo') || t.contains('certificate')) {
            return 9; // incidental - drop these first
        }
        return 5; // unknown - middle priority
    }

    @TestVisible private static final Integer UNSIGNED_TWIN_RANK = 9;

    // Drop order across both groups. Current-deal files keep their relevance
    // order. The base deal's contracts (order form, DPA, MSA - they still govern
    // an amendment) come next, ahead of the current deal's invoices, NDAs and
    // duplicate copies, but behind its unknown-titled files, which are often the
    // real order form under a customer-specific name. Other base files go last.
    @TestVisible
    private static Integer dropPriority(Integer rank, Boolean isCurrent) {
        if (isCurrent) return rank * 10;
        return rank <= 2 ? 60 + rank : 90 + rank;
    }

    private static final Pattern SIGNED_MARK =
        Pattern.compile('(^|[^a-z])(executed|countersigned|signed)([^a-z]|$)');
    private static final String TWIN_NOISE =
        'complete[ _]with[ _]docusign|docusign|fully[ _-]?executed|countersigned|executed|signed|\\(\\d+\\)';

    @TestVisible
    private static Boolean isSignedCopy(String title) {
        if (title == null) return false;
        String t = title.toLowerCase();
        return t.startsWith('signed__') || SIGNED_MARK.matcher(t).find();
    }

    // Title with signing markers, copy counters and punctuation removed, so
    // "signed__Rogo Order Form - Acme (1)" and "Rogo_Order_Form_-_Acme" match.
    @TestVisible
    private static String twinKey(String title) {
        if (title == null) return '';
        String t = title.toLowerCase().removeStart('signed__');
        return t.replaceAll(TWIN_NOISE, '').replaceAll('[^a-z0-9]', '');
    }

    // Sortable wrapper: drop priority first, then size ascending so smaller
    // files of equal priority pack in first.
    @TestVisible
    private class RankedDoc implements Comparable {
        public Integer rank;
        public Integer size;
        public ContentVersion cv;
        public Boolean isCurrent;
        RankedDoc(Integer rank, Integer size, ContentVersion cv, Boolean isCurrent) {
            this.rank = rank;
            this.size = size;
            this.cv = cv;
            this.isCurrent = isCurrent;
        }
        public Integer compareTo(Object o) {
            RankedDoc other = (RankedDoc) o;
            if (this.rank != other.rank) return this.rank < other.rank ? -1 : 1;
            if (this.size != other.size) return this.size < other.size ? -1 : 1;
            return 0;
        }
    }

    @TestVisible
    private static void overrideTypeFromOpp(Order_Form_Extraction__c row, Opportunity parentOpp) {
        // On entry Type__c holds the model's reading of the paper (mapType).
        // Keep it in Model_Type__c, so the paper's reading can be compared with
        // the Opp's Type; the raw value also stays in Extracted_JSON__c.
        String paper = row.Type__c;
        row.Model_Type__c = paper;
        if (parentOpp == null || String.isBlank(parentOpp.Type)) return;
        // The override is for the renewal-versus-upsell ambiguity (a renewal that
        // adds seats reads like an upsell), where the Opp's Type - set
        // deliberately by the Opp flows - decides. A pilot is not ambiguous
        // ("Pilot Period", "Pilot Fee", a paid trial, a pilot period that does
        // not auto-renew), so a Pilot reading stands, and on a Pilot Opp the
        // paper's reading stands. With no reading, the Opp's Type is used.
        if (String.isNotBlank(paper) && (paper == 'Pilot' || parentOpp.Type == 'Pilot')) return;
        row.Type__c = parentOpp.Type;
    }

    @TestVisible
    private static Map<Id, ContentVersion> loadLatestVersionsByDoc(List<Id> contentDocumentIds) {
        Map<Id, ContentVersion> byDoc = new Map<Id, ContentVersion>();
        if (contentDocumentIds == null || contentDocumentIds.isEmpty()) return byDoc;
        for (ContentVersion cv : [
            SELECT Id, ContentDocumentId, ContentSize, Title, PathOnClient, FileType, FileExtension
            FROM ContentVersion
            WHERE ContentDocumentId IN :contentDocumentIds AND IsLatest = true
        ]) {
            byDoc.put(cv.ContentDocumentId, cv);
        }
        return byDoc;
    }

    @TestVisible
    private static String buildDealContext(Id currentOppId, Opportunity parentOpp, Integer numCurrent, Integer numBase, String currentFileNames) {
        String name = (parentOpp != null && String.isNotBlank(parentOpp.Name)) ? parentOpp.Name : 'unknown';
        String type = (parentOpp != null && String.isNotBlank(parentOpp.Type)) ? parentOpp.Type : 'unspecified';
        String closeDate = (parentOpp != null && parentOpp.CloseDate != null) ? String.valueOf(parentOpp.CloseDate) : 'unknown';
        String baseName = (parentOpp != null && parentOpp.Base_Opportunity__r != null && String.isNotBlank(parentOpp.Base_Opportunity__r.Name))
            ? parentOpp.Base_Opportunity__r.Name : null;

        String s =
            'DEAL CONTEXT:\n' +
            'You are extracting the CURRENT deal below. Documents are split into two groups.\n' +
            '- Opportunity Name: ' + name + '\n' +
            '- Opportunity Type: ' + type + '\n' +
            '- Close Date: ' + closeDate + '\n' +
            '- Current-deal documents attached: ' + numCurrent + '\n' +
            '- Current-deal file name(s) (WEAK last-resort hint only - filenames are often wrong/stale and can name the wrong entity; never prefer over the document body): ' +
                (String.isBlank(currentFileNames) ? 'n/a' : currentFileNames) + '\n' +
            '- Parent-contract context documents attached: ' + numBase;
        if (baseName != null) s += ' (from base Opportunity "' + baseName + '")';
        // Nov 2026: the precedence rules live in the prompt (SOURCE PRECEDENCE, MULTI-DOCUMENT
        // GUIDANCE); this only says which deal it is. The old text also asked for "base ARR/seats
        // for incremental computation", which contradicted the prompt's no-arithmetic rule.
        s += '\n\nExtract THE CURRENT deal. Parent-contract documents are context only: never report their figures '
            + 'as the current deal\'s.';
        return s;
    }

    @TestVisible
    private static String fileLabel(Integer n, Boolean isCurrent, String title) {
        return 'FILE ' + n + ' (' + (isCurrent ? 'CURRENT DEAL' : 'PARENT CONTEXT') + '): '
            + (String.isBlank(title) ? 'untitled' : title);
    }

    // 'data' is a placeholder token; buildRequestBody splices the encoded file
    // (or a Word file's escaped text) in after serializing, so the file text is
    // never copied by JSON.serialize.
    private static Map<String, Object> makeFileBlock(ContentVersion cv, String data) {
        String mediaType = getMediaType(cv);
        if (mediaType == TEXT_MEDIA_TYPE) {
            return new Map<String, Object>{
                'type' => 'document',
                'source' => new Map<String, Object>{ 'type' => 'text', 'media_type' => mediaType, 'data' => data }
            };
        }
        String blockType = mediaType.startsWith('image/') ? 'image' : 'document';
        return new Map<String, Object>{
            'type' => blockType,
            'source' => new Map<String, Object>{
                'type' => 'base64',
                'media_type' => mediaType,
                'data' => data
            }
        };
    }

    @TestVisible
    private static Integer base64Length(Integer rawBytes) {
        return 4 * ((rawBytes + 2) / 3);
    }

    /**
     * Base64-encode the chosen files one at a time, most relevant first. Each
     * file's bytes are queried alone and released as soon as they are encoded,
     * so at most one raw file is in memory. Before loading a file, project the
     * heap at the final join (live heap now + this file's encoded text + the
     * joined body, which repeats every encoded file and the request text around
     * them) and skip the file if that would not leave HEAP_RESERVE_BYTES free -
     * a recorded drop instead of an uncatchable heap limit. Returns encoded
     * text by ContentVersion Id.
     */
    private static Map<Id, String> encodeWithinHeap(
            List<RankedDoc> chosen, Integer skeletonChars, List<String> skippedOut) {
        Map<Id, String> encodedById = new Map<Id, String>();
        Integer heapLimit = heapLimitOverride != null ? heapLimitOverride : Limits.getLimitHeapSize();
        Integer encodedChars = 0;
        for (RankedDoc rd : chosen) {
            Integer fileChars = base64Length(rd.size);
            Integer projected = Limits.getHeapSize() + fileChars
                + (encodedChars + fileChars + skeletonChars) + skeletonChars + HEAP_RESERVE_BYTES;
            if (projected > heapLimit) {
                skippedOut.add(displayName(rd.cv) + ' (dropped to fit memory: ' + rd.size +
                    ' bytes would need ~' + projected + ' of ' + heapLimit + ' heap bytes)');
                continue;
            }
            // One query per file (deals carry well under ten); keep clear of the
            // query limit anyway.
            if (Limits.getQueries() >= Limits.getLimitQueries() - 10) {
                skippedOut.add(displayName(rd.cv) + ' (dropped: query limit reached)');
                continue;
            }
            List<ContentVersion> rows = [SELECT VersionData FROM ContentVersion WHERE Id = :rd.cv.Id];
            if (rows.isEmpty() || rows[0].VersionData == null) continue;
            String data;
            if (getMediaType(rd.cv) == TEXT_MEDIA_TYPE) {
                data = wordText(rd.cv, rows[0].VersionData,
                    heapLimit - (encodedChars + 2 * skeletonChars) - HEAP_RESERVE_BYTES, skippedOut);
                if (data == null) continue;
            } else {
                data = EncodingUtil.base64Encode(rows[0].VersionData);
            }
            rows = null; // release the raw bytes before the next file loads
            encodedById.put(rd.cv.Id, data);
            encodedChars += data.length();
        }
        return encodedById;
    }

    /**
     * A Word file's text, JSON-escaped for splicing into the request (without
     * the quotes). roomBytes is the heap still free at the final join once the
     * files so far and the request text are counted; reading the body takes
     * about four times its size, and its text ends up in the body too. Null,
     * with the reason recorded, when the file cannot be read or does not fit.
     */
    private static String wordText(ContentVersion cv, Blob raw, Integer roomBytes, List<String> skippedOut) {
        String text;
        try {
            text = DocxText.read(raw, (roomBytes - Limits.getHeapSize()) / 5);
        } catch (DocxText.DocxException e) {
            skippedOut.add(displayName(cv) + ' (Word file ' + e.getMessage() + ')');
            return null;
        }
        if (String.isBlank(text)) {
            skippedOut.add(displayName(cv) + ' (Word file has no text)');
            return null;
        }
        String escaped = JSON.serialize(text);
        text = null;
        return escaped.substring(1, escaped.length() - 1);
    }

    @TestVisible private static final String TEXT_MEDIA_TYPE = 'text/plain';
    @TestVisible private static final String WORD_NOTE = '\n(Word file, sent as its text: images, signatures and '
        + 'e-signature stamps are not visible, and tracked changes are shown accepted.)';

    @TestVisible
    private static String getMediaType(ContentVersion cv) {
        String ext = cv.FileExtension;
        if (String.isBlank(ext) && cv.FileType != null) ext = cv.FileType;
        if (String.isBlank(ext) && String.isNotBlank(cv.PathOnClient) && cv.PathOnClient.contains('.')) {
            ext = cv.PathOnClient.substringAfterLast('.');
        }
        if (String.isBlank(ext)) return null;
        String e = ext.toLowerCase();
        if (e == 'pdf') return 'application/pdf';
        if (e == 'png') return 'image/png';
        if (e == 'jpg' || e == 'jpeg') return 'image/jpeg';
        if (e == 'gif') return 'image/gif';
        if (e == 'webp') return 'image/webp';
        // Word: sent as its text (DocxText) - Claude does not read .docx itself.
        if (e == 'docx') return TEXT_MEDIA_TYPE;
        return null;
    }

    private static String joinIds(List<Id> ids) {
        if (ids == null || ids.isEmpty()) return null;
        List<String> parts = new List<String>();
        for (Id id : ids) parts.add(String.valueOf(id));
        return String.join(parts, ',');
    }

    private static String joinFileNames(Map<Id, ContentVersion> versionByDocId, List<Id> contentDocumentIds) {
        List<String> names = new List<String>();
        for (Id docId : contentDocumentIds) {
            ContentVersion cv = versionByDocId.get(docId);
            if (cv != null && String.isNotBlank(cv.Title)) names.add(cv.Title);
        }
        return names.isEmpty() ? null : String.join(names, '; ');
    }

    /**
     * Build the Messages request for the chosen files (in drop-priority order).
     * Fills currentFilesOut / baseFilesOut with the files actually sent, in
     * request order, and returns null when none could be sent. The request is
     * serialized with a placeholder in each file's 'data' field and the encoded
     * files are spliced in with one String.join, so the encoded text exists
     * twice at the peak (the parts and the joined body) rather than three times.
     */
    @TestVisible
    private static String buildRequestBody(
        List<RankedDoc> chosen,
        Id currentOppId,
        Opportunity parentOpp,
        List<ContentVersion> currentFilesOut,
        List<ContentVersion> baseFilesOut,
        List<String> skippedOut
    ) {
        Map<String, Object> shell = extractionShell(loadPrompt());
        String termsBlock = RogoStandardTerms.library().promptBlock();
        if (termsBlock != null) {
            // Rogo's published T&Cs, DPA, SLA and subprocessor list, which most order forms
            // incorporate by link (renewal notice, payment, subprocessor, publicity and AI
            // terms live there). Same text on every deal, so it is cached.
            shell.put('system', new List<Object>{
                new Map<String, Object>{ 'type' => 'text', 'text' => (String) shell.get('system') },
                new Map<String, Object>{ 'type' => 'text', 'text' => termsBlock,
                    'cache_control' => new Map<String, Object>{ 'type' => 'ephemeral' } }
            });
        }
        String instruction = EXTRACT_INSTRUCTION;
        if (structuredOn()) {
            // The reply format is enforced (OrderFormOutputSchema): always valid JSON, valid picklist
            // values, every key present. parseAssistantJson turns it back into the usual shape.
            shell.put('output_config', new Map<String, Object>{
                'format' => new Map<String, Object>{ 'type' => 'json_schema', 'schema' => OrderFormOutputSchema.schema() }
            });
            instruction += OrderFormOutputSchema.INSTRUCTION;
        }
        return assembleBody(chosen, currentOppId, parentOpp, currentFilesOut, baseFilesOut, skippedOut, shell,
            null, instruction);
    }

    /**
     * Whether the extraction call enforces its reply format with structured outputs:
     * structuredOverride when set (tests, the side-by-side trial), else the Default
     * Order Form Review Setting's Extraction_Structured_Output__c.
     */
    public static Boolean structuredOverride;

    public static Boolean structuredOn() {
        if (structuredOverride != null) return structuredOverride;
        Order_Form_Review_Setting__mdt s = OrderFormReviewer.settings();
        return s != null && s.Extraction_Structured_Output__c == true;
    }

    public static String modelName() {
        return MODEL;
    }

    private static final String EXTRACT_INSTRUCTION =
        'Extract the CURRENT deal per the schema, using parent docs only for context. Return JSON only.';

    private static Map<String, Object> extractionShell(String systemPrompt) {
        return new Map<String, Object>{
            'model' => MODEL,
            'max_tokens' => MAX_TOKENS,
            // Sonnet 5 runs adaptive thinking by default; on a ~280K-token
            // contract it burned the ENTIRE max_tokens budget on thinking and
            // never emitted the JSON (stop_reason=max_tokens, 0 text tokens).
            // This is deterministic field extraction - the prompt encodes the
            // rules - so disable thinking: all output tokens go to the JSON, and
            // it matches Sonnet 4.6's default (no-thinking) behavior we validated.
            'thinking' => new Map<String, Object>{ 'type' => 'disabled' },
            'system' => systemPrompt
        };
    }

    // The same request with another system prompt (readWithPrompt).
    private static String buildRequestBody(
        List<RankedDoc> chosen,
        Id currentOppId,
        Opportunity parentOpp,
        List<ContentVersion> currentFilesOut,
        List<ContentVersion> baseFilesOut,
        List<String> skippedOut,
        String systemPrompt
    ) {
        return assembleBody(chosen, currentOppId, parentOpp, currentFilesOut, baseFilesOut, skippedOut,
            extractionShell(systemPrompt), null, EXTRACT_INSTRUCTION);
    }

    /**
     * The request around the chosen files: shell holds every top-level key but
     * messages (model, max_tokens, system, output_config...). The user turn is the
     * deal context, the labelled files (current deal first, then parent context),
     * any extra blocks, then the final instruction. Shared by extraction and the
     * reviewer (OrderFormReviewer), so both see the same files with the same labels.
     */
    private static String assembleBody(
        List<RankedDoc> chosen,
        Id currentOppId,
        Opportunity parentOpp,
        List<ContentVersion> currentFilesOut,
        List<ContentVersion> baseFilesOut,
        List<String> skippedOut,
        Map<String, Object> shell,
        List<Object> extraBlocks,
        String finalInstruction
    ) {
        Integer skeletonChars = JSON.serialize(shell).length() + SKELETON_SLACK_CHARS
            + (extraBlocks == null ? 0 : JSON.serialize(extraBlocks).length());
        Map<Id, String> encodedById = encodeWithinHeap(chosen, skeletonChars, skippedOut);
        for (RankedDoc rd : chosen) {
            if (!encodedById.containsKey(rd.cv.Id)) continue;
            if (rd.isCurrent) currentFilesOut.add(rd.cv);
            else baseFilesOut.add(rd.cv);
        }
        if (encodedById.isEmpty()) return null;

        List<Object> content = new List<Object>();
        // Placeholder per file, in request order. The random part keeps a file
        // title from ever colliding with one.
        String tokenStem = '@@OFE_FILE_' + String.valueOf(Crypto.getRandomInteger()).replace('-', 'n') + '_';
        List<String> tokens = new List<String>();
        List<Id> tokenFileIds = new List<Id>();

        // Deal context header so Claude knows WHICH deal it's extracting.
        List<String> currentTitles = new List<String>();
        for (ContentVersion cv : currentFilesOut) if (String.isNotBlank(cv.Title)) currentTitles.add(cv.Title);
        content.add(new Map<String, Object>{
            'type' => 'text',
            'text' => buildDealContext(currentOppId, parentOpp,
                                       currentFilesOut.size(), baseFilesOut.size(),
                                       String.join(currentTitles, ', '))
        });

        // Current deal docs first, labeled. Every file gets a "FILE n" label so
        // the model can classify each one (Documents[]); files 1..currentFiles
        // are the current deal, the rest parent-contract context.
        Integer fileNo = 0;
        if (!currentFilesOut.isEmpty()) {
            content.add(new Map<String, Object>{
                'type' => 'text',
                'text' => '--- CURRENT DEAL DOCUMENTS (extract THIS deal) ---'
            });
            for (ContentVersion cv : currentFilesOut) {
                fileNo++;
                String token = tokenStem + fileNo + '@@';
                tokens.add(token);
                tokenFileIds.add(cv.Id);
                content.add(new Map<String, Object>{ 'type' => 'text', 'text' => fileLabel(fileNo, true, cv.Title)
                    + (getMediaType(cv) == TEXT_MEDIA_TYPE ? WORD_NOTE : '') });
                content.add(makeFileBlock(cv, token));
            }
        }

        // Base/parent docs next, explicitly labeled as context.
        if (!baseFilesOut.isEmpty()) {
            content.add(new Map<String, Object>{
                'type' => 'text',
                'text' => '--- PARENT CONTRACT DOCUMENTS (CONTEXT ONLY - do NOT extract these as the deal) ---'
            });
            for (ContentVersion cv : baseFilesOut) {
                fileNo++;
                String token = tokenStem + fileNo + '@@';
                tokens.add(token);
                tokenFileIds.add(cv.Id);
                content.add(new Map<String, Object>{ 'type' => 'text', 'text' => fileLabel(fileNo, false, cv.Title)
                    + (getMediaType(cv) == TEXT_MEDIA_TYPE ? WORD_NOTE : '') });
                content.add(makeFileBlock(cv, token));
            }
        }

        if (extraBlocks != null) content.addAll(extraBlocks);
        content.add(new Map<String, Object>{ 'type' => 'text', 'text' => finalInstruction });
        Map<String, Object> userMessage = new Map<String, Object>{
            'role' => 'user',
            'content' => content
        };
        Map<String, Object> request = new Map<String, Object>(shell);
        request.put('messages', new List<Object>{ userMessage });
        String skeleton = JSON.serialize(request);

        // Splice: base64 text (A-Z a-z 0-9 + / =) needs no JSON escaping, and
        // Word text arrives already escaped (wordText).
        List<String> parts = new List<String>();
        Integer pos = 0;
        for (Integer i = 0; i < tokens.size(); i++) {
            Integer at = skeleton.indexOf(tokens[i], pos);
            if (at < 0) throw new OrderFormException('Request placeholder missing for file ' + (i + 1) + '.');
            parts.add(skeleton.substring(pos, at));
            parts.add(encodedById.get(tokenFileIds[i]));
            pos = at + tokens[i].length();
        }
        parts.add(skeleton.substring(pos));
        skeleton = null;
        encodedById = null;
        String body = String.join(parts, '');
        System.debug(LoggingLevel.INFO, 'OFE request body ' + body.length() + ' chars; heap ' +
            Limits.getHeapSize() + ' of ' + Limits.getLimitHeapSize());
        return body;
    }

    // One read per transaction: a review asks for the prompt (definitions, schema keys) several times.
    private static String promptCache;

    @TestVisible
    private static String loadPrompt() {
        if (promptCache != null) return promptCache;
        List<StaticResource> resources = [SELECT Body FROM StaticResource WHERE Name = :PROMPT_RESOURCE LIMIT 1];
        if (resources.isEmpty()) {
            throw new OrderFormException('Static resource "' + PROMPT_RESOURCE + '" not found.');
        }
        String prompt = resources[0].Body.toString();
        // Nov 2026: Ramp_Schedule, Free_Credits and Credit_Commit_Fee are defined in
        // the prompt itself (one definition, shared with the reviewer). The older
        // addendum is appended only to a prompt that does not define them yet, so
        // the keys are never defined twice.
        if (!prompt.contains(FOLDED_ADDENDUM_KEY)) {
            List<StaticResource> addendum = [SELECT Body FROM StaticResource WHERE Name = :PROMPT_ADDENDUM_RESOURCE LIMIT 1];
            if (!addendum.isEmpty()) prompt += '\n\n' + addendum[0].Body.toString();
        }
        promptCache = prompt;
        return prompt;
    }

    @TestVisible
    private static HttpResponse callAnthropic(String body) {
        return callAnthropic(body, 'pdfs-2024-09-25', 120000 - RogoStandardTerms.spentMs());
    }

    /** POST /v1/messages through the Anthropic named credential (extraction and reviewer). */
    public static HttpResponse callAnthropic(String body, String betaHeader, Integer timeoutMs) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint(NAMED_CRED + '/v1/messages');
        req.setMethod('POST');
        req.setHeader('Content-Type', 'application/json');
        if (String.isNotBlank(betaHeader)) req.setHeader('anthropic-beta', betaHeader);
        // A transaction gets 120 seconds of callouts in all; callers pass what is left.
        req.setTimeout(timeoutMs == null ? 120000 : Math.max(1000, Math.min(timeoutMs, 120000)));
        req.setBody(body);
        return new Http().send(req);
    }

    // The reply's stop_reason (e.g. 'end_turn', 'max_tokens'); null when the body is not a message.
    @TestVisible
    private static String stopReason(String responseBody) {
        try {
            Object envelope = JSON.deserializeUntyped(responseBody);
            if (envelope instanceof Map<String, Object>) {
                Object reason = ((Map<String, Object>) envelope).get('stop_reason');
                return reason == null ? null : String.valueOf(reason);
            }
        } catch (Exception e) {
            // Not JSON: no stop reason to report.
        }
        return null;
    }

    @TestVisible
    private static Map<String, Object> parseAssistantJson(String responseBody) {
        Map<String, Object> envelope = (Map<String, Object>) JSON.deserializeUntyped(responseBody);
        List<Object> content = (List<Object>) envelope.get('content');
        if (content == null || content.isEmpty()) {
            throw new OrderFormException('Anthropic response had no content array.');
        }
        String assistantText = null;
        for (Object block : content) {
            Map<String, Object> b = (Map<String, Object>) block;
            if ('text'.equals(b.get('type'))) {
                assistantText = (String) b.get('text');
                break;
            }
        }
        if (String.isBlank(assistantText)) {
            throw new OrderFormException('Anthropic response had no text block.');
        }
        String jsonText = extractJsonText(assistantText);
        Object parsed = JSON.deserializeUntyped(jsonText);
        if (!(parsed instanceof Map<String, Object>)) {
            throw new OrderFormException('Extracted JSON was not an object.');
        }
        // A reply in the enforced format (OrderFormOutputSchema) is read back into the usual shape.
        return OrderFormOutputSchema.normalize((Map<String, Object>) parsed);
    }

    // The JSON object in the reply, tolerating prose before or after it and a
    // code fence anywhere (TTB: a paragraph of reasoning, then ```json ... ```).
    @TestVisible
    private static String extractJsonText(String s) {
        String t = s.trim();
        if (!t.startsWith('{')) {
            Integer fence = t.indexOf('```');
            Integer bodyStart = (fence < 0) ? -1 : t.indexOf('\n', fence);
            Integer close = (bodyStart < 0) ? -1 : t.indexOf('```', bodyStart);
            if (close > bodyStart) {
                String fenced = t.substring(bodyStart + 1, close).trim();
                if (fenced.startsWith('{')) return fenced;
            }
        }
        Integer open = t.indexOf('{');
        Integer last = t.lastIndexOf('}');
        return (open >= 0 && last > open) ? t.substring(open, last + 1) : t;
    }

    @TestVisible
    private static void populateExtractedFields(Order_Form_Extraction__c row, Map<String, Object> extracted) {
        Boolean amend = toBoolean(extracted.get('_is_amendment'));
        row.Is_Amendment__c = amend == true;
        row.Type__c = OrderFormPicklistMapper.mapType((String) extracted.get('Type'));
        row.Contract_Start_Date__c = parseDate((String) extracted.get('Contract_Start_Date'));
        row.Contract_End_Date__c = parseDate((String) extracted.get('Contract_End_Date'));
        row.Contract_Length_Months__c = toDecimal(extracted.get('Contract_Length_Months'));
        row.Contract_Length_Days__c = toDecimal(extracted.get('Contract_Length_Days'));
        row.Seat_Licenses__c = toDecimal(extracted.get('Seat_Licenses'));
        row.License_Fees__c = toDecimal(extracted.get('License_Fees'));
        row.Platform_Connection_Fee__c = toDecimal(extracted.get('Platform_Connection_Fee'));
        row.Professional_Service_Fees__c = toDecimal(extracted.get('Professional_Service_Fees'));
        row.Total_Contract_Value__c = toDecimal(extracted.get('Total_Contract_Value'));
        row.Value_Basis__c = OrderFormPicklistMapper.mapValueBasis(asStr(extracted.get('Value_Basis')));
        row.Renewal_Terms__c = OrderFormPicklistMapper.mapRenewalTerms((String) extracted.get('Renewal_Terms'));
        row.Subscription_Schedule__c = OrderFormPicklistMapper.mapSubscriptionSchedule((String) extracted.get('Subscription_Schedule'));
        row.Payment_Terms__c = OrderFormPicklistMapper.mapPaymentTerms((String) extracted.get('Payment_Terms'));
        row.Credit_Terms__c = OrderFormPicklistMapper.mapCreditTerms((String) extracted.get('Credit_Terms'));
        row.Pricing_Structure__c = truncate(extracted.get('Pricing_Structure'), 100);
        row.Billing_Contact_Email__c = sanitizeEmail(extracted.get('Billing_Contact_Email'));
        row.Primary_Contact__c = truncate(extracted.get('Primary_Contact_Name'), 255);
        row.Primary_Contact_Phone__c = truncate(extracted.get('Primary_Contact_Phone'), 255);
        row.Primary_Contact_Email__c = sanitizeEmail(extracted.get('Primary_Contact_Email'));
        Boolean ela = toBoolean(extracted.get('ELA'));
        row.ELA__c = ela == true;
        Boolean paid = toBoolean(extracted.get('Paid_Trial'));
        row.Paid_Trial__c = paid == true;
        row.Trial_Price__c = toDecimal(extracted.get('Trial_Price'));
        row.Pilot_Success_Criteria__c = truncate(extracted.get('Pilot_Success_Criteria'), 32768);
        row.Credits_Purchased__c = toDecimal(extracted.get('Credits_Purchased'));
        row.Credits_Period__c = mapCreditsPeriod((String) extracted.get('Credits_Period'));
        row.Special_Terms__c = truncate(extracted.get('Special_Terms'), 32768);
        row.Logo_Publicity_Rights__c = OrderFormPicklistMapper.mapPublicityRights((String) extracted.get('Logo_Publicity_Rights'));
        row.Logo_Publicity_Language__c = truncate(extracted.get('Logo_Publicity_Language'), 32768);
        row.Renewal_Fee_Escalator__c = toDecimal(extracted.get('Renewal_Fee_Escalator_Percent'));
        row.Renewal_Fee_Escalator_Terms__c = truncate(extracted.get('Renewal_Fee_Escalator_Terms'), 2000);
        row.Billing_Entity_Name__c = truncate(extracted.get('Billing_Entity_Name'), 255);
        row.Billing_Entity_Review__c = toBoolean(extracted.get('Billing_Entity_Is_Derived')) == true;
        row.Billing_Entity_Reg_Id__c = truncate(extracted.get('Billing_Entity_Reg_Id'), 100);
        row.Billing_Entity_Address__c = truncate(extracted.get('Billing_Entity_Address'), 255);
        row.Billing_Entity_Jurisdiction__c = truncate(extracted.get('Billing_Entity_Jurisdiction'), 100);
        row.Source_Document_Type__c = mapDocumentType((String) extracted.get('Source_Document_Type'));
        row.Seats_Added__c = toDecimal(extracted.get('Seats_Added'));
        row.Named_Users__c = truncate(extracted.get('Named_Users'), 4096);
        row.Requested_By_Name__c = truncate(extracted.get('Requested_By_Name'), 255);
        row.Requested_By_Email__c = sanitizeEmail(extracted.get('Requested_By_Email'));
        Decimal statedRate = toDecimal(extracted.get('Credit_Rate_Stated'));
        row.Credit_Rate__c = (statedRate != null && statedRate > 0) ? statedRate : null;
        row.Overage_Rate__c = toDecimal(extracted.get('Overage_Rate'));
        row.Free_Tier_Retained__c = OrderFormPicklistMapper.mapYesNoNotSpecified(asStr(extracted.get('Free_Tier_Retained')));
        // Oct 14 2026: the paper's own itemization. The stated credit commit fee
        // (never a rate x allocation), complimentary credits kept apart from the
        // paid allocation, and the phase schedule of a ramped paper (JSON).
        row.Credit_Commit_Fee__c = toDecimal(extracted.get('Credit_Commit_Fee'));
        row.Free_Credits__c = toDecimal(extracted.get('Free_Credits'));
        row.Ramp_Schedule__c = serializeRampSchedule(extracted.get('Ramp_Schedule'));
        // Nov 2026: a credit transition period at the start of the term (Jefferies:
        // credits not deducted through October 14, 2026, inclusive). The date is kept
        // only with its clause.
        String transition = asStr(extracted.get('Credit_Transition_Terms'));
        row.Credit_Transition_Terms__c = String.isBlank(transition) ? null : truncate(transition.trim(), 2000);
        row.Credit_Transition_End_Date__c = row.Credit_Transition_Terms__c == null ? null
            : parseDate(asStr(extracted.get('Credit_Transition_End_Date')));

        populatePackageAndCreditFields(row, extracted);
        populateSignatureFields(row, extracted);
        populateSubprocessorFields(row, extracted);
        populateGateFields(row, extracted);
        row.Pricing_Structure__c = derivePricingStructure(row);
    }

    @TestVisible
    private static void populateSubprocessorFields(Order_Form_Extraction__c row, Map<String, Object> extracted) {
        row.Subprocessor_Restrictions__c = truncate(extracted.get('Subprocessor_Restrictions'), 32768);
        row.Sub_Processor_List__c = truncate(mapSubprocessorListValue(extracted.get('Sub_Processor_List')), 32768);
        // Spec v2: a null day-count means NO notice obligation was found - do NOT
        // default it to 30 and do NOT treat it as zero. Store exactly what was
        // extracted (the LONGEST period when clauses conflict, per the prompt).
        row.Subprocessor_Notice_Period__c = toDecimal(extracted.get('Subprocessor_Notice_Period_Days'));
        row.Extract_Evidence__c = truncate(asEvidenceString(extracted.get('Extract_Evidence')), 32768);
    }

    // Serializes the extracted Sub_Processor_List. When named parties exist the
    // model returns an array of {name,scope,is_ai} objects -> store as JSON. When
    // none exist it returns a sentinel STRING ("By reference: ...", "No sub-
    // processors named...", "No DPA...") -> store as-is. null -> null.
    @TestVisible
    private static String mapSubprocessorListValue(Object raw) {
        if (raw == null) return null;
        if (raw instanceof List<Object>) {
            List<Object> items = (List<Object>) raw;
            return items.isEmpty() ? null : JSON.serialize(items);
        }
        String s = String.valueOf(raw).trim();
        return String.isBlank(s) ? null : s;
    }

    // Extract_Evidence may arrive as a JSON object {field:{clause,quote}} (v2) or
    // a plain string (older prompt). Store a string either way.
    @TestVisible
    private static String asEvidenceString(Object raw) {
        if (raw == null) return null;
        if (raw instanceof String) {
            String s = (String) raw;
            return String.isBlank(s) ? null : s;
        }
        return JSON.serialize(raw);
    }

    // Maps the LLM-enablement-gate fields (spec v2). Picklists route through the
    // mapper so a model variant can't write an invalid restricted value.
    @TestVisible
    private static void populateGateFields(Order_Form_Extraction__c row, Map<String, Object> extracted) {
        row.Resolved_Subprocessor_Term__c = truncate(extracted.get('Resolved_Subprocessor_Term'), 100);
        row.Subprocessor_Gate_Type__c = OrderFormPicklistMapper.mapGateType((String) extracted.get('Subprocessor_Gate_Type'));
        row.Consent_Revocable__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('Consent_Revocable'));
        row.Subprocessor_Objection_Consequence__c = truncate(extracted.get('Subprocessor_Objection_Consequence'), 255);
        row.Subprocessor_List_Location__c = OrderFormPicklistMapper.mapListLocation((String) extracted.get('Subprocessor_List_Location'));
        row.Subprocessor_List_Granularity__c = OrderFormPicklistMapper.mapListGranularity((String) extracted.get('Subprocessor_List_Granularity'));
        row.AI_Model_Change_Gate_Days__c = toDecimal(extracted.get('AI_Model_Change_Gate_Days'));
        row.AI_Model_Change_Documentation__c = truncate(extracted.get('AI_Model_Change_Documentation'), 32768);
        row.AI_Model_Change_Carveout__c = truncate(extracted.get('AI_Model_Change_Carveout'), 255);
        row.AI_Change_Reporting_Trigger__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('AI_Change_Reporting_Trigger'));
        // Legal's "Model changes: notice or approval" column (heading + cell text).
        String requirementQuote = evidenceQuote(extracted, 'Model_Change_Requirement');
        String consentQuote = evidenceQuote(extracted, 'Model_Change_Consent');
        String noticeQuote = evidenceQuote(extracted, 'Model_Change_Notice');
        row.Model_Change_Requirement__c = modelChangeHeading(
            OrderFormPicklistMapper.mapModelChangeRequirement(asStr(extracted.get('Model_Change_Requirement'))),
            supportedConsent(toBoolean(extracted.get('Model_Change_Consent')), consentQuote != null ? consentQuote : requirementQuote),
            supportedNotice(toBoolean(extracted.get('Model_Change_Notice')), noticeQuote != null ? noticeQuote : requirementQuote),
            toBoolean(extracted.get('Model_Change_Conditional')));
        row.Model_Change_Terms__c = truncate(
            modelChangeCell(row.Model_Change_Requirement__c, asStr(extracted.get('Model_Change_Terms'))), 2000);
        row.Processing_Location_Gate__c = OrderFormPicklistMapper.mapLocationGate((String) extracted.get('Processing_Location_Gate'));
        row.Approved_Locations__c = truncate(extracted.get('Approved_Locations'), 255);
        row.Personal_Data_Disclosure_Gate__c = OrderFormPicklistMapper.mapDisclosureGate((String) extracted.get('Personal_Data_Disclosure_Gate'));
        row.Release_Notice_Days__c = toDecimal(extracted.get('Release_Notice_Days'));
        row.Release_Major_Notice_Days__c = toDecimal(extracted.get('Release_Major_Notice_Days'));
        row.Customer_Can_Defer_Release__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('Customer_Can_Defer_Release'));
        row.Material_Change_Notice__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('Material_Change_Notice'));
        row.AI_Training_Prohibition__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('AI_Training_Prohibition'));
        row.AI_Training_Flowdown_Required__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('AI_Training_Flowdown_Required'));
        row.Model_Capability_Floor__c = OrderFormPicklistMapper.mapYesNoNotSpecified((String) extracted.get('Model_Capability_Floor'));
        row.LLM_Gate_Confidence__c = OrderFormPicklistMapper.mapConfidence((String) extracted.get('LLM_Gate_Confidence'));
    }

    @TestVisible
    private static void populateSignatureFields(Order_Form_Extraction__c row, Map<String, Object> extracted) {
        Date customerSig = parseDate((String) extracted.get('Customer_Signature_Date'));
        Date rogoSig = parseDate((String) extracted.get('Rogo_Signature_Date'));

        // Effective date = latest signature. Fallback to whichever is present.
        if (customerSig != null && rogoSig != null) {
            row.Signature_Date__c = (rogoSig > customerSig) ? rogoSig : customerSig;
        } else if (rogoSig != null) {
            row.Signature_Date__c = rogoSig;
        } else if (customerSig != null) {
            row.Signature_Date__c = customerSig;
        }

        row.Customer_Signer_Name__c = truncate(extracted.get('Customer_Signer_Name'), 255);
        row.Customer_Signer_Title__c = truncate(extracted.get('Customer_Signer_Title'), 100);
    }

    /**
     * Reps were choosing the wrong Pricing_Structure value in the screen flow,
     * so we compute it deterministically here from three axes:
     *   1. ELA__c: true -> "ELA: ...", false -> "Seats: ..."
     *   2. Credit_Commit__c or Credits_Purchased__c non-null -> "Credit-Based Usage"
     *   3. Otherwise unlimited path; Rate_Limitable__c='Yes' -> "with Throttling",
     *      anything else -> "No Throttling" (user's rule: non-credit unlimited
     *      is assumed non-throttled).
     */
    public static String derivePricingStructure(Order_Form_Extraction__c row) {
        String prefix = (row.ELA__c == true) ? 'ELA' : 'Seats';
        Boolean creditBased = row.Credit_Commit__c == true
            || (row.Credits_Purchased__c != null && row.Credits_Purchased__c > 0);
        if (creditBased) return prefix + ': Credit-Based Usage';
        Boolean throttled = 'Yes'.equals(row.Rate_Limitable__c);
        return throttled
            ? prefix + ': Unlimited Usage, with Throttling'
            : prefix + ': Unlimited Usage, No Throttling';
    }

    @TestVisible
    private static void populatePackageAndCreditFields(Order_Form_Extraction__c row, Map<String, Object> extracted) {
        row.Package_Tier__c = OrderFormPicklistMapper.mapPackageTier((String) extracted.get('Package_Tier'));
        row.Credit_Commit__c = toBoolean(extracted.get('Credit_Commit')) == true;
        row.Credit_Overcommit_Obligation__c = toBoolean(extracted.get('Credit_Overcommit_Obligation')) == true;

        Boolean rateLimitable = toBoolean(extracted.get('Rate_Limitable_By_Rogo'));
        if (rateLimitable == true) row.Rate_Limitable__c = 'Yes';
        else if (rateLimitable == false) row.Rate_Limitable__c = 'No';
        else row.Rate_Limitable__c = 'Not specified';
        row.Rate_Limit_Notes__c = truncate(extracted.get('Rate_Limit_Terms'), 32768);

        Boolean isEnterprise = 'Enterprise'.equals(row.Package_Tier__c);
        row.Unlimited_Lite__c = resolveTristate(toBoolean(extracted.get('Unlimited_Lite_Stated')), isEnterprise);
        row.Free_Max_Mid_Credits__c = resolveTristate(toBoolean(extracted.get('Free_Max_Mid_Stated')), isEnterprise);
        row.Free_Max_Mid_Amount__c = toDecimal(extracted.get('Free_Max_Mid_Amount'));
    }

    private static String resolveTristate(Boolean stated, Boolean isEnterprise) {
        if (stated == true) return 'Yes';
        if (stated == false) return 'No';
        return isEnterprise ? 'Inferred (Enterprise)' : 'Not specified';
    }

    // ===================== Post-parse pipeline =====================
    // The model reports only what the paper STATES. Everything computed - term
    // length, the inclusive end date, annualised ARR and credits, amendment
    // increments, the credit rate - happens here, deterministically, and is
    // marked derived in Extract_Evidence__c and Derived_Fields__c. Shared by the
    // callout path and the off-platform Files-API path so both produce identical
    // rows.
    // Committed credit rates run ~$0.01-0.08; a derived figure above this means
    // the fee and the credit count don't describe the same thing.
    private static final Decimal MAX_DERIVED_CREDIT_RATE = 1;

    @TestVisible private static final Set<String> AMEND_TYPES =
        new Set<String>{ 'Upsell', 'Downsell', 'Contract Restructure' };

    // The start of the note on an Upsell opportunity's own order form with no prior
    // position. RenewalUpsellSplit reads it: that increment is a default, not stated.
    public static final String OWN_ORDER_FORM = 'An order form of its own on an Upsell opportunity';
    // How the notes name a mid-term credit upsell (OrderFormLines.isCreditTopUp).
    public static final String CREDIT_TOP_UP = 'A mid-term credit upsell';
    // The start of the note where a mid-term upsell's stated total was the prorated fees
    // alone and the credit purchase was added to it. OrderFormArrRederiveBatch reads it.
    public static final String CREDITS_ON_TOP = 'Stated total covers the prorated fees only';
    // The start of the note where a restating paper's seat count is the contract's
    // total against a prior paper's. OrderFormArrRederiveBatch rewrites seats only
    // where it applies.
    public static final String RESTATES_SEATS = 'Paper restates the contract at';
    // The start of the note on an Upsell sold with a Renewal (one paper for both): the
    // paper is not the upsell's own order form, and RenewalUpsellSplit sets its increment.
    public static final String SOLD_WITH_RENEWAL = 'Not set: sold with the renewal';
    // How the notes name a prior paper. OrderFormArrRederiveBatch reads it in saved notes.
    public static final String PRIOR_PAPER = 'prior paper (';
    // The start of the note where no credit rate is worked out because one fee buys the
    // seats and the credits that come with them. OrderFormCreditRateBackfillBatch reads it.
    public static final String CREDITS_WITH_SEATS = 'Not derived: the credits come with the seats';

    // Re-derivation only (OrderFormArrRederiveBatch): the prior position an extraction
    // was saved against - its prior ARR, and its seat base where that came from a prior
    // paper. While set, the amendment baseline and the renewal base are these figures,
    // not the org as it is today - which has moved on since the deal closed - so a
    // re-derivation changes only what the rules change. Either may be null (not pinned).
    public class PriorPosition {
        public Decimal arr;
        public Decimal seats;
        public PriorPosition(Decimal arr) { this.arr = arr; }
        public PriorPosition(Decimal arr, Decimal seats) { this.arr = arr; this.seats = seats; }
    }
    public static PriorPosition pinnedPrior;
    private static final String PINNED_SOURCE = 'the prior ARR this extraction was saved against';
    private static final String PINNED_SEATS_SOURCE = 'the prior paper\'s seats this extraction was saved against,';
    // Re-derivation only: the extraction's saved lines (Line_Items__c), used when the
    // stored reply has none - lines read later by the lines backfill are in no reply.
    public static String savedLines;

    private static void finishRow(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                  Opportunity parentOpp, Integer currentFileCount, List<String> skipped) {
        Derivations d = new Derivations(extracted.get('Extract_Evidence'));
        populateExtractedFields(row, extracted);
        // Conflicts, enum gaps and missing referenced terms the model reported,
        // plus the ones Apex finds below - kept visible, never resolved silently.
        List<String> issues = issuesFrom(extracted.get('Issues'));
        addEnumGaps(row, extracted, issues);
        String statedCurrency = asStr(extracted.get('Currency'));
        if (String.isNotBlank(statedCurrency) && statedCurrency.trim().toUpperCase() != 'USD') {
            issues.add(issue('currency', 'Currency', statedCurrency.trim(), 'Amounts are stored as written in '
                + statedCurrency.trim() + '; the Salesforce currency fields do not convert them.', null));
        }
        overrideTypeFromOpp(row, parentOpp);
        Boolean hasOrderForm = classifyDocuments(row, extracted, currentFileCount);
        if (hasOrderForm == false) {
            clearEconomics(row);
            row.Pricing_Structure__c = derivePricingStructure(row);   // without the MSA's credits
        }
        if (hasOrderForm != false) deriveStartDate(row, parentOpp, d);
        normaliseTerm(row, parentOpp, d);
        coTermAmendment(row, parentOpp, d);
        // The paper's product lines (OrderFormLines) - none without an order form.
        List<OrderFormLines.Line> lines = hasOrderForm == false
            ? new List<OrderFormLines.Line>()
            : OrderFormLines.parse(extracted.get('Line_Items'), row.Contract_Length_Months__c);
        if (hasOrderForm != false && !extracted.containsKey('Line_Items') && String.isNotBlank(savedLines)) {
            lines = OrderFormLines.fromJson(savedLines);
        }
        // On a mid-term upsell a credit commitment written for the term counts as it stands
        // (OrderFormLines.isMidTermUpsell), before the economics read the lines.
        OrderFormLines.countCreditBlocksAsStated(lines, row.Type__c, row.Contract_Length_Months__c);
        // With no order form the economics step must not see the model's fee /
        // credit keys either - only the (cleared) row.
        computeEconomics(row, hasOrderForm == false ? new Map<String, Object>() : extracted, parentOpp, d, lines);
        checkStatedSplit(row, extracted, d, lines);
        applyLines(row, lines, parentOpp, d, extracted.containsKey('Line_Items'));
        verifyRenewalTerms(row, extracted, d, issues);
        deriveEscalatorFromRamp(row, d);
        populateSeatAddsByEmail(row, extracted, d);
        populateCreditRollover(row, extracted, d);
        populateCancellationAndUsageTerms(row, extracted, issues);
        row.Extraction_Issues__c = issues.isEmpty() ? null : truncate(String.join(issues, '\n'), 32768);
        clampToFieldLimits(row, d);
        retainFullValues(row, extracted, d);
        d.writeTo(row);
        applyStatus(row, hasOrderForm, skipped);
    }

    // The model has answered "Manual renewal" for clauses that renew on their
    // own - "will automatically renew ... at Rogo's then-current list pricing
    // unless otherwise mutually agreed" (the agreement is about price) or "unless
    // either party gives notice of non-renewal" - 456 of 640 Manual answers on
    // 2026-10-16. A Manual answer whose own quote says the agreement renews
    // automatically, and nothing that needs someone to act (not automatically,
    // may renew, by / upon mutual agreement, an option or notice of renewal -
    // redlined templates keep the non-renewal tail after striking
    // "automatically"), becomes Auto-renew with the quote's notice period
    // (30-day when none is stated, as the prompt says).
    private static final Pattern AUTO_RENEW_WORDS = Pattern.compile(
        '(?i)(automatic(ally)?[ -]+renew|auto[ -]?renew|renews? automatically|evergreen'
        + '|notice of non-?renewal|non-?renewal notice)');
    private static final Pattern MANUAL_RENEW_WORDS = Pattern.compile(
        '(?i)(\\bnot\\b[^.;]{0,20}(automatic(ally)?[ -]+renew|auto[ -]?renew|renew automatically)'
        + '|\\bno auto(matic)?[ -]?renewal|without auto(matic)?[ -]?renewal|\\bmay (be )?renew'
        + '|\\b(by|subject to|upon) (the )?mutual (written )?(agreement|consent)'
        + '|mutual(ly)? agree\\w* (in writing )?to renew|option[^.;]{0,30}to renew|notice of renewal)');
    private static final Pattern NOTICE_DAYS = Pattern.compile(
        '(?i)(\\d{2,3})\\)?\\s*(calendar\\s+|business\\s+)?days');

    // Seats addable by email / through the Account Executive (usually in the
    // Subscription Fee section). A yes is kept only when its sentence names
    // that route and what is added; otherwise it is stored false and marked.
    private static final Pattern SEAT_ADD_ROUTE = Pattern.compile(
        '(?i)(e-?mail|@|account executive|account manager|account team|sales representative)');
    private static final Pattern SEAT_ADD_OBJECT = Pattern.compile(
        '(?i)(seat|licen[cs]e|user|subscription)');

    @TestVisible
    private static void populateSeatAddsByEmail(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                                Derivations d) {
        String terms = asStr(extracted.get('Seat_Adds_By_Email_Terms'));
        Boolean stated = toBoolean(extracted.get('Seat_Adds_By_Email')) == true;
        Boolean supported = String.isNotBlank(terms)
            && SEAT_ADD_ROUTE.matcher(terms).find() && SEAT_ADD_OBJECT.matcher(terms).find();
        row.Seat_Adds_By_Email__c = stated && supported;
        row.Seat_Adds_By_Email_Terms__c = row.Seat_Adds_By_Email__c ? truncate(terms.trim(), 2000) : null;
        if (stated && !supported) {
            d.mark('Seat_Adds_By_Email', 'Model answered true, but its sentence does not name adding seats by '
                + 'email or through the Account Executive; stored false.');
        }
    }

    // A rollover clause speaks of credits rolling / carrying over, expiring, or a
    // later period. "Carry forward ... during the Initial Subscription Period" is
    // use within the term (ATLAS), not rollover.
    private static final Pattern ROLLOVER_WORDS = Pattern.compile('(?i)(roll(ed|s|ing)?[ -]?over|carr(y|ies|ied)[ -]?over'
        + '|expir|forfeit|laps|(new|next|subsequent|following|renewal|succeeding) (term|period|subscription|year|contract))');
    private static final Pattern ROLLOVER_PERCENT = Pattern.compile('(?i)(\\d{1,3}(\\.\\d+)?)\\s*(%|percent)');

    @TestVisible
    private static void populateCreditRollover(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                               Derivations d) {
        String value = OrderFormPicklistMapper.mapCreditRollover(asStr(extracted.get('Credit_Rollover')));
        String terms = asStr(extracted.get('Credit_Rollover_Terms'));
        Decimal pct = toDecimal(extracted.get('Credit_Rollover_Percent'));
        row.Credit_Rollover__c = value;
        row.Credit_Rollover_Percent__c = null;
        row.Credit_Rollover_Terms__c = null;
        if (value == null || value == 'Not specified') return;
        if (String.isBlank(terms) || !ROLLOVER_WORDS.matcher(terms).find()) {
            row.Credit_Rollover__c = 'Not specified';
            d.mark('Credit_Rollover', 'Model answered ' + value + ', but its clause does not speak of unused credits '
                + 'rolling over, expiring or a later period; stored Not specified.');
            return;
        }
        row.Credit_Rollover_Terms__c = truncate(terms.trim(), 2000);
        if (value != 'Partial') return;
        if (pct == null) {
            Matcher m = ROLLOVER_PERCENT.matcher(terms);
            if (m.find()) {
                pct = Decimal.valueOf(m.group(1));
                d.mark('Credit_Rollover_Percent', 'Read from the clause: "' + m.group(0) + '".');
            }
        }
        if (pct != null && pct > 0 && pct <= 100) row.Credit_Rollover_Percent__c = pct;
    }

    // ===== Cancellation, termination, reductions, refunds and usage terms =====
    // Nov 2026 (Raheel): dedicated fields for terms that used to land only in
    // Special_Terms. Each answer is kept with its clause; a picklist answer outside
    // the allowed values is left blank with an enum-gap issue (never mapped to the
    // closest value).
    private static final List<String> YES_NO_UNSTATED = new List<String>{ 'Yes', 'No', 'Not specified' };
    private static final List<String> T4C_VALUES = new List<String>{ 'Customer', 'Rogo', 'Both', 'None', 'Not specified' };
    private static final List<String> ORDER_OF_USE_VALUES = new List<String>{
        'Free credits first', 'Paid credits first', 'Other', 'Not specified'
    };
    private static final List<String> OVERAGE_FREQUENCY_VALUES = new List<String>{
        'Monthly', 'Quarterly', 'Semi-Annually', 'Annually', 'End of term', 'In arrears (period not stated)', 'Not specified'
    };
    private static final List<String> STATEMENT_FREQUENCY_VALUES = new List<String>{
        'Monthly', 'Quarterly', 'Annually', 'On request', 'Self-serve dashboard', 'Other', 'Not specified'
    };

    @TestVisible
    private static void populateCancellationAndUsageTerms(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                                          List<String> issues) {
        row.Non_Cancellable__c = allowedValue(extracted, 'Non_Cancellable', YES_NO_UNSTATED, issues);
        row.Non_Cancellable_Terms__c = clauseText(extracted, 'Non_Cancellable_Terms', 2000);
        row.Termination_For_Convenience__c = allowedValue(extracted, 'Termination_For_Convenience', T4C_VALUES, issues);
        row.Termination_Convenience_Notice_Days__c = wholeNumber(extracted.get('Termination_For_Convenience_Notice_Days'));
        row.Termination_Convenience_Terms__c = clauseText(extracted, 'Termination_For_Convenience_Terms', 2000);
        row.User_Reduction_Right__c = allowedValue(extracted, 'User_Reduction_Right', YES_NO_UNSTATED, issues);
        row.User_Reduction_Floor__c = wholeNumber(extracted.get('User_Reduction_Floor'));
        row.User_Reduction_Terms__c = clauseText(extracted, 'User_Reduction_Terms', 2000);
        row.Usage_Allocations__c = usageAllocations(extracted.get('Usage_Allocations'));
        row.Credit_Order_Of_Use__c = allowedValue(extracted, 'Credit_Order_Of_Use', ORDER_OF_USE_VALUES, issues);
        row.Credit_Order_Of_Use_Terms__c = clauseText(extracted, 'Credit_Order_Of_Use_Terms', 2000);
        row.Non_Refundable__c = allowedValue(extracted, 'Non_Refundable', YES_NO_UNSTATED, issues);
        row.Non_Refundable_Terms__c = clauseText(extracted, 'Non_Refundable_Terms', 2000);
        row.Overage_Billing_Frequency__c = allowedValue(extracted, 'Overage_Billing_Frequency', OVERAGE_FREQUENCY_VALUES,
            issues);
        row.Overage_Cap__c = clauseText(extracted, 'Overage_Cap', 255);
        row.Overage_Terms__c = clauseText(extracted, 'Overage_Terms', 2000);
        Decimal threshold = toDecimal(extracted.get('Usage_Notice_Threshold_Percent'));
        row.Usage_Notice_Threshold_Percent__c = threshold == null || threshold <= 0 || threshold > 100
            ? null : threshold.setScale(2, RoundingMode.HALF_UP);
        row.Usage_Notice_Terms__c = clauseText(extracted, 'Usage_Notice_Terms', 2000);
        row.Usage_Statement_Frequency__c = allowedValue(extracted, 'Usage_Statement_Frequency', STATEMENT_FREQUENCY_VALUES,
            issues);
        row.Dispute_Window_Days__c = wholeNumber(extracted.get('Dispute_Window_Days'));
        row.Usage_Statement_Terms__c = clauseText(extracted, 'Usage_Statement_Terms', 2000);
    }

    // The allowed value the model answered (case and spacing aside); blank with an
    // enum-gap issue when it answered something else.
    private static String allowedValue(Map<String, Object> extracted, String key, List<String> allowed,
                                       List<String> issues) {
        String raw = asStr(extracted.get(key));
        if (String.isBlank(raw)) return null;
        String want = raw.trim().replaceAll('\\s+', ' ');
        for (String v : allowed) if (v.equalsIgnoreCase(want)) return v;
        issues.add(issue('enum_gap', key, null, 'answered "' + want.left(200) + '", which is not one of: '
            + String.join(allowed, ', ') + '. Left blank.', null));
        return null;
    }

    private static String clauseText(Map<String, Object> extracted, String key, Integer maxLen) {
        String raw = asStr(extracted.get(key));
        return String.isBlank(raw) ? null : truncate(raw.trim(), maxLen);
    }

    private static Decimal wholeNumber(Object raw) {
        Decimal n = toDecimal(raw);
        return n == null || n < 0 ? null : n.setScale(0, RoundingMode.HALF_UP);
    }

    // Named usage allocations as JSON [{group, credits, period, quote}]; null when none is named.
    @TestVisible
    private static String usageAllocations(Object raw) {
        if (!(raw instanceof List<Object>)) return null;
        List<Object> out = new List<Object>();
        for (Object o : (List<Object>) raw) {
            if (!(o instanceof Map<String, Object>)) continue;
            Map<String, Object> m = (Map<String, Object>) o;
            String groupName = asStr(m.get('group'));
            if (String.isBlank(groupName)) continue;
            out.add(new Map<String, Object>{
                'group' => groupName.trim(),
                'credits' => toDecimal(m.get('credits')),
                'period' => String.isBlank(asStr(m.get('period'))) ? null : asStr(m.get('period')).trim(),
                'quote' => String.isBlank(asStr(m.get('quote'))) ? null : asStr(m.get('quote')).trim()
            });
        }
        return out.isEmpty() ? null : truncate(JSON.serialize(out), 32768);
    }

    // Nov 2026: no invented default and no closest value. Only a stated 30, 60 or
    // 90-day NON-RENEWAL notice maps to a value; an auto-renewal that states none
    // (Peel Hunt) or another period stays blank with an enum-gap issue. A price-
    // increase notice in the same clause is not the non-renewal notice.
    @TestVisible
    private static void verifyRenewalTerms(Order_Form_Extraction__c row, Map<String, Object> extracted, Derivations d,
                                           List<String> issues) {
        if (row.Renewal_Terms__c == null) {
            fillRenewalFromEvidence(row, extracted, d);
            return;
        }
        if (row.Renewal_Terms__c != 'Manual renewal') return;
        String quote = evidenceQuote(extracted, 'Renewal_Terms');
        if (String.isBlank(quote)) return;
        if (!AUTO_RENEW_WORDS.matcher(quote).find() || MANUAL_RENEW_WORDS.matcher(quote).find()) return;
        Integer days = nonRenewalNoticeDays(quote);
        String mapped = (days == 30 || days == 60 || days == 90) ? 'Auto-renew (' + days + '-day)' : null;
        row.Renewal_Terms__c = mapped;
        if (mapped != null) {
            d.mark('Renewal_Terms', 'Model answered Manual renewal, but its quote renews automatically with a '
                + days + '-day non-renewal notice.');
            return;
        }
        String why = days == null ? 'it states no non-renewal notice period'
            : 'its ' + days + '-day non-renewal notice is not an allowed value';
        d.mark('Renewal_Terms', 'Model answered Manual renewal, but its quote renews automatically; ' + why
            + ', so left blank (no default).');
        issues.add(issue('enum_gap', 'Renewal_Terms', quote, 'Auto-renews; ' + why + '.', null));
    }

    // A blank answer whose own evidence quotes an automatic renewal with a stated
    // 30, 60 or 90-day NON-RENEWAL notice takes that value (RKS, Nov 2026: the order
    // form is silent, the quote is the incorporated online T&Cs section 14(a)). Only a
    // count introduced by non-renewal wording counts - never a fallback or default.
    private static void fillRenewalFromEvidence(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                                Derivations d) {
        String quote = evidenceQuote(extracted, 'Renewal_Terms');
        if (String.isBlank(quote)) return;
        if (!AUTO_RENEW_WORDS.matcher(quote).find() || MANUAL_RENEW_WORDS.matcher(quote).find()) return;
        Integer days = noticeDays(quote, true);
        if (days != 30 && days != 60 && days != 90) return;
        row.Renewal_Terms__c = 'Auto-renew (' + days + '-day)';
        d.mark('Renewal_Terms', 'Model left it blank, but its own evidence quote renews automatically with a ' + days
            + '-day non-renewal notice.');
    }

    private static final Pattern DAY_COUNT = Pattern.compile(
        '(?i)(?:\\b(thirty|sixty|ninety|forty[- ]five|fifteen|one hundred (?:and )?twenty)\\s*(?:\\(\\d{1,3}\\)\\s*)?'
        + '|(\\d{1,3})\\)?\\s*)(?:calendar\\s+|business\\s+)?days');
    private static final Pattern PRICE_NOTICE_WORDS = Pattern.compile(
        '(?i)(increase|price|pricing|fee|rate card|invoice|payment)');
    private static final Pattern NON_RENEWAL_WORDS = Pattern.compile(
        '(?i)(non-?renew|not to renew|not renew|terminat|cancel|expir|end of the)');

    /** The non-renewal notice in days from a renewal clause, or null when it states none. */
    @TestVisible
    private static Integer nonRenewalNoticeDays(String quote) {
        return noticeDays(quote, false);
    }

    // strict: only a count introduced by non-renewal wording; no fallback to another count.
    private static Integer noticeDays(String quote, Boolean strict) {
        if (String.isBlank(quote)) return null;
        Matcher m = DAY_COUNT.matcher(quote);
        Integer fallback = null;
        while (m.find()) {
            Integer days = m.group(2) != null ? Integer.valueOf(m.group(2)) : wordDays(m.group(1));
            if (days == null) continue;
            String before = quote.substring(Math.max(0, m.start() - 100), m.start());
            String after = quote.substring(m.end(), Math.min(quote.length(), m.end() + 60));
            Boolean renewalContext = NON_RENEWAL_WORDS.matcher(before).find();
            if (renewalContext) return days;
            // "sixty (60) days notice of any price increase": a price notice, not the renewal one.
            Boolean priceContext = PRICE_NOTICE_WORDS.matcher(before).find() || PRICE_NOTICE_WORDS.matcher(after).find();
            if (!strict && !priceContext && fallback == null) fallback = days;
        }
        return fallback;
    }

    private static Integer wordDays(String w) {
        if (w == null) return null;
        String s = w.toLowerCase();
        if (s == 'thirty') return 30;
        if (s == 'sixty') return 60;
        if (s == 'ninety') return 90;
        if (s == 'fifteen') return 15;
        if (s.startsWith('forty')) return 45;
        if (s.startsWith('one hundred')) return 120;
        return null;
    }

    // The in-term step-up as a percentage when the paper gives only each phase's
    // fee (the prompt leaves that arithmetic to Apex). Phases that add seats are a
    // ramp, not a price escalator, and are left alone.
    @TestVisible
    private static void deriveEscalatorFromRamp(Order_Form_Extraction__c row, Derivations d) {
        if (row.Renewal_Fee_Escalator__c != null || String.isBlank(row.Ramp_Schedule__c)) return;
        List<Object> steps;
        try {
            steps = (List<Object>) JSON.deserializeUntyped(row.Ramp_Schedule__c);
        } catch (Exception e) {
            return;
        }
        if (steps == null || steps.size() < 2) return;
        Map<String, Object> a = (Map<String, Object>) steps[0];
        Map<String, Object> b = (Map<String, Object>) steps[1];
        Decimal f1 = toDecimal(a.get('platform_fee_annual'));
        Decimal f2 = toDecimal(b.get('platform_fee_annual'));
        if (f1 == null || f2 == null || f1 <= 0 || f2 <= f1) return;
        if (toDecimal(a.get('seats')) != toDecimal(b.get('seats'))) return;
        Decimal pct = ((f2 - f1) / f1 * 100).setScale(1, RoundingMode.HALF_UP);
        row.Renewal_Fee_Escalator__c = pct;
        d.mark('Renewal_Fee_Escalator', 'In-term step-up from the phases: (' + f2 + ' - ' + f1 + ') / ' + f1
            + ' x 100 = ' + pct + '%.');
    }

    // ===== Issues (conflicts, enum gaps, missing referenced terms) =====

    @TestVisible
    private static List<String> issuesFrom(Object raw) {
        List<String> out = new List<String>();
        if (!(raw instanceof List<Object>)) return out;
        for (Object o : (List<Object>) raw) {
            if (o instanceof Map<String, Object>) {
                Map<String, Object> m = (Map<String, Object>) o;
                out.add(issue(asStr(m.get('kind')), asStr(m.get('field')), asStr(m.get('stated')),
                    asStr(m.get('note')), asStr(m.get('files'))));
            } else if (o != null) {
                out.add(issue('other', null, null, String.valueOf(o), null));
            }
        }
        return out;
    }

    @TestVisible
    private static String issue(String kind, String field, String stated, String note, String files) {
        String s = '[' + (String.isBlank(kind) ? 'other' : kind.trim()) + ']'
            + (String.isBlank(field) ? '' : ' ' + field.trim() + ':')
            + (String.isBlank(note) ? '' : ' ' + note.trim());
        if (String.isNotBlank(stated)) s += ' | stated: "' + stated.trim() + '"';
        if (String.isNotBlank(files)) s += ' | ' + files.trim();
        return s;
    }

    // A picklist answer the mapper could not place is an enum gap: kept visible,
    // never replaced by the closest value.
    public static final Map<String, String> MAPPED_PICKLISTS = new Map<String, String>{
        'Renewal_Terms' => 'Renewal_Terms__c', 'Credit_Terms' => 'Credit_Terms__c',
        'Payment_Terms' => 'Payment_Terms__c', 'Subscription_Schedule' => 'Subscription_Schedule__c',
        'Value_Basis' => 'Value_Basis__c', 'Package_Tier' => 'Package_Tier__c',
        'Logo_Publicity_Rights' => 'Logo_Publicity_Rights__c', 'Subprocessor_Gate_Type' => 'Subprocessor_Gate_Type__c',
        'Processing_Location_Gate' => 'Processing_Location_Gate__c',
        'Personal_Data_Disclosure_Gate' => 'Personal_Data_Disclosure_Gate__c'
    };

    private static void addEnumGaps(Order_Form_Extraction__c row, Map<String, Object> extracted, List<String> issues) {
        for (String key : MAPPED_PICKLISTS.keySet()) {
            String raw = asStr(extracted.get(key));
            if (String.isNotBlank(raw) && row.get(MAPPED_PICKLISTS.get(key)) == null) {
                issues.add(issue('enum_gap', key, raw, 'Not an allowed value; left blank.', null));
            }
        }
    }

    /**
     * The paper's product lines onto the row: the normalised list (Line_Items__c,
     * which the trigger turns into Order_Form_Line__c records), the per-product
     * totals, and the audit - the lines' recurring fees a year against the row's
     * own ARR (the change on an amendment, unless its lines restate the total).
     * More than 1% apart flags Lines_Mismatch__c; the booked ARR is noted too.
     */
    private static void applyLines(Order_Form_Extraction__c row, List<OrderFormLines.Line> lines,
                                   Opportunity parentOpp, Derivations d, Boolean read) {
        if (read) row.Lines_Read_At__c = System.now();
        // The same seat fee / credits split as the row's fields.
        if (read || !lines.isEmpty()) {
            List<String> aligned = OrderFormLines.alignWith(lines, row, row.Contract_Length_Months__c);
            if (!aligned.isEmpty()) d.mark('Line_Items', String.join(aligned, ' '));
        }
        row.Line_Items__c = OrderFormLines.toJson(lines);
        // What the customer has at one time: lines for different periods (a contract
        // year each) are not added together.
        Date termStart = row.Contract_Start_Date__c;
        Date termEnd = row.Contract_End_Date__c;
        row.Arvo_Seats__c = OrderFormLines.quantityOf(lines, 'Arvo Seats', termStart, termEnd);
        row.Free_Seats__c = OrderFormLines.quantityOf(lines, 'Free Seats', termStart, termEnd);
        row.Included_Credits__c = OrderFormLines.quantityOf(lines, 'Included Credits', termStart, termEnd);
        if (row.Free_Credits__c == null) {
            // Free_Credits__c is per year: a line counted per month / quarter / term
            // is annualised (a term figure needs the term), never copied as-is.
            List<Decimal> perYearByLine = new List<Decimal>();
            List<String> how = new List<String>();
            for (OrderFormLines.Line l : lines) {
                Decimal perYear = (l.product != 'Free Credits' || l.quantity == null) ? null
                    : (l.period == null || l.period == 'year') ? l.quantity
                    : creditsPerYear(l.quantity, l.period, row.Contract_Length_Months__c);
                perYearByLine.add(perYear);
                if (perYear != null && l.period != null && l.period != 'year') how.add(l.quantity + ' per ' + l.period);
            }
            Decimal free = OrderFormLines.mostAtOnce(lines, perYearByLine, termStart, termEnd);
            if (free != null) {
                row.Free_Credits__c = free.setScale(0, RoundingMode.HALF_UP);
                d.mark('Free_Credits', 'From the order form\'s free credits line'
                    + (how.isEmpty() ? '.' : ' (' + String.join(how, ' + ') + ') = ' + row.Free_Credits__c + ' per year.'));
            }
        }
        row.Lines_Recurring_Annual__c = OrderFormLines.recurringAnnual(lines);
        row.Lines_Mismatch__c = false;
        Decimal lineTotal = row.Lines_Recurring_Annual__c;
        if (lineTotal == null) return;
        Boolean isAmend = AMEND_TYPES.contains(row.Type__c);
        Boolean restated = OrderFormLines.restatesTotal(lines);
        Decimal expected = isAmend ? (restated ? row.Resulting_ARR__c : row.Incremental_ARR__c) : row.Annual_Recurring_Revenue__c;
        String against = isAmend ? (restated ? 'the contract ARR this paper states' : 'its incremental ARR') : 'its ARR';
        Decimal booked = parentOpp == null ? null : parentOpp.Annual_Recurring_Revenue__c;
        String bookedNote = (booked == null || (booked - lineTotal).abs() <= Math.max((Decimal) 1, booked.abs() * 0.01))
            ? '' : ' The booked ARR is ' + booked + '.';
        Boolean apart = expected != null && (lineTotal - expected).abs() > Math.max((Decimal) 1, expected.abs() * 0.01);
        String yearsNote = apart ? multiYearLinesNote(row, lines, lineTotal, expected, isAmend && !restated, d) : null;
        if (yearsNote != null) {
            d.mark('Lines_Recurring_Annual', yearsNote + bookedNote);
        } else if (apart) {
            row.Lines_Mismatch__c = true;
            d.mark('Lines_Recurring_Annual', 'The lines add up to ' + lineTotal + ' a year but ' + against + ' is '
                + expected + ' - a line or the total was misread.' + bookedNote);
        } else if (bookedNote != '') {
            d.mark('Lines_Recurring_Annual', 'The lines add up to ' + lineTotal + ' a year.' + bookedNote);
        }
    }

    private static final Pattern LATER_YEAR = Pattern.compile(
        '(?i)\\b(year\\s*(2|3|4|5|two|three|four|five)|(second|third|fourth|fifth)\\s+(contract\\s+)?year)\\b');

    // A multi-year deal's lines against its ARR, where the gap is the order form's layout
    // and not a misread: each contract year priced on its own lines (TD: "Contract Year 1"
    // and "Contract Year 2", so the lines come to more than one year, up to the term's
    // years times the ARR), or lines for contract year 1 alone under a terminal ARR.
    // Null when neither explains it. Reads only the term in months from the row.
    private static String multiYearLinesNote(Order_Form_Extraction__c row, List<OrderFormLines.Line> lines,
                                             Decimal lineTotal, Decimal expected, Boolean againstIncrement,
                                             Derivations d) {
        Decimal months = row.Contract_Length_Months__c;
        if (months == null || months <= 12 || expected == null || expected <= 0) return null;
        String what = againstIncrement ? 'its incremental ARR' : 'the ARR';
        if (lineTotal > expected) {
            Decimal years = (months / 12).round(System.RoundingMode.CEILING);
            if (lineTotal > expected * years * 1.01) return null;
            Boolean perYear = false;
            for (OrderFormLines.Line l : lines) {
                if (l.recurring != true) continue;
                String text = (l.label == null ? '' : l.label) + ' ' + (l.quote == null ? '' : l.quote);
                if (LATER_YEAR.matcher(text).find()) { perYear = true; break; }
            }
            if (!perYear) return null;
            return 'The lines add up to ' + lineTotal + ': the order form prices each contract year on its own '
                + 'lines. ' + what.capitalize() + ' is the last year\'s run rate, ' + expected + '.';
        }
        if (!againstIncrement && d.yearOneFees != null && near(lineTotal, d.yearOneFees, 0.01)) {
            return 'The lines add up to ' + lineTotal + ' a year, contract year 1; ' + what
                + ' is the terminal run rate, ' + expected + '.';
        }
        return null;
    }

    /**
     * Re-run the line alignment and audit on extractions whose lines were already
     * read, from the lines stored on them - no re-reading, no API call. For lines
     * read before the seat fee / credit alignment existed. Returns the rows whose
     * lines or line totals change, unsaved; the trigger replaces their line records.
     */
    public static List<Order_Form_Extraction__c> realignLines(Set<Id> extractionIds) {
        List<Order_Form_Extraction__c> out = new List<Order_Form_Extraction__c>();
        if (extractionIds == null || extractionIds.isEmpty()) return out;
        for (Order_Form_Extraction__c cur : [
            SELECT Id, Opportunity__c, Opportunity__r.Annual_Recurring_Revenue__c, Type__c, Contract_Length_Months__c,
                   Contract_Start_Date__c, Contract_End_Date__c,
                   Annual_Recurring_Revenue__c, Incremental_ARR__c, Resulting_ARR__c, Free_Credits__c, Value_Basis__c,
                   License_Fees__c, Credit_Commit_Fee__c, Credits_Purchased__c, Credits_Added__c, Credits_Period__c,
                   Seat_Licenses__c, Seats_Added__c, Line_Items__c, Arvo_Seats__c, Free_Seats__c, Included_Credits__c,
                   Lines_Recurring_Annual__c, Lines_Mismatch__c, Lines_Read_At__c
            FROM Order_Form_Extraction__c WHERE Id IN :extractionIds AND Lines_Read_At__c != null
        ]) {
            Order_Form_Extraction__c row = cur.clone(true, true, false, false);
            List<OrderFormLines.Line> lines = OrderFormLines.fromJson(cur.Line_Items__c);
            // The stored lines as they are written today. Lines stored before a line carried
            // its dates lack those two keys; that alone is not a change to write.
            String stored = OrderFormLines.toJson(lines);
            OrderFormLines.alignWith(lines, row, cur.Contract_Length_Months__c);
            applyLines(row, lines, cur.Opportunity__r, new Derivations(null), false);
            if (row.Line_Items__c == stored && row.Arvo_Seats__c == cur.Arvo_Seats__c
                    && row.Free_Seats__c == cur.Free_Seats__c && row.Included_Credits__c == cur.Included_Credits__c
                    && row.Free_Credits__c == cur.Free_Credits__c
                    && row.Lines_Recurring_Annual__c == cur.Lines_Recurring_Annual__c
                    && row.Lines_Mismatch__c == cur.Lines_Mismatch__c) continue;
            out.add(new Order_Form_Extraction__c(Id = cur.Id, Line_Items__c = row.Line_Items__c,
                Arvo_Seats__c = row.Arvo_Seats__c, Free_Seats__c = row.Free_Seats__c,
                Included_Credits__c = row.Included_Credits__c, Free_Credits__c = row.Free_Credits__c,
                Lines_Recurring_Annual__c = row.Lines_Recurring_Annual__c, Lines_Mismatch__c = row.Lines_Mismatch__c));
        }
        return out;
    }

    /**
     * The line fields for this extraction from a focused read's reply
     * (OrderFormLinesBackfillBatch): Line_Items__c, the per-product totals and
     * the audit, checked as in a full read. Other fields are left as they are.
     */
    public static Order_Form_Extraction__c linesFrom(Id extractionId, Map<String, Object> reply) {
        Order_Form_Extraction__c cur = [
            SELECT Id, Opportunity__c, Type__c, Contract_Length_Months__c, Contract_Start_Date__c,
                   Contract_End_Date__c, Annual_Recurring_Revenue__c,
                   Incremental_ARR__c, Resulting_ARR__c, Free_Credits__c, Value_Basis__c, License_Fees__c,
                   Credit_Commit_Fee__c, Credits_Purchased__c, Credits_Added__c, Credits_Period__c,
                   Seat_Licenses__c, Seats_Added__c
            FROM Order_Form_Extraction__c WHERE Id = :extractionId
        ];
        Order_Form_Extraction__c row = cur.clone(true, true, false, false);
        List<OrderFormLines.Line> lines = OrderFormLines.parse(
            reply == null ? null : reply.get('Line_Items'), cur.Contract_Length_Months__c);
        applyLines(row, lines, loadParentOpp(cur.Opportunity__c), new Derivations(null), true);
        return new Order_Form_Extraction__c(Id = cur.Id, Lines_Read_At__c = row.Lines_Read_At__c,
            Line_Items__c = row.Line_Items__c, Arvo_Seats__c = row.Arvo_Seats__c, Free_Seats__c = row.Free_Seats__c,
            Included_Credits__c = row.Included_Credits__c, Free_Credits__c = row.Free_Credits__c,
            Lines_Recurring_Annual__c = row.Lines_Recurring_Annual__c, Lines_Mismatch__c = row.Lines_Mismatch__c);
    }

    // Records the model's per-file classification and reports whether the CURRENT
    // deal includes an Order Form. Null = classification not returned (older
    // prompt), in which case the No Order Form rule is not applied.
    @TestVisible
    private static Boolean classifyDocuments(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                             Integer currentFileCount) {
        row.Document_Classes__c = null;
        Object raw = extracted.get('Documents');
        if (!(raw instanceof List<Object>)) return null;
        List<String> lines = new List<String>();
        Boolean currentOrderForm = false;
        for (Object o : (List<Object>) raw) {
            if (!(o instanceof Map<String, Object>)) continue;
            Map<String, Object> doc = (Map<String, Object>) o;
            String file = doc.get('file') == null ? 'unlabelled file' : String.valueOf(doc.get('file'));
            String cls = OrderFormPicklistMapper.mapDocumentClass(asStr(doc.get('class')));
            Boolean isCurrent = isCurrentFile(file, asStr(doc.get('group')), currentFileCount);
            // One PDF can hold an order form, the MSA and a DPA: its primary class
            // must not hide an order form component.
            List<String> comps = new List<String>();
            if (doc.get('components') instanceof List<Object>) {
                for (Object c : (List<Object>) doc.get('components')) {
                    String mc = OrderFormPicklistMapper.mapDocumentClass(asStr(c));
                    if (!comps.contains(mc)) comps.add(mc);
                }
            }
            Boolean hidden = !comps.isEmpty() && !(comps.size() == 1 && comps[0] == cls);
            lines.add(file + ' [' + (isCurrent ? 'Current' : 'Parent') + '] => ' + cls
                + (hidden ? ' (contains: ' + String.join(comps, ', ') + ')' : ''));
            if (isCurrent && (cls == 'Order Form' || comps.contains('Order Form'))) currentOrderForm = true;
        }
        if (lines.isEmpty()) return null;
        row.Document_Classes__c = truncate(String.join(lines, '\n'), 8192);
        return currentOrderForm;
    }

    // Files 1..currentFileCount are the current deal (see buildRequestBody). When
    // the label can't be parsed or the count is unknown, trust the model's group.
    private static final Pattern FILE_NO = Pattern.compile('(?i)FILE\\s*(\\d+)');
    @TestVisible
    private static Boolean isCurrentFile(String file, String grp, Integer currentFileCount) {
        if (currentFileCount != null && file != null) {
            Matcher m = FILE_NO.matcher(file);
            if (m.find()) return Integer.valueOf(m.group(1)) <= currentFileCount;
        }
        if (file != null && file.toLowerCase().contains('parent')) return false;
        return grp == null || !grp.toLowerCase().contains('parent');
    }

    // No order form among the current deal's documents: MSA pricing exhibits,
    // MNDA dates etc. must not masquerade as this deal's economics.
    private static void clearEconomics(Order_Form_Extraction__c row) {
        row.Contract_Start_Date__c = null;
        row.Contract_End_Date__c = null;
        row.Contract_Length_Months__c = null;
        row.Contract_Length_Days__c = null;
        row.Seat_Licenses__c = null;
        row.Seats_Added__c = null;
        row.License_Fees__c = null;
        row.Platform_Connection_Fee__c = null;
        row.Professional_Service_Fees__c = null;
        row.Total_Contract_Value__c = null;
        row.Annual_Recurring_Revenue__c = null;
        row.Credits_Purchased__c = null;
        row.Credits_Period__c = null;
        row.Value_Basis__c = null;
        row.Credit_Rate__c = null;
        row.Overage_Rate__c = null;
        row.Trial_Price__c = null;
        row.Credit_Commit_Fee__c = null;
        row.Free_Credits__c = null;
        row.Ramp_Schedule__c = null;
    }

    // Success requires an order form plus the minimums (see OrderFormVersioning).
    @TestVisible
    private static void applyStatus(Order_Form_Extraction__c row, Boolean hasOrderForm, List<String> skipped) {
        List<String> notes = new List<String>();
        if (hasOrderForm == false) {
            row.Extraction_Status__c = 'No Order Form';
            notes.add('No Order Form among the current-deal documents (only MSA / MNDA / DPA / other paper); '
                + 'economic fields were not extracted.');
        } else {
            List<String> missing = OrderFormVersioning.missingMinimums(row);
            if (missing.isEmpty()) {
                row.Extraction_Status__c = 'Success';
            } else {
                row.Extraction_Status__c = 'Incomplete';
                notes.add('Order form read but missing: ' + String.join(missing, ', ') + '.');
            }
        }
        if (skipped != null && !skipped.isEmpty()) {
            notes.add('Files skipped or dropped before extraction: ' + String.join(skipped, '; '));
        }
        row.Error_Message__c = notes.isEmpty() ? null : truncate(String.join(notes, '\n'), ERROR_MESSAGE_LIMIT);
    }

    // Rogo's convention: a term is INCLUSIVE of its start date, so the end date is
    // the anniversary minus one day (12 months from 9/30/2026 ends 9/29/2027).
    //  - A stated end that falls exactly on an anniversary is normalised back a
    //    day (End_Date_Source 'Normalized'); any other stated end is kept ('Stated').
    //  - No stated end: derive start + term - 1 day from a stated term ('Derived').
    //  - Term length not stated: compute it from the dates.
    //  - An amendment whose stated end is the end of a contract or earlier paper
    //    on the account is co-termed with it, and that end is already inclusive
    //    (DCA, ATLAS: "to June 30, 2027" under a July 1 contract) - not an
    //    anniversary of its own start, and its day count is a proration: kept.
    private static void normaliseTerm(Order_Form_Extraction__c row, Opportunity parentOpp, Derivations d) {
        Date startD = row.Contract_Start_Date__c;
        Date endD = row.Contract_End_Date__c;
        row.End_Date_Source__c = (endD != null) ? 'Stated' : null;
        if (startD == null) return;

        Boolean coTermed = endD != null && AMEND_TYPES.contains(row.Type__c)
            && isExistingEnd(parentOpp, row.Opportunity__c, endD);
        if (endD != null && !coTermed) {
            Integer k = startD.monthsBetween(endD);
            Integer statedDays = (row.Contract_Length_Days__c == null) ? null : row.Contract_Length_Days__c.intValue();
            if (statedDays != null && statedDays > 0 && endD == startD.addDays(statedDays)) {
                row.Contract_End_Date__c = endD.addDays(-1);
                row.End_Date_Source__c = 'Normalized';
                d.mark('Contract_End_Date', 'Paper states ' + String.valueOf(endD) + ' = start + ' + statedDays
                    + ' days; normalised to the inclusive end ' + String.valueOf(row.Contract_End_Date__c) + '.');
            } else if (k >= 1 && startD.addMonths(k) == endD) {
                row.Contract_End_Date__c = endD.addDays(-1);
                row.End_Date_Source__c = 'Normalized';
                d.mark('Contract_End_Date', 'Paper states ' + String.valueOf(endD) + ', the ' + k
                    + '-month anniversary of ' + String.valueOf(startD) + '; normalised to the inclusive end '
                    + String.valueOf(row.Contract_End_Date__c) + '.');
            }
        } else if (endD == null) {
            Decimal m = row.Contract_Length_Months__c;
            if (m != null && m > 0 && m == m.setScale(0, RoundingMode.DOWN)) {
                row.Contract_End_Date__c = startD.addMonths(m.intValue()).addDays(-1);
                row.End_Date_Source__c = 'Derived';
                d.mark('Contract_End_Date', 'Derived: start ' + String.valueOf(startD) + ' + '
                    + m.intValue() + ' months - 1 day.');
            } else if (row.Contract_Length_Days__c != null && row.Contract_Length_Days__c > 0) {
                Integer days = row.Contract_Length_Days__c.intValue();
                row.Contract_End_Date__c = startD.addDays(days - 1);
                row.End_Date_Source__c = 'Derived';
                d.mark('Contract_End_Date', 'Derived: start ' + String.valueOf(startD) + ' + '
                    + days + ' days - 1 day.');
            }
        }

        if (row.Contract_Length_Months__c == null && row.Contract_End_Date__c != null
                && row.Contract_End_Date__c >= startD) {
            row.Contract_Length_Months__c = termMonths(startD, row.Contract_End_Date__c);
            d.mark('Contract_Length_Months', 'Derived from ' + String.valueOf(startD) + ' to '
                + String.valueOf(row.Contract_End_Date__c) + ' (inclusive).');
        }
    }

    // Most upsell papers take effect on signature rather than naming a start date
    // (78 of 84 Incomplete upsells on 2026-10-09 lacked only that). The later
    // signature is the start; for an amendment signed with no date captured,
    // the opportunity's close date.
    @TestVisible
    private static void deriveStartDate(Order_Form_Extraction__c row, Opportunity parentOpp, Derivations d) {
        if (row.Contract_Start_Date__c != null) return;
        if (row.Signature_Date__c != null) {
            row.Contract_Start_Date__c = row.Signature_Date__c;
            d.mark('Contract_Start_Date', 'Not stated on the paper; effective on signature ('
                + String.valueOf(row.Signature_Date__c) + ', the later signature).');
        } else if (AMEND_TYPES.contains(row.Type__c) && parentOpp != null && parentOpp.CloseDate != null) {
            row.Contract_Start_Date__c = parentOpp.CloseDate;
            d.mark('Contract_Start_Date', 'Not stated and no signature date on the paper; the opportunity\'s close date '
                + String.valueOf(parentOpp.CloseDate) + '.');
        }
    }

    // Whether a contract or another deal's paper on the account ends on this date.
    private static Boolean isExistingEnd(Opportunity parentOpp, Id oppId, Date endD) {
        if (parentOpp == null || parentOpp.AccountId == null || endD == null) return false;
        if (![SELECT Id FROM Contract WHERE AccountId = :parentOpp.AccountId AND EndDate = :endD LIMIT 1].isEmpty()) {
            return true;
        }
        return ![SELECT Id FROM Order_Form_Extraction__c
                 WHERE Opportunity__r.AccountId = :parentOpp.AccountId AND Opportunity__c != :oppId
                   AND Contract_End_Date__c = :endD LIMIT 1].isEmpty();
    }

    // An amendment that states neither an end date nor a term runs to the end of
    // the contract it amends ("co-termed") - most upsell papers say no more than
    // that. Without this they all read Incomplete, so a refresh could never
    // replace an older row (Macquarie, Tiger Global, DC kept stale increments).
    @TestVisible
    private static void coTermAmendment(Order_Form_Extraction__c row, Opportunity parentOpp, Derivations d) {
        Date startD = row.Contract_Start_Date__c;
        if (!AMEND_TYPES.contains(row.Type__c) || parentOpp == null || startD == null
                || row.Contract_End_Date__c != null || row.Contract_Length_Months__c != null
                || row.Contract_Length_Days__c != null) return;
        Date coEnd = null;
        String source = null;
        if (parentOpp.Base_Opportunity__c != null) {
            for (Order_Form_Extraction__c b : [
                SELECT Contract_End_Date__c FROM Order_Form_Extraction__c
                WHERE Opportunity__c = :parentOpp.Base_Opportunity__c AND Contract_End_Date__c != null
                  AND Extraction_Status__c IN ('Success', 'Incomplete')
                ORDER BY Is_Current__c DESC, Extracted_At__c DESC NULLS LAST
                LIMIT 1
            ]) {
                coEnd = b.Contract_End_Date__c;
                source = 'the base deal\'s order form';
            }
        }
        if (coEnd == null) {
            Contract gov = loadGoverningContract(parentOpp);
            if (gov != null && gov.EndDate != null) {
                coEnd = gov.EndDate;
                source = 'governing Contract ' + gov.ContractNumber;
            }
        }
        if (coEnd == null || coEnd < startD) return;
        row.Contract_End_Date__c = coEnd;
        row.End_Date_Source__c = 'Derived';
        d.mark('Contract_End_Date', 'Not stated on the paper; co-termed with ' + source + ', which ends '
            + String.valueOf(coEnd) + '.');
        row.Contract_Length_Months__c = termMonths(startD, coEnd);
        d.mark('Contract_Length_Months', 'Derived from ' + String.valueOf(startD) + ' to '
            + String.valueOf(coEnd) + ' (inclusive).');
    }

    // Whole months when the inclusive term is month-aligned (a 366-day leap-year
    // term still reads 12); otherwise days x 12 / 365.25, snapped to the whole
    // month when within 0.1 so a paper that is off by a day doesn't read 11.97.
    @TestVisible
    private static Decimal termMonths(Date startD, Date endD) {
        Date after = endD.addDays(1);
        Integer k = startD.monthsBetween(after);
        if (k > 0 && startD.addMonths(k) == after) return k;
        Decimal f = (Decimal.valueOf(startD.daysBetween(endD) + 1) * 12).divide(365.25, 6, RoundingMode.HALF_UP);
        Decimal whole = f.setScale(0, RoundingMode.HALF_UP);
        return (whole >= 1 && (f - whole).abs() <= 0.1) ? whole : f.setScale(2, RoundingMode.HALF_UP);
    }

    // Annualised ARR, amendment increments / resulting totals, credits per year
    // and the effective credit rate.
    private static void computeEconomics(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                         Opportunity parentOpp, Derivations d, List<OrderFormLines.Line> lines) {
        // Reset everything computed below so an in-place refresh never keeps a
        // stale value from the previous extraction.
        row.Annual_Recurring_Revenue__c = null;
        row.Incremental_ARR__c = null;
        row.Base_ARR__c = null;
        row.Resulting_ARR__c = null;
        row.Resulting_Seats__c = null;
        row.Credits_Added__c = null;
        row.Credits_Per_Year__c = null;

        Boolean isAmend = AMEND_TYPES.contains(row.Type__c);
        Boolean isDownsell = row.Type__c == 'Downsell';
        Boolean isUpsell = row.Type__c == 'Upsell';
        Boolean creditsAreIncrement = false;
        Decimal months = row.Contract_Length_Months__c;
        String basis = row.Value_Basis__c;
        // A mid-term credit upsell (OrderFormLines.isCreditTopUp): an Upsell on a term under a
        // year that prices nothing but credits. The commitment on the paper is its ARR and its
        // total as it stands ("TCV = ARR for mid-term credit upsells" - Deal Desk, 18 Dec 2026),
        // so fees given "for the term" are not grossed up to a year. JB Capital: $14,000 for
        // 700,000 credits over the nine months left is $14,000 of ARR, not $18,666.67.
        Boolean topUp = OrderFormLines.isCreditTopUp(lines, row.Type__c, months) || creditTopUpByFields(row, lines, months);
        if (topUp && basis == 'Term') basis = 'Annual';

        // Recurring fees as written: the whole contract after this paper and/or
        // (amendments) just the change it prices. Both in the paper's Value_Basis.
        Decimal totalStated = toDecimal(extracted.get('Recurring_Fees_Stated'));
        Decimal incStated = toDecimal(extracted.get('Incremental_Recurring_Fees'));
        String totalHow = null;
        String incHow = null;
        // Haveli (Arvo): "Fees (per license per month): $100" given as the recurring
        // fees and as the licence fee. With the licences counted (on the paper, or on
        // its seat line at that price) it is the unit price: fees = price x licences.
        Decimal statedUnitPrice = toDecimal(extracted.get('Unit_Price'));
        if (statedUnitPrice != null && statedUnitPrice > 0) {
            Decimal licences = toDecimal(extracted.get('Unit_Quantity'));
            if (licences == null) licences = OrderFormLines.seatsAt(lines, statedUnitPrice);
            if (licences != null && licences > 1) {
                if (row.License_Fees__c == statedUnitPrice) {
                    row.License_Fees__c = null;
                    d.mark('License_Fees', 'The per-license price ' + statedUnitPrice + ' is not the licence fee; left blank.');
                }
                Boolean asChange = isAmend && row.Seats_Added__c != null && licences == Math.abs(row.Seats_Added__c);
                if (asChange ? incStated == statedUnitPrice : totalStated == statedUnitPrice) {
                    String how = 'Unit price ' + statedUnitPrice + ' x ' + licences
                        + ' licenses (the per-license price was given as the fee)';
                    if (asChange) { incStated = statedUnitPrice * licences; incHow = how; }
                    else { totalStated = statedUnitPrice * licences; totalHow = how; }
                }
            }
        }
        if (isAmend && totalStated != null && totalStated == incStated) {
            // Mitsui: one figure reported as both the contract total and the
            // change. It is the change - the contract after an upsell is more.
            totalStated = null;
            incHow = 'Paper gives ' + incStated + ' as both the total and the change; read as the change';
        }
        if (totalStated == null && incStated == null) {
            Decimal unitPrice = toDecimal(extracted.get('Unit_Price'));
            Decimal units = toDecimal(extracted.get('Unit_Quantity'));
            if (unitPrice != null && units != null) {
                // Priced per seat with no total written (Wells Fargo: "$930 per
                // license", 2,000 licenses): units x unit price, in Value_Basis.
                Decimal fees = unitPrice * units;
                String how = 'Unit price ' + unitPrice + ' x ' + units + ' units';
                if (isAmend && row.Seats_Added__c != null && units == Math.abs(row.Seats_Added__c)) {
                    incStated = fees;
                    incHow = how;
                } else {
                    totalStated = fees;
                    totalHow = how;
                }
            } else if (row.License_Fees__c != null || row.Platform_Connection_Fee__c != null) {
                totalStated = nz(row.License_Fees__c) + nz(row.Platform_Connection_Fee__c);
                totalHow = 'License_Fees ' + nz(row.License_Fees__c) + ' + Hosting Fee ' + nz(row.Platform_Connection_Fee__c);
            } else if (extracted.get('Annual_Recurring_Revenue') != null) {
                // Older prompt: an already-annual figure for the whole contract.
                totalStated = toDecimal(extracted.get('Annual_Recurring_Revenue'));
                basis = 'Annual';
            } else if (!isAmend && basis == 'Term' && row.Type__c != 'Pilot' && months != null && months >= 6
                    && row.Total_Contract_Value__c != null && row.Total_Contract_Value__c > 0
                    && row.Professional_Service_Fees__c == null) {
                // Partners Capital: one "$7,500" for the 12-month term, reported only as
                // TCV. With no recurring line and no one-time fee it is the
                // subscription fee for the term.
                totalStated = row.Total_Contract_Value__c;
                totalHow = 'Total_Contract_Value ' + totalStated + ' (the paper\'s only fee)';
            }
        }
        Decimal feeFactor = annualFactor(basis, months);
        Decimal totalAnnual = annualiseFee(totalStated, basis, months);
        Decimal incAnnual = annualiseFee(incStated, basis, months);
        Boolean scaled = basis == 'Term' || basis == 'Monthly' || basis == 'Quarterly';
        String termNote = basisNote(basis, months);

        // Credit commitments are always ARR (Raheel, 15 Dec 2026). Oppenheimer: "Platform
        // Fee: USD $345,000 per year" beside "Credit Commitment: USD $628,450 for the Initial
        // Subscription Period". The paper's fees are given in one basis, so the stated
        // recurring total was the platform fee alone and ARR left out the commitment. The
        // paper's recurring figure - its total, or on an upsell the increment it prices - is
        // checked for the commitment (withCommitCounted) and, when it was left out, the
        // commitment is added - annualised, except on a mid-term upsell, where a commitment
        // written for the term counts as it stands (OrderFormLines.isMidTermUpsell). A figure
        // that may already include it is left as stated; checkStatedSplit and the review flag
        // one that does not add up.
        String commitNote = null;
        String commitDoubt = null;
        Boolean commitInIncrement = false;
        Decimal commitAnnual = (row.Credit_Commit_Fee__c != null && row.Credit_Commit_Fee__c > 0)
            ? row.Credit_Commit_Fee__c
            : OrderFormLines.annualFor(lines, new Set<String>{ 'Paid Credits' });
        fillHostingFee(row, extracted, lines, basis, commitAnnual, d);
        Decimal hostingAnnual = row.Platform_Connection_Fee__c != null
            ? annualiseFee(row.Platform_Connection_Fee__c, basis, months)
            : OrderFormLines.annualFor(lines, new Set<String>{ 'Hosting' });
        Decimal otherAnnual = OrderFormLines.annualFor(lines, OrderFormLines.OTHER_RECURRING);
        if (commitAnnual != null && commitAnnual > 0) {
            Decimal withoutCommit = nz(annualiseFee(row.License_Fees__c, basis, months)) + nz(hostingAnnual)
                + nz(otherAnnual);
            Decimal lineTotal = OrderFormLines.recurringAnnual(lines);
            Decimal creditLines = OrderFormLines.annualFor(lines, new Set<String>{ 'Paid Credits' });
            Boolean linesPriceCredits = creditLines != null && creditLines > 0;
            // Only a paper that is not an amendment may be read further: a rider can
            // restate the whole contract's commitment beside the change it prices.
            Boolean ownPaper = !isAmend && row.Is_Amendment__c != true;
            Decimal feesAlone = totalAnnual;
            Decimal feesWithCommit = (totalAnnual == null && incAnnual != null) ? null
                : withCommitCounted(totalAnnual, commitAnnual, withoutCommit, lineTotal, linesPriceCredits, ownPaper);
            // The cross-check on a term of a year or less: over the term, the total
            // contract value comes to the fees with the commitment (Oppenheimer: $901,575
            // over 9.5 months = $1,138,831.58 a year). Where it comes to the fees alone,
            // the commitment is not charged on top of them, and the ARR is left as stated.
            if (feesWithCommit != null && feesAlone != null && row.Is_Amendment__c != true
                    && tcvPerYearIs(row, months, feesAlone) && !tcvPerYearIs(row, months, feesWithCommit)) {
                commitDoubt = 'Credit commitment ' + commitAnnual + ' a year not added: the total contract value '
                    + row.Total_Contract_Value__c + ' over ' + months + ' months comes to the recurring fees '
                    + feesAlone + ' a year without it - verify whether the commitment is charged on top.';
                feesWithCommit = null;
            } else if (feesWithCommit != null) {
                totalAnnual = feesWithCommit;
            } else if (isAmend) {
                feesAlone = incAnnual;
                feesWithCommit = withCommitCounted(incAnnual, commitAnnual, withoutCommit, lineTotal,
                    linesPriceCredits, false);
                // A mid-term credit upsell prices nothing but the credits it adds: with no
                // increase stated, the commitment is the increase (Qube: $4,000 for 200,000
                // credits, Incremental ARR left blank).
                if (feesWithCommit == null && incAnnual == null && totalAnnual == null && topUp
                        && !OrderFormLines.restatesTotal(lines)) {
                    feesWithCommit = commitAnnual;
                }
                if (feesWithCommit != null) {
                    incAnnual = feesWithCommit;
                    commitInIncrement = true;
                }
            }
            if (feesWithCommit != null) {
                commitNote = (feesAlone == null
                        ? 'No recurring fee besides the credit commitment ' + commitAnnual + ' a year'
                        : 'Recurring fees ' + feesAlone + ' a year + credit commitment ' + commitAnnual
                            + ' a year, which the stated fees left out')
                    + ' = ' + feesWithCommit + ' per year (credit commitments are always ARR)'
                    + (lineTotal == null ? '.' : '; the order form\'s lines add up to ' + lineTotal + '.')
                    + (topUp ? ' ' + CREDIT_TOP_UP + ': the commitment counts as it stands, not prorated or grossed up '
                        + 'for the ' + months + ' months left.'
                        : OrderFormLines.hasCreditBlock(lines, row.Type__c, months) ? ' The commitment is written for '
                            + 'the term: a credit purchase on a mid-term upsell counts as it stands, not annualised.' : '');
                d.commitAddedToArr = true;
            }
        }

        // A multi-year deal's ARR is its terminal ARR: the recurring fees in force in its last
        // phase (Raheel, 15 Dec 2026). TD's CIB order form: year one $1,571,900 platform +
        // $2,488,800 credits + $100,000 hosting = $4,160,700; from December 30, 2027 $1,634,776 +
        // $2,928,000 + hosting = $4,662,776. The stated fees are first placed against the
        // paper's phases (Ramp_Schedule): year one gains each step-up the phases state, and
        // fees that do not change (hosting) carry through; a total that is already the last
        // phase is left; one that adds every contract year together (Truist: $900,742.50 +
        // $1,116,000 given as "TOTAL $2,017,942.50") becomes the last year's fees. A total
        // that fits none of these is left as stated and marked.
        String terminalNote = null;
        String terminalDoubt = null;
        if (totalAnnual != null && isMultiYear(row)) {
            RampRead ramp = readRamp(row.Ramp_Schedule__c, row.Contract_Start_Date__c,
                annualiseFee(row.License_Fees__c, basis, months), commitAnnual);
            if (ramp != null && ramp.stepUp != null) {
                TerminalRead t = terminalFrom(totalAnnual, ramp, nz(hostingAnnual) + nz(otherAnnual));
                String fromWhen = ramp.fromDate == null ? '' : ' from ' + ramp.fromDate;
                String steps = String.join(ramp.how, '; ');
                if (t == null) {
                    terminalDoubt = 'Multi-year: the paper\'s phases state ' + ramp.startSum + ' a year at the start and '
                        + ramp.endSum + fromWhen + ', but the stated fees ' + totalAnnual
                        + ' match neither - terminal ARR not derived; verify.';
                } else {
                    if (t.reading == 'start') {
                        terminalNote = 'Terminal ARR: the terminal run rate' + fromWhen + ' is ' + t.arr
                            + ' per year; contract year 1 is ' + t.yearOne + ' (' + steps + ').';
                    } else if (t.reading == 'end') {
                        terminalNote = 'Terminal ARR: the stated fees ' + totalAnnual + ' are already the terminal run rate'
                            + fromWhen + '; contract year 1 is ' + t.yearOne + ' (' + steps + ').';
                    } else {
                        terminalNote = 'Terminal ARR: the stated fees ' + totalAnnual + ' are '
                            + (t.reading == 'term' ? 'every contract year added together' : 'the contract years\' average')
                            + '; the terminal run rate' + fromWhen + ' is ' + t.arr + ' per year; contract year 1 is '
                            + t.yearOne + ' (' + steps + ').';
                    }
                    d.yearOneFees = t.yearOne;
                    totalAnnual = t.arr;
                }
            }
        }
        // Why the ARR is what it is, for the evidence: the last rule applied, then any doubt.
        String ruleNote = terminalNote != null
            ? (commitNote != null && !commitInIncrement ? commitNote + ' ' : '') + terminalNote
            : (commitNote != null && !commitInIncrement ? commitNote : null);
        String doubtNote = commitDoubt == null ? terminalDoubt
            : (terminalDoubt == null ? commitDoubt : commitDoubt + ' ' + terminalDoubt);

        Contract gov = isAmend ? loadGoverningContract(parentOpp) : null;

        if (!isAmend && row.Type__c == 'Pilot' && totalAnnual != null && (months == null || months < 12)) {
            // Interpath: a 32-day pilot's fee annualised x12 into $87,876 of ARR. A pilot's fee is
            // what the pilot costs, not recurring revenue: it is the trial price; ARR stays blank.
            if (row.Trial_Price__c == null && totalStated != null) {
                row.Trial_Price__c = totalStated;
                row.Paid_Trial__c = totalStated > 0;
                d.mark('Trial_Price', 'The pilot\'s fee as written (' + totalStated
                    + (basis == null ? '' : ', ' + basis) + ') is its trial price.');
            }
            d.mark('Annual_Recurring_Revenue', 'Not set: the pilot\'s fee ' + totalStated + termNote
                + ' is not recurring revenue.');
            totalAnnual = null;
        }
        if (!isAmend) {
            row.Annual_Recurring_Revenue__c = totalAnnual;
            if (totalAnnual != null) {
                String why = ruleNote;
                if (why == null && (totalHow != null || scaled)) {
                    why = (totalHow != null ? totalHow : String.valueOf(totalStated)) + termNote + ' = ' + totalAnnual
                        + ' per year.';
                }
                if (doubtNote != null) why = (why == null ? '' : why + ' ') + doubtNote;
                if (why != null) d.mark('Annual_Recurring_Revenue', why);
            }
            computeIncrementalARR(row, parentOpp, d);
        } else {
            Baseline base = resolveAmendmentBaseline(row, parentOpp, gov, totalAnnual,
                row.Seat_Licenses__c, row.Credits_Purchased__c);
            Decimal baseArr = base.arr;
            String baseSrc = base.arrSource;
            Boolean restatesContract = false;   // the increment is the stated total minus the prior position
            Boolean standsAlone = false;        // an order form of its own with no prior position
            Decimal inc = incAnnual;
            if (inc != null && isDownsell && inc > 0) inc = -inc;
            if (inc != null && (scaled || incHow != null)) {
                d.mark('Incremental_ARR', (incHow != null ? incHow : String.valueOf(incStated))
                    + termNote + ' = ' + inc + ' per year.');
            }
            if (inc != null && commitInIncrement) d.mark('Incremental_ARR', commitNote);
            if (isUpsell && inc == null && totalAnnual != null && baseArr != null && totalAnnual < baseArr) {
                // JPM PE: a new 50-seat schedule's "Total Annual Fee $46,250" under
                // a $4.2M contract. An upsell cannot shrink ARR, so the paper's
                // "total" is its own increment.
                inc = totalAnnual;
                d.mark('Incremental_ARR', 'Paper total ' + totalAnnual + ' is below ' + baseSrc + ' ' + baseArr
                    + '; an upsell cannot reduce ARR, so it is read as the increment.'
                    + (commitNote == null || commitInIncrement ? '' : ' ' + commitNote)
                    + (terminalNote == null ? '' : ' ' + terminalNote));
                totalAnnual = null;
            }
            if (totalAnnual != null) {
                row.Resulting_ARR__c = totalAnnual;
                row.Annual_Recurring_Revenue__c = totalAnnual;
                String why = ruleNote;
                if (why == null && (totalHow != null || scaled)) {
                    why = (totalHow != null ? totalHow : String.valueOf(totalStated)) + termNote + ' = ' + totalAnnual
                        + ' per year.';
                }
                if (doubtNote != null) why = (why == null ? '' : why + ' ') + doubtNote;
                if (why != null) d.mark('Resulting_ARR', why);
                // The rule that moved the ARR off the stated fees is shown on the ARR too.
                if (ruleNote != null || doubtNote != null) d.mark('Annual_Recurring_Revenue', why);
                if (inc == null && baseArr != null) {
                    inc = totalAnnual - baseArr;
                    row.Base_ARR__c = baseArr;
                    restatesContract = true;
                    d.mark('Incremental_ARR', 'Paper restates contract ARR ' + totalAnnual + '; minus '
                        + baseSrc + ' ' + baseArr + ' = ' + inc + '.');
                } else if (inc == null && isUpsell && row.Is_Amendment__c != true
                        && row.Model_Type__c == 'New Business') {
                    // Oppenheimer IBD: a full order form for a new group (230 users beside the
                    // 56-seat Equity Research contract), closed on an Upsell opportunity. The
                    // paper reads as new business and the deal has no prior position - no base
                    // opportunity, no earlier paper on its contract - so all of it is the increase.
                    Opportunity renewal = renewalSoldWith(parentOpp);
                    if (renewal == null) {
                        inc = totalAnnual;
                        standsAlone = true;
                        d.mark('Incremental_ARR', OWN_ORDER_FORM + ': the paper reads as New Business and no prior '
                            + 'position was found for the deal (no base opportunity, no earlier paper on its contract), '
                            + 'so all of its ARR ' + totalAnnual + ' is the increase. If it adds to a contract the account '
                            + 'already holds, set the Base Opportunity and re-extract.');
                    } else {
                        // Gilder Gagnon: a renewal (21,000) and its "Renewal Upsell" (9,000) closed
                        // the same day on one paper of 30,000. That paper is not the upsell's own
                        // order form: its 30,000 is not the increase, nor its 10 seats the seats added.
                        d.mark('Incremental_ARR', SOLD_WITH_RENEWAL + ' [' + renewal.Name + '] (closing '
                            + String.valueOf(renewal.CloseDate) + '), so this paper is not an order form of the '
                            + 'upsell\'s own and its ARR ' + totalAnnual + ' is not all the increase. The renewal + '
                            + 'upsell split sets the increase once both are read: the paper\'s total minus what the '
                            + 'renewal booked.');
                    }
                }
            } else if (inc != null && baseArr != null) {
                row.Base_ARR__c = baseArr;
                row.Resulting_ARR__c = baseArr + inc;
                row.Annual_Recurring_Revenue__c = row.Resulting_ARR__c;
                d.mark('Resulting_ARR', baseSrc + ' ' + baseArr + ' + incremental ' + inc + ' = '
                    + row.Resulting_ARR__c + '.');
            }
            row.Incremental_ARR__c = inc;

            // Seats: Seat_Licenses is the stated TOTAL after the change, Seats_Added the stated change.
            Decimal added = row.Seats_Added__c;
            if (added != null && isDownsell && added > 0) { added = -added; row.Seats_Added__c = added; }
            Decimal baseSeats = base.seats;
            Decimal totalSeats = row.Seat_Licenses__c;
            String seatsWhy = '';
            Boolean pricesOnlyChange = extracted.get('Recurring_Fees_Stated') == null
                && extracted.get('Incremental_Recurring_Fees') != null;
            if (added != null && added == totalSeats && baseSeats != null && baseSeats > 0) {
                if (pricesOnlyChange) {
                    // Goldman / DCA supplement: a paper that prices only the users it
                    // adds gives their count once - it is the change, not a total.
                    totalSeats = null;
                } else {
                    // JPM true-up: 819 reported as both the total and the change.
                    added = null;
                    row.Seats_Added__c = null;
                    seatsWhy = ' (the paper gave ' + totalSeats + ' as both the total and the change)';
                }
            }
            if (isUpsell && restatesContract && row.Is_Amendment__c != true && added == null && totalSeats != null
                    && baseSeats != null && totalSeats < baseSeats) {
                // William Blair: a paper that restates the contract ($3.53M against $1M before)
                // at 900 users where the prior paper had 1,000. Its seat count is the
                // contract's total like its fees - not 900 more on top (1,900).
                row.Resulting_Seats__c = totalSeats;
                if (base.seatsFromPaper) {
                    row.Seats_Added__c = 0;
                    d.mark('Seats_Added', RESTATES_SEATS + ' ' + totalSeats + ' seats, as it restates its ARR ('
                        + base.seatsSource + ' ' + baseSeats + '): they are the contract\'s total, not seats added '
                        + 'on top - none are added.');
                } else {
                    // Raymond James: the live Contract's 810 already counted this deal's 750. The
                    // note does not start with RESTATES_SEATS: a re-derivation leaves these seats.
                    d.mark('Resulting_Seats', 'Paper states ' + totalSeats + ' seats and restates the contract\'s ARR, '
                        + 'so they are the contract\'s total. ' + base.seatsSource + ' ' + baseSeats
                        + ' may already count this deal, so the seats added are not derived.');
                }
            } else if (isUpsell && added == null && totalSeats != null && baseSeats != null && totalSeats < baseSeats) {
                // A new schedule's own seat count, not the contract's total.
                row.Seats_Added__c = totalSeats;
                row.Resulting_Seats__c = baseSeats + totalSeats;
                d.mark('Seats_Added', 'Paper states ' + totalSeats + ' seats, below ' + base.seatsSource + ' '
                    + baseSeats + '; an upsell cannot reduce seats, so they are the seats added.');
                d.mark('Resulting_Seats', base.seatsSource + ' ' + baseSeats + ' + ' + totalSeats
                    + ' added = ' + row.Resulting_Seats__c + '.');
            } else if (totalSeats != null) {
                row.Resulting_Seats__c = totalSeats;
                if (added == null && baseSeats != null) {
                    row.Seats_Added__c = totalSeats - baseSeats;
                    d.mark('Seats_Added', 'Paper states ' + totalSeats + ' seats in total; minus '
                        + base.seatsSource + ' ' + baseSeats + ' = ' + row.Seats_Added__c + '.' + seatsWhy);
                }
            } else if (added != null && baseSeats != null) {
                row.Resulting_Seats__c = baseSeats + added;
                d.mark('Resulting_Seats', base.seatsSource + ' ' + baseSeats + ' + ' + added
                    + ' added = ' + row.Resulting_Seats__c + '.');
            }
            if (standsAlone && row.Seats_Added__c == null && baseSeats == null && totalSeats != null && totalSeats > 0) {
                row.Seats_Added__c = totalSeats;
                d.mark('Seats_Added', 'An order form of its own with no prior position: its ' + totalSeats
                    + ' seats are all added.');
            }
            // Seat_Licenses is the seat count on this paper: for one that lists only
            // the users it adds, that number (Resulting_Seats holds the total).
            if (isUpsell && row.Seat_Licenses__c == null && row.Seats_Added__c != null && row.Seats_Added__c > 0) {
                row.Seat_Licenses__c = row.Seats_Added__c;
                d.mark('Seat_Licenses', 'The paper lists only the ' + row.Seats_Added__c + ' users it adds, shown as its seats'
                    + (row.Resulting_Seats__c == null ? '.' : '; ' + row.Resulting_Seats__c + ' in total after it.'));
            }

            // Credits: Credits_Purchased is the stated TOTAL, Credits_Added the stated change.
            Decimal cAdded = toDecimal(extracted.get('Credits_Added'));
            if (cAdded != null && isDownsell && cAdded > 0) cAdded = -cAdded;
            Decimal baseCredits = base.credits;
            // DCA supplement: a paper that prices only the change and carries its own
            // credit commitment is buying the credits it lists.
            Boolean buysOwnCredits = extracted.get('Recurring_Fees_Stated') == null
                && extracted.get('Incremental_Recurring_Fees') != null
                && row.Credit_Commit_Fee__c != null && row.Credit_Commit_Fee__c > 0;
            if (cAdded != null && cAdded == row.Credits_Purchased__c && baseCredits != null && baseCredits > 0) {
                if (buysOwnCredits) {
                    creditsAreIncrement = true;
                    d.mark('Credits_Added', 'Paper gives ' + cAdded + ' as both the total and the change; it prices '
                        + 'only the change and its credit commitment buys these credits, so they are the credits added.');
                } else {
                    cAdded = null;   // same figure as total and change: derive the change
                }
            }
            if (isUpsell && cAdded == null && row.Credits_Purchased__c != null && baseCredits != null
                    && row.Credits_Purchased__c < baseCredits) {
                // The paper's own credit block, not the contract's new total.
                cAdded = row.Credits_Purchased__c;
                creditsAreIncrement = true;
                d.mark('Credits_Added', 'Paper states ' + cAdded + ' credits, below ' + base.creditsSource + ' '
                    + baseCredits + '; an upsell cannot reduce credits, so they are the credits added.');
            } else if (cAdded == null && row.Credits_Purchased__c != null && baseCredits != null) {
                cAdded = row.Credits_Purchased__c - baseCredits;
                d.mark('Credits_Added', 'Paper states ' + row.Credits_Purchased__c + ' credits in total; minus '
                    + base.creditsSource + ' ' + baseCredits + ' = ' + cAdded + '.');
            }
            row.Credits_Added__c = cAdded;
        }

        // Peel Hunt, DCA renewal: the paper prices its credits on their own line
        // ("Credit Commitment: USD $46,000.00 per year") but the read missed it, so
        // the licence fee - the seats' price - was priced against the credits. The
        // stated recurring total quotes the line: what it leaves after the licence
        // and hosting fees is the commitment.
        Decimal statedTotal = toDecimal(extracted.get('Recurring_Fees_Stated'));
        String totalQuote = evidenceQuote(extracted, 'Recurring_Fees_Stated');
        Decimal creditLine = OrderFormLines.annualFor(lines, new Set<String>{ 'Paid Credits' });
        Decimal otherLines = OrderFormLines.annualFor(lines, OrderFormLines.OTHER_RECURRING);
        if (row.Credit_Commit_Fee__c == null && creditLine != null && creditLine > 0) {
            row.Credit_Commit_Fee__c = creditLine;
            d.mark('Credit_Commit_Fee', 'Not read on its own; the order form\'s paid credits line is ' + creditLine + ' a year.');
        }
        // "TCV = ARR for mid-term credit upsells" (Deal Desk, 18 Dec 2026). Grandview: "$4,000.00
        // per year ... payable annually in advance" for 200,000 credits, co-termed over the 9.5
        // months left. The commitment is paid in full, so with no total written on the paper it
        // is the total - where the paper's credit lines come to the commitment.
        if (topUp && row.Total_Contract_Value__c == null && row.Credit_Commit_Fee__c != null
                && row.Credit_Commit_Fee__c > 0 && creditLine != null && near(creditLine, row.Credit_Commit_Fee__c, 0.01)) {
            row.Total_Contract_Value__c = row.Credit_Commit_Fee__c;
            d.mark('Total_Contract_Value', CREDIT_TOP_UP + ': no total is written on the paper; the credit commitment '
                + row.Credit_Commit_Fee__c + ' is paid in full, not prorated for the ' + months + ' months left, so it is '
                + 'the total (TCV = ARR).');
        }
        // Seats added mid-term are prorated; a credit purchase aside from them is charged in
        // full (Raheel, 18 Dec 2026). Cinven: "USD $21,867.12" is the nine users' $25,500 a
        // year over the 313 days left; the $20,000 Additional Credit Commitment is charged on
        // top, and the deal is booked at $41,867. Where the stated total is the prorated fees
        // alone, the commitment the ARR counts is added to it.
        Decimal proratedFees = nz(annualiseFee(row.License_Fees__c, basis, months)) + nz(hostingAnnual) + nz(otherAnnual);
        if (!topUp && OrderFormLines.isMidTermUpsell(row.Type__c, months) && commitDoubt == null && proratedFees > 0
                && row.Total_Contract_Value__c != null && row.Total_Contract_Value__c > 0
                && row.Credit_Commit_Fee__c != null && row.Credit_Commit_Fee__c > row.Total_Contract_Value__c * 0.03
                && near(row.Total_Contract_Value__c, (proratedFees * months).divide(12, 2, RoundingMode.HALF_UP), 0.01)) {
            Decimal statedValue = row.Total_Contract_Value__c;
            row.Total_Contract_Value__c = statedValue + row.Credit_Commit_Fee__c;
            d.mark('Total_Contract_Value', CREDITS_ON_TOP + ': the paper\'s ' + statedValue + ' is the recurring fees '
                + proratedFees + ' a year prorated over the ' + months + ' months left. The credit commitment '
                + row.Credit_Commit_Fee__c + ' is a purchase aside from the seats, charged in full, so the total is '
                + row.Total_Contract_Value__c + '.');
        }
        if (row.Credit_Commit_Fee__c == null && statedTotal != null && row.License_Fees__c != null
                && (basis == null || basis == 'Annual')
                && (row.Credits_Purchased__c != null || row.Credits_Added__c != null)
                && totalQuote != null && totalQuote.toLowerCase().contains('credit')) {
            Decimal rest = statedTotal - row.License_Fees__c - nz(row.Platform_Connection_Fee__c) - nz(otherLines);
            if (rest > 0) {
                row.Credit_Commit_Fee__c = rest;
                d.mark('Credit_Commit_Fee', 'Not read on its own; the stated recurring fees ' + statedTotal
                    + ' quote a credit commitment: ' + statedTotal + ' - licence ' + row.License_Fees__c
                    + (row.Platform_Connection_Fee__c == null ? '' : ' - hosting ' + row.Platform_Connection_Fee__c)
                    + (otherLines == null ? '' : ' - other lines (Arvo, data) ' + otherLines)
                    + ' = ' + rest + '.');
            }
        }

        // DCA supplement: an amendment's credits with no period stated, on a term
        // under a year, are the paper's credits for that term.
        if (isAmend && row.Credits_Period__c == null && months != null && months < 12
                && (row.Credits_Purchased__c != null || row.Credits_Added__c != null)) {
            row.Credits_Period__c = 'contract';
            d.mark('Credits_Period', 'No period stated; the credits are for this paper\'s ' + months + '-month term.');
        }

        // Credits per year (the contract's allocation; null when only an increment is priced).
        Decimal creditFac = creditFactor(row.Credits_Period__c, months);
        row.Credits_Per_Year__c = creditsAreIncrement
            ? null : creditsPerYear(row.Credits_Purchased__c, row.Credits_Period__c, months);
        if (row.Credits_Per_Year__c != null) {
            if (row.Credits_Period__c != 'year') {
                d.mark('Credits_Per_Year', row.Credits_Purchased__c + ' credits per ' + row.Credits_Period__c
                    + (row.Credits_Period__c == 'contract' ? ' (' + months + '-month term)' : '')
                    + ' = ' + row.Credits_Per_Year__c + ' per year.');
            }
        }

        // Committed price per credit, when the paper doesn't state one and prices its
        // credits on their own (not where they come with the seats - see below).
        if (row.Credit_Rate__c == null) {
            Decimal fee = (row.License_Fees__c != null) ? row.License_Fees__c : totalStated;
            Decimal credits = row.Credits_Purchased__c;
            String period = row.Credits_Period__c;
            Decimal incCredits = row.Credits_Added__c;   // stated or derived above; null off amendments
            Boolean feeIsChange = false;
            if (incStated != null && (fee == null || (credits == null && incCredits != null))) {
                // The paper prices only the change (Lazard FA: "$316,350 per year for
                // the Credit Allocation"): pair that fee with the credits it buys -
                // the increment when known, else the paper's own credit figure.
                fee = incStated;
                feeIsChange = true;
                if (incCredits != null) credits = incCredits;
            }
            // Cantor: "Credit Commitment: USD $410,000 per year" beside the licence fee -
            // the commitment is what buys the credits, so it prices them. Always annual.
            Boolean usesCommitFee = row.Credit_Commit_Fee__c != null && row.Credit_Commit_Fee__c > 0;
            Decimal rateFeeFactor = feeFactor;
            if (usesCommitFee) {
                fee = row.Credit_Commit_Fee__c;
                rateFeeFactor = 1;
                // The commitment is "for the Credit Allocation set forth above": the
                // paper's own credit figure, never one derived against the contract.
                Decimal statedAdded = toDecimal(extracted.get('Credits_Added'));
                if (statedAdded != null && statedAdded > 0) credits = statedAdded;
                else if (row.Credits_Purchased__c != null) credits = row.Credits_Purchased__c;
            }
            // DCA / ATLAS: on a term shorter than a year the credits are counted for
            // that term and the commitment is their charge, even when labelled "per
            // year" ($320,414 for 16,020,723 credits = $0.02): the two divide directly.
            Boolean stubCommit = usesCommitFee && period == 'contract' && months != null && months < 12;
            Boolean bothTerm = !usesCommitFee && basis == 'Term' && period == 'contract';
            Decimal rate = stubCommit
                ? creditRate(fee, 1, credits, 1, false)
                : creditRate(fee, rateFeeFactor, credits, creditFac, bothTerm);
            // Montgomery Street: "Platform Fee: USD $200,475.00 per year for the number of
            // Authorized Users and Credits set forth above" - 27 users at $7,425 each. One
            // fee buys the seats and the credits that come with them, so fee / credits
            // ($0.0286, above the paper's $0.02 overage) is a price nobody agreed. A rate
            // is worked out only where the paper prices credits on their own: a credit
            // commitment, or a fee on a paper with no seats (Lazard FA's credit top-up).
            // The seats the fee buys: those added when it prices only the change, else
            // the seats on the paper - whichever of the two the paper gives. A top-up that
            // adds no seats (Seats_Added 0) still prices its credits on their own.
            Decimal seatsPriced = feeIsChange
                ? (row.Seats_Added__c != null ? row.Seats_Added__c : row.Seat_Licenses__c)
                : (row.Seat_Licenses__c != null ? row.Seat_Licenses__c : row.Seats_Added__c);
            Boolean withSeats = !usesCommitFee && seatsPriced != null && seatsPriced != 0;
            if (rate != null && withSeats) {
                d.mark('Credit_Rate', CREDITS_WITH_SEATS + ': one fee of ' + fee + ' buys ' + seatsPriced
                    + ' seats and ' + credits + ' credits, and the paper prices no credits on their own ('
                    + rate + ' a credit if divided).');
            } else if (rate != null && rate > MAX_DERIVED_CREDIT_RATE) {
                // William Blair: a $500k licence over a 250,000-credit allowance is $2 a
                // credit - the fee buys seats, not the credits. Not a rate.
                d.mark('Credit_Rate', 'Not derived: fee ' + fee + ' / ' + credits + ' credits = ' + rate
                    + ' per credit is implausible (the fee likely buys seats, not credits).');
            } else if (rate != null) {
                row.Credit_Rate__c = rate;
                d.mark('Credit_Rate', 'Derived: ' + (usesCommitFee ? 'credit commitment fee ' : 'committed fee ') + fee
                    + (stubCommit ? ' for the ' + months + '-month term' : ' (' + (usesCommitFee || basis == null ? 'Annual' : basis) + ')')
                    + ' / ' + credits + ' credits (' + period + ') = ' + rate + ' per credit.');
            }
        }

        // Credits_Purchased shows the credits on this paper, as Seat_Licenses shows
        // its seats: for a supplement that lists only the paid credits it adds,
        // that figure (DCA: 16,020,723). Set last - the rate, per-year figure and
        // contract totals above work from Credits_Added on an amendment.
        if (isUpsell && row.Credits_Purchased__c == null && row.Credits_Added__c != null && row.Credits_Added__c > 0) {
            row.Credits_Purchased__c = row.Credits_Added__c;
            d.mark('Credits_Purchased', 'The paper lists only the ' + row.Credits_Added__c
                + ' paid credits it adds, shown as its credits.');
        }
    }

    // How a fee in this basis was scaled to a year, for the evidence text.
    private static String basisNote(String basis, Decimal months) {
        if (basis == 'Monthly') return ' per month, x 12';
        if (basis == 'Quarterly') return ' per quarter, x 4';
        if (basis == 'Term' && months != null) return ' stated for the ' + months + '-month term, x 12/' + months;
        return '';
    }

    @TestVisible
    private static Decimal creditRate(Decimal fee, Decimal feeFactor, Decimal credits,
                                      Decimal creditFactor, Boolean bothTerm) {
        if (fee == null || credits == null || fee <= 0 || credits <= 0) return null;
        if (feeFactor != null && creditFactor != null) {
            return (fee * feeFactor).divide(credits * creditFactor, 6, RoundingMode.HALF_UP);
        }
        // Both figures cover the same whole term but its length is unknown - the
        // ratio is basis-invariant, so divide directly.
        if (bothTerm) return fee.divide(credits, 6, RoundingMode.HALF_UP);
        return null;
    }

    // Annual figures pass through; Term figures scale by 12 / term months (null
    // when the term length is unknown). A missing basis is treated as annual.
    @TestVisible
    private static Decimal annualFactor(String basis, Decimal months) {
        if (basis == 'Monthly') return 12;
        if (basis == 'Quarterly') return 4;
        if (basis != 'Term') return 1;
        if (months == null || months <= 0) return null;
        return Decimal.valueOf(12).divide(months, 10, RoundingMode.HALF_UP);
    }

    @TestVisible
    private static Decimal creditFactor(String period, Decimal months) {
        if (period == 'year') return 1;
        if (period == 'month') return 12;
        if (period == 'quarter') return 4;
        if (period == 'contract') {
            return (months == null || months <= 0) ? null : Decimal.valueOf(12).divide(months, 10, RoundingMode.HALF_UP);
        }
        return null;
    }

    // A term over 12 months (stated, or from the dates).
    @TestVisible
    private static Boolean isMultiYear(Order_Form_Extraction__c row) {
        if (row.Contract_Length_Months__c != null) return row.Contract_Length_Months__c > 12;
        if (row.Contract_Start_Date__c != null && row.Contract_End_Date__c != null) {
            return row.Contract_Start_Date__c.daysBetween(row.Contract_End_Date__c) > 366;
        }
        return false;
    }

    // What the paper's phases (Ramp_Schedule) say about the fees a year - the platform fee
    // and the credit commitment, each where both ends are known.
    @TestVisible
    private class RampRead {
        public Decimal startSum = 0;     // in force at the start
        public Decimal endSum = 0;       // in force in the last phase
        public Decimal stepUp;           // endSum - startSum; null when the fees do not change
        public Decimal phaseTotal = 0;   // every phase that states a fee, added together
        public Integer feePhases = 0;
        public String fromDate;          // when the last change takes effect
        public List<String> how = new List<String>();   // one line per fee that changes
    }

    /**
     * The paper's phases read into a RampRead. Year one is the phase in force at the
     * start (within a month of it), else the licence fee / commitment given; the end is
     * the last later phase that states a fee. A phase that states one fee carries the
     * other forward. Null without at least two phases.
     */
    @TestVisible
    private static RampRead readRamp(String rampJson, Date start, Decimal yearOnePlatform, Decimal yearOneCredit) {
        if (String.isBlank(rampJson)) return null;
        List<Object> raw;
        try {
            raw = (List<Object>) JSON.deserializeUntyped(rampJson);
        } catch (Exception e) {
            return null;
        }
        if (raw == null || raw.size() < 2) return null;
        // Date order (YYYY-MM-DD sorts as text).
        List<String> keys = new List<String>();
        Map<String, Map<String, Object>> byKey = new Map<String, Map<String, Object>>();
        Integer n = 0;
        for (Object o : raw) {
            if (!(o instanceof Map<String, Object>)) continue;
            Map<String, Object> step = (Map<String, Object>) o;
            String k = String.valueOf(step.get('effective_date')) + '#' + String.valueOf(n++).leftPad(3, '0');
            keys.add(k);
            byKey.put(k, step);
        }
        keys.sort();
        Date opening = start;
        if (opening == null && !keys.isEmpty()) opening = parseDate((String) byKey.get(keys[0]).get('effective_date'));
        RampRead r = new RampRead();
        Decimal startPlatform = yearOnePlatform;
        Decimal startCredit = yearOneCredit;
        Decimal lastPlatform = yearOnePlatform;
        Decimal lastCredit = yearOneCredit;
        Decimal endPlatform;
        Decimal endCredit;
        String endPlatformFrom;
        String endCreditFrom;
        for (String k : keys) {
            Map<String, Object> step = byKey.get(k);
            String effective = (String) step.get('effective_date');
            Date d = parseDate(effective);
            Decimal platform = toDecimal(step.get('platform_fee_annual'));
            Decimal credit = toDecimal(step.get('credit_commit_annual'));
            if (platform != null) lastPlatform = platform;
            if (credit != null) lastCredit = credit;
            if (platform != null || credit != null) {
                r.feePhases++;
                r.phaseTotal += nz(lastPlatform) + nz(lastCredit);
            }
            if (d == null || opening == null || d <= opening.addDays(31)) {
                if (platform != null) startPlatform = platform;
                if (credit != null) startCredit = credit;
            } else {
                if (platform != null) { endPlatform = platform; endPlatformFrom = effective; }
                if (credit != null) { endCredit = credit; endCreditFrom = effective; }
            }
        }
        Decimal up = 0;
        if (endPlatform != null && startPlatform != null && endPlatform != startPlatform) {
            up += endPlatform - startPlatform;
            r.how.add('platform fee ' + startPlatform + ' -> ' + endPlatform + ' from ' + endPlatformFrom);
            r.fromDate = endPlatformFrom;
        }
        if (endCredit != null && startCredit != null && endCredit != startCredit) {
            up += endCredit - startCredit;
            r.how.add('credit commitment ' + startCredit + ' -> ' + endCredit + ' from ' + endCreditFrom);
            if (r.fromDate == null || (endCreditFrom != null && endCreditFrom.compareTo(r.fromDate) > 0)) {
                r.fromDate = endCreditFrom;
            }
        }
        r.startSum = nz(startPlatform) + nz(startCredit);
        r.endSum = r.startSum + up;
        r.stepUp = up == 0 ? null : up;
        return r;
    }

    /**
     * The change from year one to the last phase the paper states (readRamp), a year.
     * Null when the fees do not change. Adds one line per change to how.
     */
    @TestVisible
    private static Decimal rampStepUp(String rampJson, Date start, Decimal yearOnePlatform, Decimal yearOneCredit,
                                      List<String> how) {
        RampRead r = readRamp(rampJson, start, yearOnePlatform, yearOneCredit);
        if (r == null || r.stepUp == null) return null;
        how.addAll(r.how);
        return r.stepUp;
    }

    // A multi-year paper's stated fees placed against its phases: the terminal ARR they
    // lead to, contract year 1, and how the stated figure was read.
    @TestVisible
    private class TerminalRead {
        public String reading;   // 'start', 'end', 'term' or 'mean'
        public Decimal arr;
        public Decimal yearOne;
        TerminalRead(String reading, Decimal arr, Decimal yearOne) {
            this.reading = reading;
            this.arr = arr;
            this.yearOne = yearOne;
        }
    }

    /**
     * Which year the stated fees are, by the phases (fixed = the hosting and other
     * recurring fees, which do not change and may or may not be in the stated figure):
     *  - 'start': contract year 1 - the step-up is added (TD);
     *  - 'end':   already the last phase's run rate - left as stated;
     *  - 'term':  every contract year added together - the last year's fees (Truist);
     *  - 'mean':  the contract years' average - the last year's fees.
     * A figure between year one and the last phase carries a fee the phases do not list
     * and is read as year one. Null when it fits none of these, or fits both ends.
     */
    @TestVisible
    private static TerminalRead terminalFrom(Decimal stated, RampRead ramp, Decimal fixed) {
        if (stated == null || ramp == null || ramp.stepUp == null) return null;
        Decimal share = 0.005;
        Decimal extra = fixed == null ? 0 : fixed;
        Boolean atStart = near(stated, ramp.startSum, share) || near(stated, ramp.startSum + extra, share);
        Boolean atEnd = near(stated, ramp.endSum, share) || near(stated, ramp.endSum + extra, share);
        if (atStart && atEnd) {
            // The step is within the tolerance (nothing to add), or it equals the fixed
            // fees and the two readings cannot be told apart.
            if (ramp.stepUp.abs() <= Math.max((Decimal) 1, stated.abs() * share)) {
                return new TerminalRead('end', stated, stated - ramp.stepUp);
            }
            return null;
        }
        if (atStart) return new TerminalRead('start', stated + ramp.stepUp, stated);
        if (atEnd) return new TerminalRead('end', stated, stated - ramp.stepUp);
        if (ramp.feePhases >= 2) {
            if (near(stated, ramp.phaseTotal, share)) return new TerminalRead('term', ramp.endSum, ramp.startSum);
            if (near(stated, ramp.phaseTotal + extra * ramp.feePhases, share)) {
                return new TerminalRead('term', ramp.endSum + extra, ramp.startSum + extra);
            }
            Decimal mean = ramp.phaseTotal.divide(ramp.feePhases, 2, RoundingMode.HALF_UP);
            if (near(stated, mean, share)) return new TerminalRead('mean', ramp.endSum, ramp.startSum);
            if (near(stated, mean + extra, share)) {
                return new TerminalRead('mean', ramp.endSum + extra, ramp.startSum + extra);
            }
        }
        if (stated > Math.min(ramp.startSum, ramp.endSum) && stated < Math.max(ramp.startSum, ramp.endSum)) {
            return new TerminalRead('start', stated + ramp.stepUp, stated);
        }
        return null;
    }

    // A mid-term credit upsell told from the row's own fields, where no lines were read: an
    // Upsell on a term under a year with a credit commitment and no seat or hosting fee.
    private static Boolean creditTopUpByFields(Order_Form_Extraction__c row, List<OrderFormLines.Line> lines, Decimal months) {
        return lines.isEmpty() && row.Type__c == 'Upsell' && months != null && months > 0 && months < 12
            && row.Credit_Commit_Fee__c != null && row.Credit_Commit_Fee__c > 0
            && row.License_Fees__c == null && row.Platform_Connection_Fee__c == null
            && (row.Seats_Added__c == null || row.Seats_Added__c == 0);
    }

    // Does the total contract value, over a term of a year or less, come to this figure a
    // year (within 2%)? One-time service fees are tried both inside the value and out.
    @TestVisible
    private static Boolean tcvPerYearIs(Order_Form_Extraction__c row, Decimal months, Decimal figure) {
        Decimal tcv = row.Total_Contract_Value__c;
        if (figure == null || tcv == null || tcv <= 0 || months == null || months <= 0 || months > 12) return false;
        if (near((tcv * 12).divide(months, 2, RoundingMode.HALF_UP), figure, 0.02)) return true;
        Decimal services = row.Professional_Service_Fees__c;
        return services != null && services > 0 && services < tcv
            && near(((tcv - services) * 12).divide(months, 2, RoundingMode.HALF_UP), figure, 0.02);
    }

    // TD, Oppenheimer Equity Research: "Hosting Fee: USD $100,000.00 per Contract Year" is
    // in the stated recurring fees and was read as a line, but not as the hosting fee, so
    // the split came up short. Filled only where it reconciles: the stated fees, less the
    // licence fee, the credit commitment and the other recurring lines, leave exactly the
    // hosting line (so hosting priced per contract year on several lines is not doubled) -
    // or, with no hosting line read, a remainder the stated fees' own quote names as
    // hosting (Raymond James: "Single-Tenant Hosting Fee $30,000.00").
    @TestVisible
    private static void fillHostingFee(Order_Form_Extraction__c row, Map<String, Object> extracted,
                                       List<OrderFormLines.Line> lines, String basis, Decimal commitAnnual,
                                       Derivations d) {
        if (row.Platform_Connection_Fee__c != null || (basis != null && basis != 'Annual')) return;
        Decimal stated = toDecimal(extracted.get('Recurring_Fees_Stated'));
        if (stated == null) return;
        Decimal others = nz(OrderFormLines.annualFor(lines, OrderFormLines.OTHER_RECURRING));
        Decimal rest = stated - nz(row.License_Fees__c) - nz(commitAnnual) - others;
        if (rest <= 1) return;
        String sum = stated + (row.License_Fees__c == null ? '' : ' - licence ' + row.License_Fees__c)
            + (commitAnnual == null ? '' : ' - credit commitment ' + commitAnnual)
            + (others == 0 ? '' : ' - other lines (Arvo, data) ' + others) + ' = ' + rest;
        Decimal hostLine = OrderFormLines.annualFor(lines, new Set<String>{ 'Hosting' });
        if (hostLine != null && hostLine > 0) {
            if ((rest - hostLine).abs() > 1) return;
            row.Platform_Connection_Fee__c = hostLine;
            d.mark('Platform_Connection_Fee', 'Not read on its own; the order form\'s hosting line is ' + hostLine
                + ' a year and the stated recurring fees include it: ' + sum + '.');
            return;
        }
        if (row.License_Fees__c == null || commitAnnual == null) return;
        String quote = evidenceQuote(extracted, 'Recurring_Fees_Stated');
        String said = quote == null ? '' : quote.toLowerCase();
        if (said.contains('hosting') || said.contains('single-tenant') || said.contains('single tenant')
                || said.contains('platform connection')) {
            row.Platform_Connection_Fee__c = rest;
            d.mark('Platform_Connection_Fee', 'Not read on its own; the stated recurring fees quote a hosting fee: '
                + sum + '.');
        }
    }

    // A year's recurring figure with the credit commitment counted (credit commitments are
    // always ARR), or null when the figure already counts it or it cannot be told:
    //  - the order form's lines price the credits and add up to the figure: counted;
    //  - the figure is exactly the licence, hosting and other recurring fees: left out;
    //  - ownPaper only (not an amendment), with no licence or hosting fee read: a figure
    //    below the commitment cannot include it, and no figure at all means the
    //    commitment is the only recurring fee.
    @TestVisible
    private static Decimal withCommitCounted(Decimal figure, Decimal commitAnnual, Decimal withoutCommit,
                                             Decimal lineTotal, Boolean linesPriceCredits, Boolean ownPaper) {
        if (commitAnnual == null || commitAnnual <= 0) return null;
        Boolean noFees = withoutCommit == null || withoutCommit <= 0;
        if (figure == null) return (ownPaper && noFees) ? commitAnnual : null;
        if (linesPriceCredits == true && lineTotal != null && near(lineTotal, figure, 0.01)) return null;
        if (!noFees) return near(figure, withoutCommit, 0.005) ? figure + commitAnnual : null;
        return (ownPaper && figure < commitAnnual - 1) ? figure + commitAnnual : null;
    }

    private static Boolean near(Decimal a, Decimal b, Decimal share) {
        return (a - b).abs() <= Math.max((Decimal) 1, b.abs() * share);
    }

    // Exact annualisation (value x 12 / months, rounded once) rather than
    // multiplying by a pre-rounded 12/months factor, which can land a cent off.
    @TestVisible
    private static Decimal annualiseFee(Decimal v, String basis, Decimal months) {
        if (v == null) return null;
        if (basis == 'Monthly') return v * 12;
        if (basis == 'Quarterly') return v * 4;
        if (basis != 'Term') return v;
        if (months == null || months <= 0) return null;
        return (v * 12).divide(months, 2, RoundingMode.HALF_UP);
    }

    // Also used by ContractUsageRollup to annualise an amendment's Credits_Added.
    public static Decimal creditsPerYear(Decimal credits, String period, Decimal months) {
        if (credits == null) return null;
        if (period == 'year') return credits;
        if (period == 'month') return credits * 12;
        if (period == 'quarter') return credits * 4;
        if (period == 'contract' && months != null && months > 0) {
            return (credits * 12).divide(months, 2, RoundingMode.HALF_UP);
        }
        return null;
    }

    private static Decimal nz(Decimal v) { return v == null ? 0 : v; }

    private static String asStr(Object v) { return v == null ? null : String.valueOf(v); }

    // The contract an amendment changes: the base deal's contract, else this
    // opp's own. Deliberately no account fallback - a wrong contract would yield
    // wrong increments (see the applier's BlackRock case).
    @TestVisible
    private static Contract loadGoverningContract(Opportunity parentOpp) {
        if (parentOpp == null) return null;
        Id cid = (parentOpp.Base_Opportunity__r != null && parentOpp.Base_Opportunity__r.ContractId != null)
            ? parentOpp.Base_Opportunity__r.ContractId : parentOpp.ContractId;
        if (cid == null) return null;
        List<Contract> cs = [
            SELECT Id, ContractNumber, CreatedDate, EndDate, ARR__c, Seat_Licenses__c, Total_Credits_Purchased__c
            FROM Contract WHERE Id = :cid LIMIT 1
        ];
        return cs.isEmpty() ? null : cs[0];
    }

    // The Renewal opportunity an Upsell was sold with: on the same account, closing
    // within RenewalUpsellSplit.WINDOW_DAYS of it, won or still open. One paper usually
    // covers both, and RenewalUpsellSplit shares its growth between them. Null when none.
    @TestVisible
    private static Opportunity renewalSoldWith(Opportunity parentOpp) {
        if (parentOpp == null || parentOpp.AccountId == null || parentOpp.CloseDate == null) return null;
        Date earliest = parentOpp.CloseDate.addDays(-RenewalUpsellSplit.WINDOW_DAYS);
        Date latest = parentOpp.CloseDate.addDays(RenewalUpsellSplit.WINDOW_DAYS);
        List<Opportunity> renewals = [
            SELECT Id, Name, CloseDate FROM Opportunity
            WHERE AccountId = :parentOpp.AccountId AND Type = 'Renewal' AND Id != :parentOpp.Id
              AND CloseDate >= :earliest AND CloseDate <= :latest AND (IsWon = true OR IsClosed = false)
            ORDER BY CloseDate DESC LIMIT 1
        ];
        return renewals.isEmpty() ? null : renewals[0];
    }

    // Oppenheimer IBD: an upsell closed on an order form of its own gets a NEW contract,
    // whose ARR__c and seats are this deal's own figures as booked - not a position
    // before it (its "prior ARR" of 1,063,307 left an increment of 75,524.58). The
    // opportunity's own contract is a prior position only when it was there before the
    // opportunity was, or holds another won deal.
    @TestVisible
    private static Boolean isDealsOwnContract(Opportunity parentOpp, Contract gov) {
        if (parentOpp == null || gov == null || parentOpp.ContractId != gov.Id) return false;
        if (parentOpp.Base_Opportunity__r != null && parentOpp.Base_Opportunity__r.ContractId == gov.Id) return false;
        if (gov.CreatedDate == null || parentOpp.CreatedDate == null || gov.CreatedDate <= parentOpp.CreatedDate) return false;
        return [SELECT COUNT() FROM Opportunity WHERE ContractId = :gov.Id AND Id != :parentOpp.Id AND IsWon = true] == 0;
    }

    // The governing contract's position BEFORE this amendment. Live Contract
    // fields are not a safe baseline on their own: flows roll a closed deal into
    // Contract.ARR__c and the applier adds an applied amendment's credits into
    // Total_Credits_Purchased__c, so a refresh would compute an increment of 0.
    //  1. Prior paper: the contract's current Success extractions for deals that
    //     closed before this one (the base deal and earlier amendments), never this
    //     deal's own rows. ARR / seats = the most recent prior figure; credits = the
    //     same signed running sum the applier keeps.
    //  2. Otherwise the live Contract ARR / seats - unless the value already equals
    //     the total this paper states (it already includes this deal), or the
    //     contract is the deal's own new one (isDealsOwnContract).
    //  3. ARR only: the base opportunity's ARR.
    // A re-derivation pins the ARR, and a prior paper's seats, to the ones the extraction
    // was saved against (pinnedPrior).
    private class Baseline {
        Decimal arr;
        String arrSource;
        Decimal seats;
        String seatsSource;
        Boolean seatsFromPaper = false;   // from a prior paper, not the live Contract
        Decimal credits;
        String creditsSource;
    }

    private static Baseline resolveAmendmentBaseline(Order_Form_Extraction__c row, Opportunity parentOpp,
            Contract gov, Decimal statedArr, Decimal statedSeats, Decimal statedCredits) {
        Baseline b = new Baseline();
        Set<Id> govIds = new Set<Id>();
        if (gov != null) govIds.add(gov.Id);
        Set<Id> baseIds = new Set<Id>();
        if (parentOpp != null && parentOpp.Base_Opportunity__c != null) baseIds.add(parentOpp.Base_Opportunity__c);

        if (row.Opportunity__c != null && (!govIds.isEmpty() || !baseIds.isEmpty())) {
            Date myClose = (parentOpp == null) ? null : parentOpp.CloseDate;
            Datetime myCreated = (parentOpp == null) ? null : parentOpp.CreatedDate;
            Set<Id> seenOpps = new Set<Id>();
            Boolean anyCredits = false;
            Decimal creditSum = 0;
            for (Order_Form_Extraction__c p : [
                SELECT Opportunity__c, Opportunity__r.Type, Opportunity__r.CloseDate, Opportunity__r.CreatedDate,
                       Type__c, Annual_Recurring_Revenue__c, Resulting_Seats__c, Seat_Licenses__c, Seats_Added__c,
                       Credits_Purchased__c, Credits_Added__c
                FROM Order_Form_Extraction__c
                WHERE Extraction_Status__c = 'Success'
                  AND Opportunity__c != :row.Opportunity__c
                  AND (Applied_Contract__c IN :govIds OR Opportunity__r.ContractId IN :govIds
                       OR Opportunity__c IN :baseIds OR Opportunity__r.Base_Opportunity__c IN :baseIds)
                ORDER BY Opportunity__r.CloseDate DESC NULLS LAST, Opportunity__r.CreatedDate DESC,
                         Is_Current__c DESC, Extracted_At__c DESC NULLS LAST
            ]) {
                if (p.Opportunity__r == null || seenOpps.contains(p.Opportunity__c)) continue;  // one row per deal: current, else latest
                seenOpps.add(p.Opportunity__c);
                // The base deal precedes its amendments by definition; dates only
                // order the other amendments (same-day, same-second ties are common).
                if (!baseIds.contains(p.Opportunity__c) && !closedBefore(p.Opportunity__r, myClose, myCreated)) continue;
                String what = PRIOR_PAPER + (p.Opportunity__r.Type == null ? 'deal' : p.Opportunity__r.Type)
                    + ' closed ' + String.valueOf(p.Opportunity__r.CloseDate) + ')';
                if (b.arr == null && p.Annual_Recurring_Revenue__c != null) {
                    b.arr = p.Annual_Recurring_Revenue__c;
                    b.arrSource = what + ' ARR';
                }
                String t = (p.Opportunity__r.Type != null) ? p.Opportunity__r.Type : p.Type__c;
                // An amendment whose Seat_Licenses is just its added users is no total.
                Boolean ownSeatsOnly = AMEND_TYPES.contains(t) && p.Seat_Licenses__c != null
                    && p.Seat_Licenses__c == p.Seats_Added__c;
                Decimal seats = (p.Resulting_Seats__c != null) ? p.Resulting_Seats__c
                    : (ownSeatsOnly ? null : p.Seat_Licenses__c);
                if (b.seats == null && seats != null) {
                    b.seats = seats;
                    b.seatsSource = what + ' seats';
                    b.seatsFromPaper = true;
                }
                Decimal contribution = (AMEND_TYPES.contains(t) && p.Credits_Added__c != null)
                    ? p.Credits_Added__c
                    : (p.Credits_Purchased__c == null ? null : (t == 'Downsell' ? -p.Credits_Purchased__c : p.Credits_Purchased__c));
                if (contribution != null) { creditSum += contribution; anyCredits = true; }
            }
            if (anyCredits) {
                b.credits = creditSum;
                b.creditsSource = 'credits on the contract\'s prior paper';
            }
        }

        String govName = (gov == null) ? null : 'governing Contract ' + gov.ContractNumber;
        Boolean liveIsPrior = gov != null && !isDealsOwnContract(parentOpp, gov);
        if (pinnedPrior != null && pinnedPrior.seats != null) {
            b.seats = pinnedPrior.seats;
            b.seatsSource = PINNED_SEATS_SOURCE;
            b.seatsFromPaper = true;
        }
        if (pinnedPrior != null && pinnedPrior.arr != null) {
            b.arr = pinnedPrior.arr;
            b.arrSource = PINNED_SOURCE;
        } else {
            if (b.arr == null && liveIsPrior && gov.ARR__c != null && gov.ARR__c != statedArr) {
                b.arr = gov.ARR__c;
                b.arrSource = govName + ' ARR__c';
            }
            if (b.arr == null && parentOpp != null && parentOpp.Base_Opportunity__r != null
                    && parentOpp.Base_Opportunity__r.Annual_Recurring_Revenue__c != null) {
                b.arr = parentOpp.Base_Opportunity__r.Annual_Recurring_Revenue__c;
                b.arrSource = 'base opportunity ARR';
            }
        }
        if (b.seats == null && liveIsPrior && gov.Seat_Licenses__c != null && gov.Seat_Licenses__c != statedSeats) {
            b.seats = gov.Seat_Licenses__c;
            b.seatsSource = govName + ' Seat_Licenses__c';
        }
        return b;
    }

    // Did that deal close before this one? Same-day deals order by creation.
    private static Boolean closedBefore(Opportunity other, Date myClose, Datetime myCreated) {
        if (other == null || myClose == null || other.CloseDate == null) return true;
        if (other.CloseDate != myClose) return other.CloseDate < myClose;
        return myCreated == null || other.CreatedDate == null || other.CreatedDate < myCreated;
    }

    private class BaseValue {
        Decimal value;
        String source;
        BaseValue(Decimal value, String source) { this.value = value; this.source = source; }
    }

    // Prior ARR when there is no governing contract value: the base opp's current
    // Success extraction, else the base opp's ARR, else (renewals) this opp's own
    // ARR - unless it already equals the new total (set by another process).
    private static BaseValue resolveBaseArr(Opportunity parentOpp, Decimal totalARR) {
        if (parentOpp == null) return new BaseValue(null, null);
        if (parentOpp.Base_Opportunity__c != null) {
            List<Order_Form_Extraction__c> baseRows = [
                SELECT Annual_Recurring_Revenue__c
                FROM Order_Form_Extraction__c
                WHERE Opportunity__c = :parentOpp.Base_Opportunity__c
                  AND Extraction_Status__c = 'Success'
                  AND Annual_Recurring_Revenue__c != null
                ORDER BY Is_Current__c DESC, CreatedDate DESC
                LIMIT 1
            ];
            if (!baseRows.isEmpty()) {
                return new BaseValue(baseRows[0].Annual_Recurring_Revenue__c, 'base opportunity extraction ARR');
            }
            if (parentOpp.Base_Opportunity__r != null && parentOpp.Base_Opportunity__r.Annual_Recurring_Revenue__c != null) {
                return new BaseValue(parentOpp.Base_Opportunity__r.Annual_Recurring_Revenue__c, 'base opportunity ARR');
            }
        }
        if (parentOpp.Annual_Recurring_Revenue__c != null && parentOpp.Annual_Recurring_Revenue__c != totalARR) {
            return new BaseValue(parentOpp.Annual_Recurring_Revenue__c, 'opportunity ARR');
        }
        return new BaseValue(null, null);
    }

    // Non-amendment rows: New Business / Pilot -> incremental = total; Renewal ->
    // total minus the renewal base: the renewal opportunity's Expected Renewal
    // (the ARR that was up for renewal), else the prior ARR (resolveBaseArr).
    @TestVisible
    private static void computeIncrementalARR(Order_Form_Extraction__c row, Opportunity parentOpp, Derivations d) {
        Decimal totalARR = row.Annual_Recurring_Revenue__c;
        if (totalARR == null) return;
        if (row.Type__c != 'Renewal') {
            if (parentOpp != null && AMEND_TYPES.contains(parentOpp.Type)) {
                // A paper that keeps its own reading (a Pilot) on an Upsell / Downsell /
                // Restructure opportunity - every other reading takes the opportunity's
                // Type and is priced as an amendment. Its ARR is not known to be the
                // increase, so the increment is left blank, never set to the total.
                d.mark('Incremental_ARR', 'Not set: the opportunity is ' + parentOpp.Type + ' and this paper\'s ARR '
                    + totalARR + ' is the whole position after it, not the increase.');
                return;
            }
            row.Incremental_ARR__c = totalARR;
            return;
        }
        BaseValue b;
        if (pinnedPrior != null && pinnedPrior.arr != null) {
            b = new BaseValue(pinnedPrior.arr, PINNED_SOURCE);
        } else {
            b = (parentOpp != null && parentOpp.Expected_Renewal__c != null && parentOpp.Expected_Renewal__c > 0)
                ? new BaseValue(parentOpp.Expected_Renewal__c, 'the opportunity\'s Expected Renewal')
                : resolveBaseArr(parentOpp, totalARR);
        }
        if (b.value == null) return;
        row.Base_ARR__c = b.value;
        row.Incremental_ARR__c = totalARR - b.value;
        d.mark('Incremental_ARR', 'Renewal ARR ' + totalARR + ' minus ' + b.source + ' ' + b.value
            + ' = ' + row.Incremental_ARR__c + '.');
    }

    // An out-of-range number fails the whole DML (and, in a batch, the whole
    // chunk). Clamp every numeric field to its precision instead, keep the row,
    // and record the raw value in the evidence.
    private static Map<String, Schema.SObjectField> ofeFieldMap;
    private static void clampToFieldLimits(Order_Form_Extraction__c row, Derivations d) {
        if (ofeFieldMap == null) ofeFieldMap = Schema.SObjectType.Order_Form_Extraction__c.fields.getMap();
        Map<String, Object> populated = row.getPopulatedFieldsAsMap();
        for (String f : populated.keySet()) {
            Object v = populated.get(f);
            if (!(v instanceof Decimal)) continue;
            Schema.SObjectField sf = ofeFieldMap.get(f.toLowerCase());
            if (sf == null) continue;
            Schema.DescribeFieldResult dr = sf.getDescribe();
            Schema.DisplayType t = dr.getType();
            if (t != Schema.DisplayType.DOUBLE && t != Schema.DisplayType.CURRENCY
                    && t != Schema.DisplayType.PERCENT && t != Schema.DisplayType.INTEGER) continue;
            Decimal max = maxForPrecision(dr.getPrecision(), dr.getScale());
            if (max == null) continue;
            Decimal dv = (Decimal) v;
            if (dv.abs() > max) {
                Decimal clamped = dv < 0 ? -max : max;
                row.put(f, clamped);
                d.clamped(f.removeEnd('__c'), dv, clamped);
            }
        }
    }

    // Nov 2026: a value longer than its field (Peel Hunt's 384-character objection
    // consequence in a 255 field) or with more decimals than the field keeps (a
    // 9.9% escalator in a whole-number percent) is saved cut, but kept in full in
    // Full_Text_Values__c and marked, so nothing is lost silently. Model key ->
    // field for the text values the mapping truncates.
    public static final Map<String, String> TEXT_VALUE_FIELDS = new Map<String, String>{
        'Subprocessor_Objection_Consequence' => 'Subprocessor_Objection_Consequence__c',
        'AI_Model_Change_Carveout' => 'AI_Model_Change_Carveout__c',
        'AI_Model_Change_Documentation' => 'AI_Model_Change_Documentation__c',
        'Approved_Locations' => 'Approved_Locations__c',
        'Resolved_Subprocessor_Term' => 'Resolved_Subprocessor_Term__c',
        'Subprocessor_Restrictions' => 'Subprocessor_Restrictions__c',
        'Billing_Entity_Name' => 'Billing_Entity_Name__c',
        'Billing_Entity_Address' => 'Billing_Entity_Address__c',
        'Billing_Entity_Reg_Id' => 'Billing_Entity_Reg_Id__c',
        'Billing_Entity_Jurisdiction' => 'Billing_Entity_Jurisdiction__c',
        'Primary_Contact_Name' => 'Primary_Contact__c',
        'Primary_Contact_Phone' => 'Primary_Contact_Phone__c',
        'Customer_Signer_Name' => 'Customer_Signer_Name__c',
        'Customer_Signer_Title' => 'Customer_Signer_Title__c',
        'Requested_By_Name' => 'Requested_By_Name__c',
        'Named_Users' => 'Named_Users__c',
        'Special_Terms' => 'Special_Terms__c',
        'Pilot_Success_Criteria' => 'Pilot_Success_Criteria__c',
        'Logo_Publicity_Language' => 'Logo_Publicity_Language__c',
        'Rate_Limit_Terms' => 'Rate_Limit_Notes__c',
        'Renewal_Fee_Escalator_Terms' => 'Renewal_Fee_Escalator_Terms__c',
        'Seat_Adds_By_Email_Terms' => 'Seat_Adds_By_Email_Terms__c',
        'Credit_Rollover_Terms' => 'Credit_Rollover_Terms__c',
        'Non_Cancellable_Terms' => 'Non_Cancellable_Terms__c',
        'Termination_For_Convenience_Terms' => 'Termination_Convenience_Terms__c',
        'User_Reduction_Terms' => 'User_Reduction_Terms__c',
        'Credit_Order_Of_Use_Terms' => 'Credit_Order_Of_Use_Terms__c',
        'Non_Refundable_Terms' => 'Non_Refundable_Terms__c',
        'Overage_Cap' => 'Overage_Cap__c',
        'Overage_Terms' => 'Overage_Terms__c',
        'Usage_Notice_Terms' => 'Usage_Notice_Terms__c',
        'Usage_Statement_Terms' => 'Usage_Statement_Terms__c'
    };
    @TestVisible private static final Integer FULL_VALUES_LIMIT = 131072;

    @TestVisible
    private static void retainFullValues(Order_Form_Extraction__c row, Map<String, Object> extracted, Derivations d) {
        if (ofeFieldMap == null) ofeFieldMap = Schema.SObjectType.Order_Form_Extraction__c.fields.getMap();
        Map<String, Object> full = new Map<String, Object>();
        Map<String, String> fullText = new Map<String, String>();
        for (String key : TEXT_VALUE_FIELDS.keySet()) {
            Object raw = extracted.get(key);
            if (raw == null) continue;
            fullText.put(TEXT_VALUE_FIELDS.get(key), (raw instanceof String) ? (String) raw : JSON.serialize(raw));
        }
        if (extracted.get('Sub_Processor_List') != null) {
            fullText.put('Sub_Processor_List__c', mapSubprocessorListValue(extracted.get('Sub_Processor_List')));
        }
        if (String.isNotBlank(row.Model_Change_Requirement__c) && extracted.get('Model_Change_Terms') != null) {
            fullText.put('Model_Change_Terms__c',
                modelChangeCell(row.Model_Change_Requirement__c, asStr(extracted.get('Model_Change_Terms'))));
        }
        for (String f : fullText.keySet()) {
            String v = fullText.get(f);
            Schema.SObjectField sf = ofeFieldMap.get(f.toLowerCase());
            if (v == null || sf == null || row.get(f) == null) continue;
            Integer cap = sf.getDescribe().getLength();
            if (cap != null && cap > 0 && v.length() > cap) {
                full.put(f, v);
                d.truncated(f.removeEnd('__c'), v.length(), cap);
            }
        }
        Map<String, Object> populated = row.getPopulatedFieldsAsMap();
        for (String f : populated.keySet()) {
            Object v = populated.get(f);
            if (!(v instanceof Decimal)) continue;
            Schema.SObjectField sf = ofeFieldMap.get(f.toLowerCase());
            if (sf == null) continue;
            Schema.DescribeFieldResult dr = sf.getDescribe();
            Schema.DisplayType t = dr.getType();
            if (t != Schema.DisplayType.DOUBLE && t != Schema.DisplayType.CURRENCY
                    && t != Schema.DisplayType.PERCENT && t != Schema.DisplayType.INTEGER) continue;
            Decimal dv = (Decimal) v;
            Integer scale = dr.getScale() == null ? 0 : dr.getScale();
            // Whole-number fields only: sub-cent rounding of a derived amount is not a lost value.
            if (scale == 0 && dv.scale() > 0 && dv.setScale(0, RoundingMode.HALF_UP) != dv) {
                full.put(f, dv.toPlainString());
                d.rounded(f.removeEnd('__c'), dv, scale);
            }
        }
        Integer evidenceLen = d.isTouched() ? d.evidenceLength()
            : (row.Extract_Evidence__c == null ? 0 : asEvidenceString(extracted.get('Extract_Evidence')).length());
        if (evidenceLen > 32768) {
            full.put('Extract_Evidence__c', '(' + evidenceLen + ' characters; the field keeps 32768. The model\'s full '
                + 'reply is in Raw_Response__c.)');
        }
        if (full.isEmpty()) {
            row.Full_Text_Values__c = null;
            return;
        }
        String serialized = JSON.serialize(full);
        if (serialized.length() > FULL_VALUES_LIMIT) {
            // Keep what fits; name the rest (their values are in Raw_Response__c).
            Map<String, Object> kept = new Map<String, Object>();
            List<String> omitted = new List<String>();
            for (String f : full.keySet()) {
                kept.put(f, full.get(f));
                if (JSON.serialize(kept).length() > FULL_VALUES_LIMIT - 2000) {
                    kept.remove(f);
                    omitted.add(f);
                }
            }
            kept.put('_omitted', omitted);
            serialized = JSON.serialize(kept);
        }
        row.Full_Text_Values__c = serialized;
    }

    @TestVisible
    private static Decimal maxForPrecision(Integer precision, Integer scale) {
        if (precision == null || precision <= 0) return null;
        Integer s = (scale == null) ? 0 : scale;
        String intPart = (precision - s > 0) ? '9'.repeat(precision - s) : '0';
        return Decimal.valueOf(intPart + (s > 0 ? '.' + '9'.repeat(s) : ''));
    }

    // Collects what Apex computed or clamped, merged into the model's evidence:
    // each entry may gain a "derived" or "clamped" key. Untouched rows keep the
    // model's evidence exactly as returned.
    private class Derivations {
        Map<String, Object> evidence = new Map<String, Object>();
        List<String> fields = new List<String>();
        Boolean touched = false;
        // Set when computeEconomics added a credit commitment the stated total left out.
        public Boolean commitAddedToArr = false;
        // Contract year 1's fees, where the ARR is a multi-year deal's terminal run rate.
        public Decimal yearOneFees;

        public Derivations(Object rawEvidence) {
            if (rawEvidence instanceof Map<String, Object>) {
                evidence = (Map<String, Object>) rawEvidence;
            } else if (rawEvidence != null && String.isNotBlank(String.valueOf(rawEvidence))) {
                evidence.put('_model_notes', String.valueOf(rawEvidence));
            }
        }

        public void mark(String field, String computation) {
            note(field, field, 'derived', computation);
        }

        public void clamped(String field, Decimal raw, Decimal stored) {
            note(field, field + '(clamped)', 'clamped',
                'Raw value ' + raw + ' exceeds the field limit; stored ' + stored + '.');
        }

        public void truncated(String field, Integer fullLength, Integer capacity) {
            note(field, field + '(truncated)', 'truncated', 'The value is ' + fullLength + ' characters; the field '
                + 'holds ' + capacity + '. The full value is kept in Full_Text_Values__c.');
        }

        public void rounded(String field, Decimal raw, Integer scale) {
            note(field, field + '(rounded)', 'rounded', 'The value ' + raw + ' has more decimals than the field '
                + 'keeps (' + scale + '); it is saved rounded and kept in full in Full_Text_Values__c.');
        }

        public Boolean isTouched() { return touched; }
        public Integer evidenceLength() { return JSON.serialize(evidence).length(); }

        private void note(String field, String tag, String key, String text) {
            touched = true;
            if (!fields.contains(tag)) fields.add(tag);
            Object existing = evidence.get(field);
            if (existing instanceof Map<String, Object>) {
                ((Map<String, Object>) existing).put(key, text);
            } else {
                evidence.put(field, new Map<String, Object>{ 'clause' => 'Computed by extractor', key => text });
            }
        }

        public void writeTo(Order_Form_Extraction__c row) {
            row.Derived_Fields__c = null;
            if (!touched) return;
            row.Extract_Evidence__c = OrderFormExtractionJob.truncate(JSON.serialize(evidence), 32768);
            row.Derived_Fields__c = OrderFormExtractionJob.truncate(String.join(fields, ';'), 255);
        }
    }

    // The "model" field of a Messages API response envelope, if present.
    @TestVisible
    private static String responseModel(String responseBody) {
        try {
            Object env = JSON.deserializeUntyped(responseBody);
            if (env instanceof Map<String, Object>) return asStr(((Map<String, Object>) env).get('model'));
        } catch (Exception e) {
            return null;
        }
        return null;
    }

    // Legal's heading, derived from the model's three yes/no answers rather than
    // its own label, which flipped between runs (BofA's notice-only clause came
    // back "Approval"). Conditional: the requirement bites only when the change
    // alters the agreed system description / purpose / risk level (BNP). Consent
    // + a separate notice obligation is "Approval + notice" (Truist: notice 90
    // days ahead so Truist can approve); a deadline for submitting the approval
    // request is part of Approval (Citizens). None identified / Unresolved, or
    // missing answers, keep the model's label.
    @TestVisible
    private static String modelChangeHeading(String stated, Boolean consent, Boolean notice, Boolean conditional) {
        if (stated == 'None identified' || stated == 'Unresolved') return stated;
        if (conditional == true) return 'Conditional';
        if (consent == true && notice == true) return 'Approval + notice';
        if (consent == true) return 'Approval';
        if (notice == true) return 'Notice';
        return stated;
    }

    // A "yes" must be borne out by the words it quotes; the bare yes/no drifted
    // between runs (BofA's notice-only clause answered consent = yes; GS's
    // "promptly notify" answered notice = yes). Consent needs consent / approval
    // / agreement words - a right to reject or object after notice is not
    // consent. Notice needs notice words AND a stated period, and a period that
    // only governs when a request for consent is made is part of the approval
    // (Citizens), unlike notice given so the customer can approve (Truist). With
    // no quote to check, the answer stands.
    private static final Pattern CONSENT_WORDS = Pattern.compile(
        '(?i)\\b(consent\\w*|approv\\w*|agreement of|authori[sz]\\w*|permission)\\b');
    private static final Pattern NOTICE_WORDS = Pattern.compile('(?i)\\b(notice|notif\\w*|inform\\w*)\\b');
    private static final Pattern PERIOD_WORDS = Pattern.compile(
        '(?i)\\b(\\d+|one|two|three|four|five|six|seven|ten|fourteen|fifteen|twenty|thirty|forty|forty-five|sixty|ninety|hundred)\\b'
        + '[^.;]{0,25}\\b(business |calendar )?(days?|weeks?|months?)\\b');
    private static final Pattern REQUEST_FOR_CONSENT = Pattern.compile(
        '(?i)\\brequest\\w*\\b[^.;]{0,40}\\b(consent|approv\\w*)');

    @TestVisible
    private static Boolean supportedConsent(Boolean said, String quote) {
        if (said != true || String.isBlank(quote)) return said;
        return CONSENT_WORDS.matcher(quote).find();
    }

    @TestVisible
    private static Boolean supportedNotice(Boolean said, String quote) {
        if (said != true || String.isBlank(quote)) return said;
        if (!NOTICE_WORDS.matcher(quote).find() || !PERIOD_WORDS.matcher(quote).find()) return false;
        return !REQUEST_FOR_CONSENT.matcher(quote).find();
    }

    private static String evidenceQuote(Map<String, Object> extracted, String key) {
        Object ev = extracted.get('Extract_Evidence');
        if (!(ev instanceof Map<String, Object>)) return null;
        Object entry = ((Map<String, Object>) ev).get(key);
        if (!(entry instanceof Map<String, Object>)) return null;
        Object q = ((Map<String, Object>) entry).get('quote');
        return (q == null) ? null : String.valueOf(q);
    }

    // Legal's cell starts with its heading ("Notice: ..."). The model sometimes
    // leads with the clause title instead ("Use of Model (GPA Section 8.5): ...");
    // a short label before the first colon is replaced by the heading.
    @TestVisible
    private static String modelChangeCell(String requirement, String terms) {
        if (String.isBlank(terms) || String.isBlank(requirement)) return terms;
        String t = terms.trim();
        String heading = requirement + ':';
        if (t.toLowerCase().startsWith(heading.toLowerCase())) return heading + t.substring(heading.length());
        Integer colon = t.indexOf(':');
        if (colon > 0 && colon <= 80 && !t.substring(0, colon).contains('. ')) t = t.substring(colon + 1).trim();
        return heading + ' ' + t;
    }

    // The paper's phases as a JSON array sorted by date: [{effective_date, seats,
    // platform_fee_annual, credit_commit_annual}]. Entries without a parseable
    // date are dropped; fewer than two phases is not a ramp (null).
    @TestVisible
    private static String serializeRampSchedule(Object raw) {
        if (!(raw instanceof List<Object>)) return null;
        List<Map<String, Object>> steps = new List<Map<String, Object>>();
        for (Object o : (List<Object>) raw) {
            if (!(o instanceof Map<String, Object>)) continue;
            Map<String, Object> m = (Map<String, Object>) o;
            Date eff = parseDate(asStr(m.get('effective_date')));
            if (eff == null) continue;
            steps.add(new Map<String, Object>{
                'effective_date' => String.valueOf(eff),
                'seats' => toDecimal(m.get('seats')),
                'platform_fee_annual' => toDecimal(m.get('platform_fee_annual')),
                'credit_commit_annual' => toDecimal(m.get('credit_commit_annual'))
            });
        }
        if (steps.size() < 2) return null;
        // Insertion sort by date (short lists; Apex has no comparator on List<Map>).
        for (Integer i = 1; i < steps.size(); i++) {
            Map<String, Object> cur = steps[i];
            Integer j = i - 1;
            while (j >= 0 && String.valueOf(steps[j].get('effective_date')) > String.valueOf(cur.get('effective_date'))) {
                steps[j + 1] = steps[j];
                j--;
            }
            steps[j + 1] = cur;
        }
        return truncate(JSON.serialize(steps), 32768);
    }

    // When the paper states every component, they must add up to the stated
    // recurring fees; a gap means one of them was misread (Oppenheimer: a
    // "$84,0000" typo read as 840,000 against a 253,784 total).
    @TestVisible
    private static void checkStatedSplit(Order_Form_Extraction__c row, Map<String, Object> extracted, Derivations d,
                                         List<OrderFormLines.Line> lines) {
        if (row.License_Fees__c == null || row.Credit_Commit_Fee__c == null) return;
        Decimal stated = toDecimal(extracted.get('Recurring_Fees_Stated'));
        // On an amendment the row's ARR is the contract after the change (derived),
        // not this paper's fees - nothing to check against.
        if (stated == null && !AMEND_TYPES.contains(row.Type__c)) stated = row.Annual_Recurring_Revenue__c;
        if (stated == null) return;
        // Arvo seats, data connections etc. sit in the total too (annual lines, so only on an annual paper).
        Decimal others = (row.Value_Basis__c == null || row.Value_Basis__c == 'Annual')
            ? nz(OrderFormLines.annualFor(lines, OrderFormLines.OTHER_RECURRING)) : 0;
        Decimal parts = row.License_Fees__c + row.Credit_Commit_Fee__c + nz(row.Platform_Connection_Fee__c) + others;
        // Oppenheimer: the stated total was the fees without the commitment, which was
        // added to the ARR (computeEconomics) - not a misread.
        if (d.commitAddedToArr && (parts - row.Credit_Commit_Fee__c - stated).abs() <= 1) return;
        if ((parts - stated).abs() > 1) {
            // Above the parts: a fee the stated figure counts that was read into none of them
            // (a hosting fee with no line). Below: a part that is too large.
            Decimal over = stated - parts;
            d.mark('Credit_Commit_Fee', 'License fees ' + row.License_Fees__c + ' + credit commit ' + row.Credit_Commit_Fee__c
                + ' + hosting ' + nz(row.Platform_Connection_Fee__c) + (others == 0 ? '' : ' + other lines ' + others)
                + ' = ' + parts + ' does not equal the stated recurring fees ' + stated
                + (over > 0 ? ': the stated fees exceed the itemization by ' + over + ', so a fee is missing from the parts'
                            : '; one component is misread')
                + ' - verify before booking the split.');
        }
    }

    private static String mapDocumentType(String raw) {
        if (String.isBlank(raw)) return null;
        String s = raw.toLowerCase();
        if (s.contains('email')) return 'Email Confirmation';
        if (s.contains('order') || s.contains('service order')) return 'Order Form';
        if (s.contains('rider') || s.contains('amendment')) return 'Rider / Amendment';
        if (s.contains('msa') || s.contains('agreement') || s.contains('master')) return 'MSA / Agreement';
        return 'Other';
    }

    private static String mapCreditsPeriod(String raw) {
        if (String.isBlank(raw)) return null;
        String s = raw.toLowerCase().trim();
        if (s.startsWith('mo')) return 'month';
        if (s.startsWith('qu')) return 'quarter';
        if (s.startsWith('ye') || s.startsWith('an')) return 'year';
        if (s.startsWith('co')) return 'contract';
        return null;
    }

    private static Date parseDate(String iso) {
        if (String.isBlank(iso)) return null;
        try {
            Date dt = Date.valueOf(iso);
            // "1026-01-31": a typo Salesforce cannot even store (it sank a refresh chunk).
            return (dt.year() < 1900 || dt.year() > 2100) ? null : dt;
        } catch (Exception e) {
            return null;
        }
    }

    private static Decimal toDecimal(Object v) {
        if (v == null) return null;
        if (v instanceof Decimal) return (Decimal) v;
        try {
            return Decimal.valueOf(String.valueOf(v).trim());
        } catch (Exception e) {
            return null;
        }
    }

    private static Boolean toBoolean(Object v) {
        if (v == null) return null;
        if (v instanceof Boolean) return (Boolean) v;
        if (v instanceof String) {
            String s = ((String) v).toLowerCase().trim();
            if (s == 'true' || s == 'yes') return true;
            if (s == 'false' || s == 'no') return false;
        }
        return null;
    }

    // Accepts Object, not just String: the model occasionally returns a free-text
    // field (e.g. Subprocessor_Restrictions) as a JSON object/array instead of a
    // string, and a raw (String) cast on that throws "Invalid conversion from
    // Map<String,ANY> to String", failing the whole row. Stringify non-strings so
    // the value is preserved (as JSON) rather than lost.
    private static String truncate(Object raw, Integer maxLen) {
        if (raw == null) return null;
        String s = (raw instanceof String) ? (String) raw : JSON.serialize(raw);
        return s.length() > maxLen ? s.substring(0, maxLen) : s;
    }

    // Email-typed fields (Primary/Billing/Requested_By contact email) reject any
    // value that isn't a single valid address on upsert - and the model
    // sometimes returns two addresses in one value ("a@x.com / b@x.com"), which
    // failed the whole row with INVALID_EMAIL_ADDRESS. Return the FIRST
    // syntactically valid address, or null - never a malformed string. An
    // address longer than the 80-char Email limit is dropped (truncating an
    // email just produces another invalid one).
    private static final Pattern EMAIL_PATTERN =
        Pattern.compile('[a-zA-Z0-9._%+\\-]+@[a-zA-Z0-9.\\-]+\\.[a-zA-Z]{2,}');
    @TestVisible
    private static String sanitizeEmail(Object raw) {
        if (raw == null) return null;
        String s = String.valueOf(raw);
        if (String.isBlank(s)) return null;
        Matcher m = EMAIL_PATTERN.matcher(s);
        if (m.find()) {
            String email = m.group();
            return email.length() > 80 ? null : email;
        }
        return null;
    }

    public class OrderFormException extends Exception {}
}
