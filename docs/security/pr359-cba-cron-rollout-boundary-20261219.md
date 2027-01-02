# Verified cron receiver compatibility boundaries

Source-only comparison of deployed production `8602b155c410749ef04b79cb072cc59d5fed76bf` with candidate `8612a70da44482e94c0d7d525668b4dd4fc5268f`, bound to the three exact configured production handlers observed read-only in the scheduled caller census. No endpoint was invoked. No delivery, hosted configuration, database writes, credentials, mail or SMS were inspected or changed.

| Scheduled handler | Reviewed candidate vs deployed source | Required rollout evidence |
| --- | --- | --- |
| Invoice notification automation | Same path, HTTP method/auth order and five top-level result children. An HTTP 200 may now carry `ok:false,status:"completed_with_unresolved"`; ordinary completion is `ok:true,status:"completed"`. Legacy claim/finish/touch RPCs are replaced by fenced V2 claim/finish/touch, queueing and payment/subscriber pages. | Match candidate app SHA to installed compatible database fingerprints; establish that legacy and V2 producers cannot overlap. Reconcile legacy claims, pending/provider-custody outcomes and durable V2 watermarks. Don't automatically replay an unresolved result. |
| Subscriber retention | Handler and worker source unchanged; reports `claimed,purged,failed,failures`. Authentication and method handling remain the same. | Check deployed grant/worker compatibility and reconcile result counts; an HTTP 200 is not proof all items were purged. |
| Payment-documentation retention | Same route name but worker changes from request-based receipt cleanup to a 15-day storage-age scan across receipt, reading and chat images. Produces dry-run, detachment and claim statistics; 500 error code changes to `storage_image_retention_failed`. Candidate defaults to dry-run absent an explicit opt-out environment value, and accepts a JSON boolean dry-run override. The old handler ignores that override. | Do not probe the deployed handler with a dry-run body. Confirm the candidate is bound to the isolated target before any candidate-only dry-run, and explicitly validate retention scope and monitoring response schema before a rollout. |

All three require the configured bearer secret and return 401 for missing or invalid authentication, 405 for authenticated non-POST, and 500 for unexpected failure. Those source contracts are not proof of installed secrets or successful jobs. The worker SMS RPC names matching across revisions likewise does not establish semantic parity: the installed database versions define custody and eligibility behavior. Keep production/staging and provider state unchanged. Do not set operational or external-caller approval on this evidence.

## Clean-launch scheduler pause

A separately approved deployment can set `POWERHUB_PAUSE_SCHEDULED_JOBS=true` to return
`410 scheduled_jobs_disabled` for the entire `/api/scheduled` namespace, before
parsing a request or invoking any of the three prior workers. Any set value other
than the exact string `false` leaves the receiver paused. An absent value
preserves existing deployments. With an explicit `false`, existing bearer and
method checks still apply. Do not unset/unpause until the receiver, credential and
target identities have been reviewed and the old schedulers cannot reach the
new target. This switch does not stop provider webhooks, direct SQL jobs, other
routes, or a worker that is already running. It is a release control, not proof
of hosted isolation or authorization to change current settings.
