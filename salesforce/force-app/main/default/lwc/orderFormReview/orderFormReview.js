import { LightningElement, api } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { notifyRecordUpdateAvailable } from 'lightning/uiRecordApi';
import load from '@salesforce/apex/OrderFormFindingActions.load';
import accept from '@salesforce/apex/OrderFormFindingActions.accept';
import dismiss from '@salesforce/apex/OrderFormFindingActions.dismiss';
import rereview from '@salesforce/apex/OrderFormFindingActions.rereview';
import muteAlert from '@salesforce/apex/OrderFormFindingActions.muteAlert';

const RANK = { High: 0, Medium: 1, Low: 2 };
const BADGE = {
    High: 'slds-badge slds-theme_error',
    Medium: 'slds-badge slds-theme_warning',
    Low: 'slds-badge',
    Info: 'slds-badge'
};
const STATUS_BADGE = {
    Verified: 'slds-badge slds-theme_success',
    'Needs Review': 'slds-badge slds-theme_warning',
    Unverified: 'slds-badge'
};

export default class OrderFormReview extends LightningElement {
    @api recordId;
    screen;
    error;
    busy = false;
    showDecided = false;
    edits = {};

    connectedCallback() {
        this.refresh();
    }

    async refresh() {
        try {
            this.screen = await load({ extractionId: this.recordId });
            this.error = undefined;
        } catch (e) {
            this.error = this.messageOf(e);
        }
    }

    get statusLabel() {
        return (this.screen && this.screen.verification) || 'Not checked yet';
    }

    get statusClass() {
        return STATUS_BADGE[this.statusLabel] || 'slds-badge';
    }

    get reviewLine() {
        if (!this.screen || !this.screen.reviewStatus) return 'Not reviewed yet';
        return 'Review: ' + this.screen.reviewStatus + (this.screen.reviewStale ? ' (out of date - re-review)' : '');
    }

    get notes() {
        const text = (this.screen && this.screen.verificationNotes) || '';
        return text.split('\n').filter((t) => t).map((t, i) => ({ key: 'n' + i, text: t }));
    }

    get alerts() {
        return ((this.screen && this.screen.alerts) || []).map((a) => ({ ...a, badge: BADGE[a.severity] || 'slds-badge' }));
    }

    get hasAlerts() {
        return this.alerts.length > 0;
    }

    get findings() {
        return ((this.screen && this.screen.findings) || []).map((f) => ({
            ...f,
            badge: BADGE[f.severity] || 'slds-badge',
            currentDisplay: f.currentValue === null || f.currentValue === undefined || f.currentValue === '' ? '(blank)' : f.currentValue,
            proposedDisplay: f.action === 'Clear Value' ? '(blank)'
                : (f.proposedValue === null || f.proposedValue === undefined || f.proposedValue === '' ? '-' : f.proposedValue),
            isSet: f.canApply && f.action === 'Set Value',
            acceptLabel: f.canApply ? 'Accept and apply' : 'Accept',
            showManual: !f.canApply,
            manualNote: f.productRef ? 'Product line finding: accepting records the decision; fix the line itself.'
                : (f.action === 'Unresolved' ? 'The sources cannot settle this: accept to note it, or dismiss.'
                    : 'Accepting records the decision; nothing is written.'),
            meta: [f.category, f.origin].filter((x) => x).join(' · ')
        }));
    }

    get openFindings() {
        return this.findings
            .filter((f) => f.status === 'Open')
            .sort((a, b) => (RANK[a.severity] ?? 9) - (RANK[b.severity] ?? 9));
    }

    get decidedFindings() {
        return this.findings.filter((f) => f.status !== 'Open');
    }

    get hasOpen() {
        return this.openFindings.length > 0;
    }

    get openCount() {
        return this.openFindings.length;
    }

    get hasDecided() {
        return this.decidedFindings.length > 0;
    }

    get decidedToggleLabel() {
        return (this.showDecided ? 'Hide' : 'Show') + ' decided findings (' + this.decidedFindings.length + ')';
    }

    handleValue(event) {
        const id = event.target.dataset.id;
        this.edits[id] = { ...(this.edits[id] || {}), value: event.target.value };
    }

    handleNote(event) {
        const id = event.target.dataset.id;
        this.edits[id] = { ...(this.edits[id] || {}), note: event.target.value };
    }

    handleAccept(event) {
        const id = event.target.dataset.id;
        const edit = this.edits[id] || {};
        this.run(() => accept({ findingId: id, value: edit.value || null, note: edit.note || null }), 'Accepted.');
    }

    handleDismiss(event) {
        const id = event.target.dataset.id;
        const edit = this.edits[id] || {};
        if (!edit.note) {
            this.toast('error', 'Add a note saying why it is dismissed.');
            return;
        }
        this.run(() => dismiss({ findingId: id, note: edit.note }), 'Dismissed.');
    }

    handleRereview() {
        this.run(() => rereview({ extractionId: this.recordId }), 'Review started - refresh in a minute or two.');
    }

    handleMute(event) {
        const id = event.target.dataset.id;
        this.run(() => muteAlert({ alertId: id, extractionId: this.recordId }), 'Alert muted.');
    }

    toggleDecided() {
        this.showDecided = !this.showDecided;
    }

    async run(fn, okMessage) {
        this.busy = true;
        try {
            this.screen = await fn();
            this.edits = {};
            this.toast('success', okMessage);
            notifyRecordUpdateAvailable([{ recordId: this.recordId }]);
        } catch (e) {
            this.toast('error', this.messageOf(e));
        } finally {
            this.busy = false;
        }
    }

    messageOf(e) {
        return (e && e.body && e.body.message) || (e && e.message) || 'Something went wrong.';
    }

    toast(variant, message) {
        this.dispatchEvent(new ShowToastEvent({ title: variant === 'error' ? 'Could not do that' : 'Done', message, variant }));
    }
}
