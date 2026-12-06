# CB-A — delegated product contract and remaining acceptance

Date: 2026-12-06. Evidence base: `d4502b266e39cd347eae20aab9796df07a135742`.

The project owner authorized continued engineering work and gave general approval in the conversation ("واصل اعطيك الاعتماد والموافقة"). The following are engineering/product decisions under that delegation, not a signed independent review, blanket object ownership approval, production authorization, or a claim that any runtime contract is already implemented.

## Selected functional contract

| Area | Selected behavior for implementation |
| --- | --- |
| Subscriber quota | Count nonarchived subscribers tenant-wide, including suspended subscribers. Archiving frees capacity; explicit restoration consumes capacity and must be checked atomically. |
| Bulk import | Match only live subscribers for ordinary updates. An archived identity must be reported as requiring explicit reconciliation/restoration, not silently restored or duplicated. |
| Entitlements | Inherited capacity = catalog plus currently active approved add-ons. Explicit manual limit overrides inherited capacity; explicit unlimited means no numeric cap, not unrestricted access. Eligibility, current authorization and enabled feature remain separate requirements. |
| Replay | Exact verified replays return the original committed outcome without duplicating effects. Fresh operations remain subject to authorization, entitlement and capacity checks. Ambiguous historical operations must be reconciled rather than guessed, silently reapplied or assigned an invented fingerprint. |
| Reading intent | Bind original normalized reading inputs and operation mode; subsequent correction is a separate audited operation. Preserve original capture instant and committed invoice outcome. |
| Shared payment visibility | Preserve existing capability and account-scope policy. Any expansion of access requires a separate documented decision and independent review; do not infer new rights from a feature flag. |

The first row follows the explicit lifecycle contract in `supabase/migrations/20261007143000_powerhub_subscriber_lifecycle_archive_retention.sql` and isolated parity evidence. The other rows are selected engineering directions under delegation; they must be reviewed against real caller and legacy behavior before promotion. Existing production report paths still count all rows. The bulk matcher and entitlement resolvers still diverge. No destructive data changes, purge policy changes or automatic historic migration are authorized by this register.

## Acceptance checklist (all still open for final release)

- Subscriber: one authoritative writer contract across plain, opening, deposit, offline, bulk and lifecycle; normalized replay at capacity; historical reconciliation; exact read/report/alert parity; concurrency and full HTTP callers.
- Reading: direct/atomic/mobile parity; committed replay across correction and offline claims; deterministic legacy disposition; source review of deferred mobile candidate.
- Visibility and notifications: actual end-to-end scope and capability parity, producer/consumer closure, durable audit and reconciliation.
- Global ordering and ownership: actual caller and dependency closure, consistent lock order, independent per-object review and required signatures.
- Runtime: actual authorized browser/Android end-to-end acceptance, including cache/session/Delta and signed release candidate; isolated native Chromium and Android CI evidence is necessary but insufficient.

No change to any independent-review gate, source pin, release migration, hosted environment or repair activation. No merge. Existing negative approval flags remain authoritative. The user's execution delegation is not a substitute for the independent reviewer.
