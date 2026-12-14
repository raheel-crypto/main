#!/usr/bin/env python3
"""
extract_large_docs.py

Extract order-form / MSA data from documents too large for Salesforce Apex
(> ~10 MB, up to Anthropic's 32 MB PDF limit), off-platform, using the
Anthropic Messages API (files sent inline). Apex can't even load a file that big into its 12 MB heap,
so these have to be processed here instead.

For each Opportunity Id you pass, it:
  1. finds the documents on the Opp (+ its Base Opportunity),
  2. downloads each supported file (PDF / PNG / JPG / GIF / WEBP, and Word .docx
     sent as its text) - and opens ZIP files (e.g. DocuSign
     "Complete_with_Docusign_..." envelopes) to send the files inside them,
  3. sends them inline (base64) to the Anthropic Messages API and runs the SAME extraction
     prompt (staticresources/OrderFormPrompt.txt) via the Messages API,
  4. --write: POSTs the raw Anthropic response to the Salesforce REST endpoint
     /services/apexrest/OrderFormExtractionFromResponse, which runs your normal
     field mapping and inserts an Order_Form_Extraction__c (identical to an
     in-platform row). --dry-run (default): just prints the extracted JSON.

Auth:
  * Salesforce - every SF call goes through `sf api request rest`, so it uses
    your sf CLI session directly (no token handling). Pass --target-org
    (default: rogo).
  * Anthropic  - reads ANTHROPIC_API_KEY from the environment.

Setup (once):
  python3 -m venv .venv && source .venv/bin/activate
  python3 -m pip install -r requirements.txt
  export ANTHROPIC_API_KEY=sk-ant-...

Usage:
  python3 extract_large_docs.py 006V400000JY2pFIAT 006cv00000enYG2AAM
  python3 extract_large_docs.py --write 006V400000JY2pFIAT 006cv00000enYG2AAM
"""

import argparse
import base64
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import quote

from anthropic import Anthropic

API_VERSION = "v62.0"

# Match the in-platform pipeline's model so these extractions are consistent
# with the ~1,300 done in Apex. Override with --model if you ever change it.
DEFAULT_MODEL = "claude-sonnet-5"  # keep in step with OrderFormExtractionJob.MODEL
MAX_TOKENS = 16000  # keep in step with OrderFormExtractionJob.MAX_TOKENS
# Files go inline (base64) in one request, and Anthropic's request ceiling is
# 32 MB. Base64 adds a third, so keep the encoded total under ~30 MB (about
# 22 MB of original files). The Files API isn't used: some organisations can't
# reach it (POST /v1/files returned 404 for ours).
REQUEST_BUDGET_BYTES = 30 * 1024 * 1024

# Extension -> (anthropic content-block type, mime type). Mirrors Apex getMediaType.
# "text" = a Word file, sent as its text (docx_text).
MEDIA = {
    "pdf": ("document", "application/pdf"),
    "png": ("image", "image/png"),
    "jpg": ("image", "image/jpeg"),
    "jpeg": ("image", "image/jpeg"),
    "gif": ("image", "image/gif"),
    "webp": ("image", "image/webp"),
    "docx": ("text", "text/plain"),
}

# Same wording as the Apex WORD_NOTE, appended to a Word file's label.
WORD_NOTE = ("\n(Word file, sent as its text: images, signatures and e-signature stamps are not "
             "visible, and tracked changes are shown accepted.)")
W = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
MC = "{http://schemas.openxmlformats.org/markup-compatibility/2006}"
# A Word body bigger than this is not read (zip-bomb guard; real contracts are a few MB).
MAX_DOCX_BODY_BYTES = 50 * 1024 * 1024


def docx_text(raw):
    """Text of a Word .docx - Claude reads PDFs and images, not Word. Mirrors the
    Apex DocxText class: paragraphs as lines, table cells joined by " | ",
    tracked changes as accepted (deleted / moved-away text left out), a text box
    read once. None when the file is not a readable .docx."""
    try:
        with zipfile.ZipFile(io.BytesIO(raw)) as zf:
            info = zf.getinfo("word/document.xml")
            if info.file_size > MAX_DOCX_BODY_BYTES:
                return None
            xml = zf.read(info)
    except (zipfile.BadZipFile, KeyError, RuntimeError):
        return None
    if b"<!DOCTYPE" in xml:  # Word never declares one; refuse entity tricks
        return None
    try:
        root = ET.fromstring(xml)
    except ET.ParseError:
        return None

    out = []
    skip = (MC + "Fallback", W + "moveFrom", W + "tabs", W + "delText", W + "instrText")

    def walk(el, in_cell):
        tag = el.tag
        if tag in skip:
            return
        if tag == W + "t":
            out.append(el.text or "")
            return
        if tag == W + "tab":
            out.append("\t")
            return
        if tag in (W + "br", W + "cr"):
            out.append("\n")
            return
        for child in el:
            walk(child, in_cell or tag == W + "tc")
        if tag == W + "p":
            out.append(" " if in_cell else "\n")
        elif tag == W + "tc":
            out.append(" | ")
        elif tag == W + "tr":
            out.append("\n")

    walk(root, False)
    text = re.sub(r" +\| ", " | ", "".join(out))
    text = text.replace(" | \n", "\n")
    return re.sub(r"\n{3,}", "\n\n", text).strip()

# Lower = sent first, so the order form survives when a deal's files do not all
# fit. Mirrors the Apex docRelevanceRank keywords.
def relevance(title):
    t = (title or "").lower()
    if any(k in t for k in ("order form", "order_form", "orderform", "order-form", "customer agreement form")):
        return 0
    if any(k in t for k in ("dpa", "data processing", "data protection", "subprocessor", "sub-processor")):
        return 1
    if any(k in t for k in ("invoice", "receipt", "remittance")):
        return 8
    if any(k in t for k in ("msa", "master", "agreement", "schedule", "addendum", "rider", "amendment",
                            "saas", "subscription")):
        return 2
    if any(k in t for k in ("nda", "non-disclosure", "nondisclosure", "w-9", "w9", "insurance", "logo",
                            "certificate")):
        return 9
    return 5


def is_docusign_certificate(member_name):
    """DocuSign envelopes carry a 'Summary.pdf' certificate of completion."""
    base = Path(member_name).name.lower()
    return base.startswith("summary") or "certificate" in base


PROMPT_PATH = (
    Path(__file__).resolve().parents[2]
    / "force-app/main/default/staticresources/OrderFormPrompt.txt"
)


def sf_rest(target_org, path, method="GET", body=None, out_file=None):
    """Make an authenticated Salesforce REST call via the sf CLI.

    Routing through `sf api request rest` means the CLI handles auth + token
    refresh itself - the same path a working `sf data query` uses - so we never
    touch an access token. Returns stdout text (empty when streaming to a file).
    """
    cmd = ["sf", "api", "request", "rest", path,
           "--target-org", target_org, "--method", method]
    body_tmp = None
    if body is not None:
        body_tmp = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
        body_tmp.write(body)
        body_tmp.close()
        cmd += ["--body", f"@{body_tmp.name}", "--header", "Content-Type: application/json"]
    if out_file:
        cmd += ["--stream-to-file", out_file]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True)
    finally:
        if body_tmp:
            os.unlink(body_tmp.name)
    if proc.returncode != 0:
        raise RuntimeError(
            f"sf api request rest {method} {path} failed:\n{proc.stderr or proc.stdout}")
    return proc.stdout


def sf_query(target_org, soql):
    out = sf_rest(target_org, f"/services/data/{API_VERSION}/query?q={quote(soql)}")
    return json.loads(out)["records"]


def docs_for_opp(target_org, opp_id):
    """Every document on the Opp + its Base Opportunity (dedup, opp first)."""
    opps = sf_query(
        target_org,
        f"SELECT Id, Name, Type, CloseDate, Base_Opportunity__c "
        f"FROM Opportunity WHERE Id = '{opp_id}'",
    )
    if not opps:
        return None, []
    opp = opps[0]
    entity_ids = [opp_id] + ([opp["Base_Opportunity__c"]] if opp.get("Base_Opportunity__c") else [])
    in_list = ",".join(f"'{e}'" for e in entity_ids)
    links = sf_query(
        target_org,
        "SELECT ContentDocumentId, ContentDocument.Title, ContentDocument.FileExtension, "
        "ContentDocument.ContentSize, ContentDocument.LatestPublishedVersionId "
        f"FROM ContentDocumentLink WHERE LinkedEntityId IN ({in_list})",
    )
    seen, docs = set(), []
    for lk in links:
        cd_id = lk["ContentDocumentId"]
        if cd_id in seen:
            continue
        seen.add(cd_id)
        cd = lk["ContentDocument"]
        docs.append({
            "contentDocumentId": cd_id,
            "title": cd["Title"],
            "ext": (cd.get("FileExtension") or "").lower(),
            "size": cd.get("ContentSize") or 0,
            "versionId": cd["LatestPublishedVersionId"],
        })
    return opp, docs


def download(target_org, version_id):
    tmp = tempfile.NamedTemporaryFile(delete=False)
    tmp.close()
    try:
        sf_rest(
            target_org,
            f"/services/data/{API_VERSION}/sobjects/ContentVersion/{version_id}/VersionData",
            out_file=tmp.name,
        )
        return Path(tmp.name).read_bytes()
    finally:
        os.unlink(tmp.name)


def deal_context(opp):
    return (
        "DEAL CONTEXT:\n"
        f"- Opportunity Name: {opp.get('Name') or 'unknown'}\n"
        f"- Opportunity Type: {opp.get('Type') or 'unspecified'}\n"
        f"- Close Date: {opp.get('CloseDate') or 'unknown'}\n"
        "Extract the CURRENT deal. Treat any parent-contract documents as context only. "
        "Return ONLY the JSON object described in the system prompt."
    )


def zip_members(raw, zip_title, budget_left):
    """(label, block_type, mime, bytes) for each PDF / image / .docx inside a ZIP, most
    relevant first and the DocuSign certificate last, while they fit in
    budget_left. Nothing is written to disk; each member's declared size is
    checked before it is read."""
    out = []
    try:
        zf = zipfile.ZipFile(io.BytesIO(raw))
    except zipfile.BadZipFile:
        print(f"    skip (not a readable zip): {zip_title}")
        return out
    infos = [i for i in zf.infolist()
             if not i.is_dir() and not i.filename.startswith("__MACOSX/")
             and not Path(i.filename).name.startswith(".")]
    infos.sort(key=lambda i: (is_docusign_certificate(i.filename), relevance(Path(i.filename).name)))
    for info in infos:
        name = Path(info.filename).name
        ext = name.rsplit(".", 1)[-1].lower() if "." in name else ""
        media = MEDIA.get(ext)
        if not media:
            print(f"      (in zip) skip unsupported .{ext}: {name}")
            continue
        if info.flag_bits & 0x1:
            print(f"      (in zip) skip password-protected: {name}")
            continue
        encoded = (info.file_size + 2) // 3 * 4
        if encoded > budget_left:
            print(f"      (in zip) skip, would push the request past the size limit: {name} ({info.file_size} bytes)")
            continue
        data = zf.read(info)
        budget_left -= encoded
        print(f"      (in zip) {name} ({len(data)} bytes)")
        out.append((f"{zip_title} / {name}", media[0], media[1], data))
    return out


def extract_one(client, model, system_prompt, opp, docs, target_org):
    blocks, used_doc_ids = [], []
    used_bytes = 0
    file_no = 0

    def add_block(label, block_type, mime, raw):
        """Add one file; False when it could not be used."""
        nonlocal used_bytes, file_no
        if block_type == "text":
            text = docx_text(raw)
            if not text:
                print(f"    skip (Word file with no readable text): {label}")
                return False
            block = {"type": "document", "source": {"type": "text", "media_type": mime, "data": text}}
            used_bytes += len(text.encode("utf-8"))
            label += WORD_NOTE
        else:
            data = base64.standard_b64encode(raw).decode("ascii")
            block = {"type": block_type, "source": {"type": "base64", "media_type": mime, "data": data}}
            used_bytes += len(data)
        file_no += 1
        # Label every file so the model can classify each one (Documents[] in the
        # prompt); this job sends a single group, so all files are the current deal.
        blocks.append({"type": "text", "text": f"FILE {file_no} (CURRENT DEAL): {label}"})
        blocks.append(block)
        return True

    # Most relevant first (order form, DPA, agreements). A ZIP is usually the
    # signed DocuSign envelope, so it goes right behind an explicit order form.
    def rank(d):
        r = relevance(d["title"])
        return min(r, 1) if d["ext"] == "zip" else r

    for d in sorted(docs, key=rank):
        if d["ext"] == "zip":
            # Don't download a huge archive; the files inside are size-checked one by one.
            if (d["size"] or 0) > 2 * REQUEST_BUDGET_BYTES:
                print(f"    skip (zip too large): {d['title']} ({d['size']} bytes)")
                continue
            print(f"    opening zip: {d['title']} ({d['size']} bytes)")
            members = zip_members(download(target_org, d["versionId"]), d["title"],
                                  REQUEST_BUDGET_BYTES - used_bytes)
            added = [add_block(label, block_type, mime, raw) for label, block_type, mime, raw in members]
            if any(added):
                used_doc_ids.append(d["contentDocumentId"])
            continue
        media = MEDIA.get(d["ext"])
        if not media:
            print(f"    skip (unsupported .{d['ext']}): {d['title']}")
            continue
        encoded_size = ((d["size"] or 0) + 2) // 3 * 4
        if used_bytes + encoded_size > REQUEST_BUDGET_BYTES:
            print(f"    skip (would push the request past {REQUEST_BUDGET_BYTES} encoded bytes): {d['title']}")
            continue
        print(f"    downloading: {d['title']} ({d['size']} bytes, .{d['ext']})")
        if add_block(d["title"], media[0], media[1], download(target_org, d["versionId"])):
            used_doc_ids.append(d["contentDocumentId"])

    if not blocks:
        return None, [], None

    blocks.append({"type": "text", "text": deal_context(opp)})
    resp = client.messages.create(
        model=model, max_tokens=MAX_TOKENS, system=system_prompt,
        # Sonnet 5 thinks by default and can spend the whole max_tokens budget
        # before emitting the JSON; this is deterministic extraction, so disable it
        # (same as the Apex callout).
        thinking={"type": "disabled"},
        messages=[{"role": "user", "content": blocks}],
    )
    # model_dump_json() reproduces the Messages API response body, which is what
    # the Apex side (parseAssistantJson) expects.
    return resp.model_dump_json(), used_doc_ids, resp


def standard_terms(target_org):
    """Rogo's standard terms block (online T&Cs, DPA, SLA, subprocessor list) exactly
    as the Apex extractor sends it, from GET /services/apexrest/OrderFormExtractionFromResponse.
    Returns (block or None, source lines)."""
    out = json.loads(sf_rest(target_org, "/services/apexrest/OrderFormExtractionFromResponse"))
    return out.get("termsBlock"), out.get("sources") or []


def write_back(target_org, opp_id, doc_ids, response_body):
    payload = json.dumps({
        "opportunityId": opp_id,
        "contentDocumentIds": doc_ids,
        "responseBody": response_body,
    })
    out = sf_rest(
        target_org, "/services/apexrest/OrderFormExtractionFromResponse",
        method="POST", body=payload,
    )
    return json.loads(out)


def main():
    ap = argparse.ArgumentParser(description="Extract oversized order forms off-platform via the Anthropic API.")
    ap.add_argument("opportunity_ids", nargs="+", help="Salesforce Opportunity Ids")
    ap.add_argument("--target-org", default="rogo", help="sf CLI org alias (default: rogo)")
    ap.add_argument("--model", default=DEFAULT_MODEL, help=f"Anthropic model (default: {DEFAULT_MODEL})")
    ap.add_argument("--write", action="store_true",
                    help="Insert the OFE via the SF REST endpoint (default is a dry run that only prints)")
    ap.add_argument("--allow-no-terms", action="store_true",
                    help="Go on when Rogo's standard terms cannot be fetched from Salesforce (reads then miss them)")
    args = ap.parse_args()

    if not os.environ.get("ANTHROPIC_API_KEY"):
        sys.exit("Set ANTHROPIC_API_KEY in your environment first.")
    if not PROMPT_PATH.exists():
        sys.exit(f"Prompt not found at {PROMPT_PATH}")

    # The same two system blocks as the Apex extractor: the prompt, then Rogo's
    # standard terms (cached), so a large deal is read exactly like any other.
    system_prompt = [{"type": "text", "text": PROMPT_PATH.read_text()}]
    try:
        terms, sources = standard_terms(args.target_org)
    except Exception as e:  # noqa: BLE001 - report and decide below
        terms, sources = None, [f"could not fetch: {e}"]
    if terms:
        system_prompt.append({"type": "text", "text": terms, "cache_control": {"type": "ephemeral"}})
        print("Rogo standard terms sent with each read:")
        for line in sources:
            print(f"  {line}")
    elif args.allow_no_terms:
        print("WARNING: no Rogo standard terms block - reads will miss the online T&Cs, DPA, SLA and subprocessor list.")
    else:
        sys.exit("Rogo's standard terms could not be fetched from Salesforce "
                 f"({'; '.join(sources) or 'none configured'}). Deploy OrderFormExtractionRest, or pass --allow-no-terms.")
    client = Anthropic()

    for opp_id in args.opportunity_ids:
        print(f"\n=== {opp_id} ===")
        opp, docs = docs_for_opp(args.target_org, opp_id)
        if opp is None:
            print("  Opportunity not found."); continue
        if not docs:
            print("  No documents on the Opp or its base."); continue

        body, doc_ids, msg = extract_one(client, args.model, system_prompt, opp, docs, args.target_org)
        if not body:
            print("  No supported/processable documents."); continue

        text = "".join(b.text for b in msg.content if b.type == "text")
        print("  --- extracted JSON ---")
        print(text)
        if msg.stop_reason == "max_tokens":
            print(f"  Reply cut off at the {MAX_TOKENS}-token output limit: its JSON is incomplete. "
                  "Not written.")
            continue

        if args.write:
            res = write_back(args.target_org, opp_id, doc_ids, body)
            print(f"  --- written: status={res.get('status')} id={res.get('extractionId')} "
                  f"{res.get('message') or ''}")
        else:
            print("  (dry run - not written. Re-run with --write to insert the OFE.)")


if __name__ == "__main__":
    main()
