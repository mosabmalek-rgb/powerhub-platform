# CB-A hosted application observation — 2026-12-19

Scope: read-only Vercel deployment metadata and local versioned configuration. This is not a browser/runtime check, a database comparison, a deployment approval, or a change to either hosted environment.

| Observation | Vercel state | Exact source |
| --- | --- | --- |
| Project production alias, `powerhub-platform.vercel.app` | `READY`, target `production`, [deployment](https://vercel.com/mosabmalek-rgb/powerhub-platform/7P9cmBzwzs9hVbweXDb7YFKbdsRC) | `main` at `8602b155c410749ef04b79cb072cc59d5fed76bf` |
| Project latest preview | `READY`, target unset, [deployment](https://vercel.com/mosabmalek-rgb/powerhub-platform/7w6wMC2VduS9kJhUTPpWrN6qy1vU) | `feat/auth-local-first-single-pr` at `0777159ed1cd63bacabb874d7a7510f89321f236` |
| Candidate head on PR #363 | No deployment returned for either the exact Git SHA or branch | `test/cba-runtime-integration-20261207` at `bc52bbe8e97ca0523a91d9c31b739e6ac97c358d` |

The candidate's `vercel.json` disables automatic deploys for both integration and PR #359 working branches. Vercel lists no custom environments for this project and the latest preview does not identify a database target. Do not treat that preview as the identified Supabase recovery/staging database project or infer it is paired with that database.

To accept the target runtime, bind one application revision to a verified application/DB pairing in the authorized test environment, then prove the managed component and schema contracts and run the read-only V2 preflight before any cutover decision. An earlier production deployment or successful disposable restore cannot substitute for that pairing. No credentials, environment-variable contents, or tenant records were read; no deployment or provider action was taken.

## Supabase staging and production catalog observations

A contemporaneous, explicitly read-only PostgreSQL catalog transaction checked the identified `powerhub-staging-dr` project and the production project corroborated by the saved production reference. Both were healthy in `ap-southeast-1` and reported PostgreSQL 17.6. Platform builds differed (staging `17.6.1.166`, production `17.6.1.155`). In both, the corresponding installed extension versions were `pg_net 0.20.4`, `pg_cron 1.6.4`, `pg_trgm 1.6`, `pgcrypto 1.3`, `uuid-ossp 1.1`, and `supabase_vault 0.3.1`.

Each catalog had one `realtime.broadcast_changes` overload; both its interface and definition hash matched. The definitions of the three private chat broadcast triggers still match their respective archived environment hashes and differ across staging, production and the candidate. This corroborates the managed function contract but not equivalence of the app triggers that call it.

Neither catalog had `public.powerhub_payment_completion_targets_v2` or the `public.notification_messages.producer_attempt_id` column. The post-install V2 preflight is therefore **not runnable on either current hosted schema**. No tenant records were inspected and no application data, database schema, project configuration, or provider state was modified.

Additional structural outcomes: staging has `financial_gl_entries` and `financial_gl_lines`; production has neither. Neither target has `cba_offline_reading_device_fences` or `powerhub_cba_reserve_offline_reading_device`. Both retain both invoice-link argument forms and the settlement guard. Staging retains the historical `p6_assert_subscription_guard()`, `p6_subscription_access_status(bigint,timestamptz)` and four-argument mobile touch; production lacks those three. These absences describe the observed environments, not permission to remove objects elsewhere.

The pinned production and preview source both contain the WhatsApp webhook receiver, as does the candidate. The Vercel metadata identifies receiver source only. It does not identify the provider's registered callback subscription, sender version, or last delivery. No callback was invoked. The Android PR-head route proof is independent: the exact Android revision and its 11 matching HTTPS methods and paths do not close all external, scheduled or provider call paths.

## Scheduled caller census (read-only)

An aggregate inspection of `cron.job` found two active local-database jobs in staging and seven in production, with no inactive or other-database rows in either catalog. Exact identifier-token matches were zero in both environments for `powerhub_create_invoice_share_link`, `powerhub_mobile_touch_session`, `p6_assert_subscription_guard`, `p6_subscription_access_status`, `powerhub_cba_reserve_offline_reading_device`, and `powerhub_guard_locked_financial_settlement`. Three production jobs matched the `net` token; `http`, `dblink`, `execute`, and `cron`/ `pg_cron` each matched zero in both. This lexical result does not identify the three destinations or prove indirect call paths absent. No command text, credentials, or tenant records left the database; no jobs or provider calls were invoked.

A follow-up read-only anchored check found all three production commands start with a top-level `SELECT net.http_post(...)`. None matched the pinned production or staging Supabase Edge Functions prefixes, or the production Supabase REST/Auth prefix. All three reference the pinned PowerHub production Vercel alias; none matched the known preview-family or placeholder prefixes. That source linkage does not establish route-level scope, successful deliveries, or downstream database routine calls. No destination, command body, header, job identifier, or secret was retrieved, and no HTTP request was made.

The three direct cron commands each matched one exact allowed production receiver path: invoice notification automation, subscriber retention and payment-documentation retention. The POST handlers exist in the pinned production commit `8602b155` in `server/_core/index.ts`. The notification endpoint delegates to invoice and unified messaging processing plus maintenance/fuel evaluation; the other two call their respective retention workers. No runtime invocations, responses, internal database traces or delivery logs were collected. This is configured caller-to-handler source correspondence, not operational acceptance.

## Follow-up target catalog comparison — 2026-12-20

The catalog-only statements behind `scripts/pr359-cba-target-catalog-readiness.sql`
confirmed PostgreSQL 17.6 on both identified projects, with the same six managed
extension versions and Realtime routine fingerprint. Neither had the V2 event and
target tables, the exact UUID producer fence, or the offline reservation contract.
Staging had both GL relations; production had neither. The observed scheduler
launcher was not parked in either session. The diagnostic deliberately does not
inspect or prove absence of outbound traffic.

The bodies of both the settlement guard and the HTTP rate limiter differ between
staging and production. That is a body-text fingerprint difference, not a claim
that their behavior necessarily differs. For both routines on both targets,
`service_role` may execute and `anon` and `authenticated` may not; observed
routine settings matched between the targets. Catalog presence and matching ACLs
do not replace a behavioral comparison or an exact candidate application/database
pairing. No application tables, credentials, or scheduler commands were read and
no persistent change or provider request was made.
