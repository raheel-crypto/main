# Order form alerts to Slack: brief for the Merlin integration

Salesforce already decides **what** to alert on and **when**. It writes one
`Order_Form_Alert__c` record per alert. Merlin's job is only to **post those
records to Slack** through the existing Merlin Slack endpoint, called from
Salesforce, and to write the result back on the record. Don't recompute
anything: post what the record says.

## The record: `Order_Form_Alert__c` (OFA-000001)

| Field | What it holds |
|---|---|
| `Kind__c` | `ARR Mismatch`, `TCV Mismatch`, `Seats Mismatch`, `Lines Mismatch`, `Extraction Failed`, `Daily Digest` |
| `Severity__c` | `High` (ARR, failed read), `Medium` (TCV, seats, lines), `Info` (digest) |
| `Status__c` | `New` = send it. `Sent` / `Failed` = set by you. `Resolved` = the values agree again (set by Salesforce). `Muted` = a person silenced it. `Backlog` = an older deal, listed but **never sent** |
| `Message__c` | The alert in plain text, ready to post (deal, account, type, what differs, by how much, extraction number). The digest is several lines |
| `Paper_Value__c` / `Salesforce_Value__c` / `Compared_With__c` / `Difference__c` | The two values (already formatted, e.g. `$1,138,831.58`), which Salesforce value they were compared with (`Opportunity ARR`, `Deal Products ARR`, `Opportunity TCV`, `Opportunity seats`, ...), and the numeric difference (paper minus Salesforce) |
| `Record_Link__c` | The extraction record in Salesforce, where the review screen (Accept / Dismiss / Mute / Re-review) lives. For the digest, the alerts list view |
| `Opportunity__c`, `Account__c`, `Extraction__c` | Lookups (use `Opportunity__r.Name`, `Account__r.Name`, `Extraction__r.Name`) |
| `Sent_At__c`, `Send_Error__c`, `Slack_Message_Id__c` | **You write these** |
| `Key__c` | Dedupe key, managed by Salesforce. The same discrepancy never creates a second record |

```sql
SELECT Id, Name, Kind__c, Severity__c, Status__c, Message__c, Paper_Value__c, Salesforce_Value__c,
       Compared_With__c, Difference__c, Record_Link__c, Opportunity__c, Opportunity__r.Name,
       Account__r.Name, Extraction__r.Name, Slack_Message_Id__c
FROM Order_Form_Alert__c WHERE Id IN :ids
```

## When to send

1. **Trigger on `Order_Form_Alert__c`, after insert and after update.** Collect records whose `Status__c` is `New`: on insert, or on update when it changed to `New`. A resolved alert whose values disagree again is re-opened as `New` on the same record. Enqueue a queueable that makes the callouts: no callouts in the trigger, and bulk-safe.
2. **Never send** `Backlog`, `Muted`, `Resolved`, `Sent` or `Failed` records, except your own retries.
3. **Bulk guard.** If one queueable run has more than **10** `New` alerts (for example after someone re-checks every deal), post **one** summary message instead: the counts by kind, plus the first 10 deal names with links. Then mark all of them `Sent`.
4. **Daily digest.** Salesforce creates one `Daily Digest` alert (`Status__c = New`) every morning at **7:41 ET**. It goes through the same trigger: post `Message__c` as-is.
5. **Resolved (nice to have).** When an alert that has `Slack_Message_Id__c` changes to `Resolved`, reply in that message's thread: "Resolved: the values agree now." Don't post a new message.
6. **Retries.** On failure, set `Status__c = 'Failed'` and `Send_Error__c` (first 255 characters). Retry up to 3 times, 5 minutes apart, the same pattern as `MerlinPostCallBriefJob`. After that, leave it `Failed`; the digest counts open alerts.

**Expected volume.** Roughly 2 ARR alerts a week, judging by deals since 1 Sep, plus failures and TCV, seats and lines alerts. Deals closed more than 14 days before a check are `Backlog`, so the first full re-check won't flood the channel.

## Where

A direct message to **Raheel** for now (your team has his Slack user id). Keep the destination configurable: a channel such as `#order-form-alerts` is likely later, and one setting should switch it.

## What the message looks like

One message per alert (Block Kit):

- **Header:** `{emoji} {Kind__c}: {Opportunity__r.Name}`, with 🔴 for High, 🟠 for Medium, 📋 for the digest.
- **Body:** `Message__c`.
- **Fields** (omit any that are blank): `Paper: {Paper_Value__c}` · `{Compared_With__c}: {Salesforce_Value__c}` · `Difference: {Difference__c}`.
- **Buttons:** `Open review` → `Record_Link__c`. `Opportunity` → `{org base URL}/{Opportunity__c}`.
- **Context line:** `{Name} · {Account__r.Name} · Mute it from the review screen in Salesforce`.

Examples of `Message__c`:

```
ARR Mismatch: Oppenheimer // Wall to wall IBD
Oppenheimer // Wall to wall IBD (Oppenheimer, Upsell): the order form's incremental ARR is $1,138,831.58;
the Opportunity ARR is $973,450 (+$165,381.58). OFE-05310.
```

```
Extraction Failed: TD | CIB - Post Pilot Expansion - Full CIB deployment (1429 users)
... the order form could not be read (Parse Failed): The reply was cut off at the 16000-token output limit ...
Re-run it from the Opportunity (Rerun Order Form Extraction). OFE-05305.
```

```
Order form extractions - daily summary
Last 24 hours: 6 extraction(s) read, 0 failed.
Current extractions: 820 Verified, 210 Needs Review, 114 Unverified.
Open alerts: 3 ARR Mismatch, 1 TCV Mismatch (+96 backlog on older deals).
Reviews in the last 24 hours: 14 ($3.92); 41 open high-severity finding(s).
```

## Writing back

After a successful post: `Status__c = 'Sent'`, `Sent_At__c = now`, `Slack_Message_Id__c = <ts>`. On failure: as in "Retries" above.

## Access

If the sender runs in Salesforce (trigger + queueable + `callout:Rogo_Merlin/...`, like `MerlinPostCallBriefJob`), Apex needs no extra permissions. If anything reads these records through the API as an integration user, that user needs Read on `Order_Form_Alert__c`, plus Edit on `Status__c`, `Sent_At__c`, `Send_Error__c` and `Slack_Message_Id__c`.

## Testing in production

1. Run `scripts/apex/scheduleOrderFormJobs.apex` with `ACTION = 'DIGEST_NOW'`. It creates today's digest (`New`), which should post.
2. For a one-off alert test, create an `Order_Form_Alert__c` by hand (`Kind__c = 'ARR Mismatch'`, `Severity__c = 'High'`, `Status__c = 'New'`, a `Message__c`, a unique `Key__c` such as `test-1`), check the post, then delete the record.

## Not in scope for Merlin

- Detecting discrepancies (`OrderFormVerification`), scheduling (`OrderFormJobsScheduler`), the review screen (`orderFormReview` LWC). These are built.
- The thresholds. ARR alerts when the paper and Salesforce differ by more than 0.5% and $1, and is High from $1,000. TCV alerts above 0.5% or $2. Seats alert on any difference. Change these in `OrderFormVerification`, not in the sender.
