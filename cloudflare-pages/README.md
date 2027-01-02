# PowerHub CB-A working candidate — Cloudflare Pages

This preparation includes the existing Pages adapter, not its old trial-project
pin. It makes no changes to hosted Pages, Vercel, Android, or the database.
Only a separately approved clean Supabase origin is eligible. Both historical
trial projects are denied even if all runtime values agree.

Build on the authorized candidate, using Node 24 and `pnpm install --frozen-lockfile`.
Set `POWERHUB_APPROVED_SUPABASE_ORIGIN` and `VITE_SUPABASE_URL` to the same
independently verified canonical clean project origin, and use that project's
public `VITE_SUPABASE_PUBLISHABLE_KEY`. Run `node cloudflare-pages/build.mjs`.
The command emits `dist/public` with the worker, headers and routes; it does not deploy.
The local build refuses artifacts exceeding documented [Pages Free upload
limits](https://developers.cloudflare.com/pages/platform/limits/) or the
[uncompressed Worker size limit](https://developers.cloudflare.com/workers/platform/limits/).
It writes an exact, deterministic aggregate fingerprint and size receipt to
`dist/pages-artifact-readiness.json` outside the public directory. This is a
size/provenance check only, not a CPU, startup, connectivity, request quota,
provider, or release decision.
The worker binds the exact build origin and public key. Its Content Security Policy permits HTTPS
and secure Realtime WebSockets only to that exact Supabase project, not the
provider wildcard. This does not prove a hosted Realtime subscription.
The clean build starts a project-scoped browser outbox and operation-ID store.
Existing unscoped browser drafts stay untouched and are never imported or replayed
by this build. Reconcile outstanding old drafts separately before cutover.

For any later approved deployment, set the same target/public values plus
`SUPABASE_URL` and `POWERHUB_CLOUDFLARE_PAGES=1` in Pages. Keep
`SUPABASE_SERVICE_ROLE_KEY` and `JWT_SECRET` only as target-authorized runtime
secrets, never build inputs. For this new clean Pages target, configure a Supabase
secret API key (`sb_secret_…`), not a publishable or legacy JWT API key, in
`SUPABASE_SERVICE_ROLE_KEY`. The worker refuses a wrong key type before boot;
key syntax cannot attest which project it belongs to or whether it is active.
Use an independently generated JWT signing
secret of at least 32 characters, not either Supabase API key. The candidate
worker refuses short, reused, or Supabase API-key-shaped signing secrets before booting Express. Keep the
signing secret stable during approved provider-key rotation; changing the signing
secret can invalidate sessions and reset HMAC rate-limit bucket identities.
A build-origin mismatch blocks Express before
initialization. Preserve the existing Express route, role, and scheduler checks.
For Pages preparation explicitly configure `POWERHUB_PAUSE_SCHEDULED_JOBS=true`.
Pages blocks legacy scheduled routes when the value is missing, malformed, or
different in the runtime. An explicit `false` would also require a matching
runtime `CRON_SECRET` and separate cutover authorization; this guard is not
evidence of producer isolation or permission to enable it. On the selected
clean launch project (or any explicitly marked preparation phase), Express
also rejects all scheduled ingress, regardless of Pages mode, pause flag or
legacy bearer. This includes both retention routes, not just messaging.
The Pages candidate also refuses inbound WhatsApp verification and delivery
callbacks by default, before parsing the request or invoking the existing
handler. Keep `POWERHUB_PAGES_WHATSAPP_INGRESS` unset during preparation.
Only the exact value `enabled` admits the existing handler, with its normal
verification and authorization intact. Set that value only during a separately
approved provider handoff after proving old receiver isolation and reconciling
outstanding deliveries. This gate is independent of scheduler pause and does
not block outbound sends or prove old credentials have been retired. Non-Pages
runtimes keep their existing behavior except the selected clean launch project
and explicit preparation phases, which reject all callbacks before parsing and
limiter access even if the legacy enable flag is present.

Keep `POWERHUB_PAGES_SMS_DISPATCH` unset during preparation. The current
TweetSMS delivery worker, including manual and invoice retry paths, skips a
message before claiming it or contacting the provider. An exact `enabled`
is needed for later approved activation and does not bypass the explicit
real-SMS block or the existing preview check. Before any authorized provider
connection check, also opt in separately with
`POWERHUB_PAGES_MESSAGING_PROBES=enabled`. While disabled, Meta/Twilio
configuration checks do not contact the provider and both TweetSMS account
checks stop before reading credentials or updating account status. These
controls do not cover old schedulers or unrelated outbound integrations.

The Pages liveness route does not attest to app readiness, actual credential
scope, Android cutover or provider/cron isolation. Keep scheduled jobs and
provider egress disabled during isolated acceptance. No hosted sender test or
rollout is authorized by this adapter.

The build requires a Git checkout with unchanged tracked files. When Cloudflare
provides `CF_PAGES_COMMIT_SHA`, it must match the checkout. The generated
`powerhub-build.json` records the browser bundle's source revision, and
`GET /api/health` reports the worker bundle's source revision without calling
the database. Both are uncached and omit keys and target URLs. Compare the two
observations with deployment control-plane metadata; they do not attest the
Express runtime configuration, Android binary, or release approval.
