# CB-A A2: legacy receipt coverage at handoff

This is an evidence procedure, not a deployment, cutover, or send approval.
Use an authorized snapshot of a target that already has the candidate V2
schema. Preserve the original legacy configuration and delivery records.
The existing V2 preflight and this legacy companion are both required;
neither diagnostic can clear the other.

1. Record the exact deployed worker revision and installed payment-automation
   revision for each covered tenant, site, and automation. Compare the actual
   receipt selector to the legacy source at `8602b155`
   (`server/powerhub-unified-messaging.ts`, payment branch). If the selector
   differs, do not apply the companion as evidence for that worker.
2. Obtain the relevant legacy scheduler window and handoff boundary as
   timestamped evidence. Use `payments.created_at`, not `paid_at`, a
   maximum V2 event ID, or the latest message timestamp. Record the basis
   of the lower and exclusive upper bound per automation. A guessed bound,
   an unproven worker gap, a late completion whose creation is outside the
   supplied window, or a still-running worker means coverage is unresolved.
3. Use `bash scripts/pr359-cba-a2-handoff-snapshot.sh` to emit a single
   input stream for the authorized snapshot's psql session. It binds both
   diagnostics to the same tenant in a read-only repeatable-read transaction
   and always rolls it back. The session must already have unrestricted
   SELECT visibility on the report inputs. The driver stops before emitting
   any report if table privileges are missing or row-level filtering is
   active; it does not switch roles or alter row security. Supply psql variables
   `cba_legacy_tenant_id`, `cba_legacy_site_id`,
   `cba_legacy_automation_id`, `cba_legacy_start_utc`, and
   `cba_legacy_end_utc`; UTC values are explicit ISO-8601 strings ending
   in `Z`. Include the exact source revision, snapshot time, and all scope
   and window evidence alongside the aggregate output.
4. Resolve missing events and ambiguous delivery custody before any future
   separately approved handoff. Exact legacy terminal evidence is still
   reported for review; it never becomes a V2 event. An event without a
   target for this exact automation is flagged for review rather than accepted
   as coverage. Record any intentional eligibility exclusion explicitly; do
   not create a target or resend from this report. The legacy selector
   did not filter refunds; a matching legacy SMS receipt row for a refund
   appears separately as refund_receipt_anomalies, including exact keys stored only
   in the payload. An anomaly is a claim, not delivery proof. It never counts as a
   missing receipt event or as valid delivery proof. Absence of a gap in the
   supplied window does not prove completeness outside it. Do not send,
   retry, backfill, retire, or drain as part of this procedure.

For approval review, retained evidence also needs the exact V2 application
and database pairing, a reconciled legacy producer watermark per covered
scope, provider-outcome evidence where needed, and a separately approved
handoff plan. Report counts and dispositions only, not message bodies,
recipients, provider identifiers, or credentials.
