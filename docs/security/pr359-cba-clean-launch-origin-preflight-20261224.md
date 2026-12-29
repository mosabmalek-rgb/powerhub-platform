# Clean launch origin preflight

Run locally, before wiring a clean target and without calling any receiver:

```sh
node --test scripts/pr359-cba-clean-launch-origin-check.test.mjs
node scripts/pr359-cba-clean-launch-origin-check.mjs inspected-origins.json
```

The input has `approvedTargetOrigin`, `browserBuildOrigin`,
`serverRuntimeOrigin`, `mobileAuthRuntimeOrigin`, and `trialOrigins` with separate
`staging` and `production` entries. Use the canonical HTTPS Supabase origin in each.
Use the approved new project's independently obtained identity for the
expected value, the fully built browser artifact for the browser value
(not a VITE variable alone), and the selected deployment's effective
runtime configuration for the server value. Record the mobile login
runtime separately: `/api/mobile/v1/auth/login` reads the running
server’s `VITE_SUPABASE_URL`, not the compiled browser value or the
server admin `SUPABASE_URL`. Read that setting on the selected
deployment; do not copy either other observation into this field.
These Supabase values do not prove where the Android client sends its
application requests. Also supply `approvedApiOrigin` from the release
configuration, `browserApiOrigin` from the built browser artifact (resolved
against its hosting origin for relative URLs), `androidReleaseApiOrigin`
from the actual release APK's effective configuration, and
`observedApiIngressOrigin` from the selected deployment's API ingress.
If a runtime override makes the effective Android origin indeterminate,
do not substitute the Gradle default. Matching origin strings still do
not verify live HTTP routing or deployment identity.

Supply the full reviewed commit in `expectedPlatformRevision`. Read
`browserBuildRevision`, `serverRuntimeRevision`, and
`observedApiIngressRevision` independently from the build attestation
and deployment/ingress metadata for the exact components inspected above.
If one is not observable, leave the check blocked; do not copy values
across sources. Supply `expectedAndroidApkSha256` from the reviewed release
record and `inspectedAndroidApkSha256` from the exact APK inspected for its
effective origin. A digest match does not itself verify the APK signature
or device behavior.

Take both trial values
from the reviewed project inventory. The checker also pins both historical
trial origins so a swapped or mistyped snapshot cannot reclassify either
as a new launch target. Keep the inspection snapshot out
of Git; do not include credentials, headers or arbitrary configuration.

Immediately before this preflight, collect `targetAvailability.project`
(`ref`, `status`, `postgresBuild`, `observedAt`) from the authenticated
project control plane and `targetAvailability.database` (`projectRef`,
`databaseName`, `serverVersionNum`, `readOnly`, `connected`, `observedAt`)
from an independently target-bound, read-only database connection. Do not
copy identifiers or claim connectivity based on the management response.
Use UTC timestamps within 15 minutes; do not run this check against a paused
target, a different provider build, or old evidence after a resume.
This records availability only, not managed hook or catalog parity.

This tool does not provision, call or change a target. A matched origin
is only configuration evidence: continue to verify target-scoped
credentials, catalog parity, and that the three known old scheduled
HTTP callers and third-party callbacks cannot write to the new target.
The old and new deployments must not share those credentials. Observe
this by scope and configuration, not by firing a retention or send job.
No original-history, global-caller, payment, deployment or release
approval follows from a successful run.
