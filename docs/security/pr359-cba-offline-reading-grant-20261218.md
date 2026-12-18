# CB-A offline reading grant boundary

This source-bound candidate adds only an issuer and verifier for a queue-only
reading grant. It is not exposed by an API or used by the browser yet. The
existing local HMAC lease is not a server-issued staff permission and is not
accepted by this verifier. No general route is made accessible offline.

The future issuer must obtain the authenticated user, authorized tenant and
site, device session, open cycle and reading-entry permission from current
server state, not grant authority based on client-supplied IDs. Use the PostgreSQL text
`cycle_key` and its exact UTC boundaries, not an invented numeric cycle ID or
a client-local period. A policy change that shifts the cycle boundaries while
leaving the key unchanged still invalidates the stored binding. Grant expiry
is capped at the earliest of 48 hours, the verified entitlement deadline and
the conservatively rounded cycle end; no positive interval means no grant.
This only enforces the time window. The caller must also check the authoritative
authorization and status for the current branch; a timestamp alone is not authority. Keys must be
provisioned separately: only the pinned public key reaches the client. The
verified grant permits a dedicated local draft queue, not a payment, message,
server RPC or protected navigation. Bind the grant to the active stored
identity and scope, purge on logout or observed expiry, and discard on account,
device, branch or cycle change. A real disconnected device cannot learn about
subsequent revocation until it reconnects; all uploads must pass fresh server
authorization and existing idempotency checks.

Unit fixtures exercise actual signatures, wrong key, wrong scope, exact
expiry and attempts to widen claims. Real cold startup, durable expiry across
clock rewind, local draft lifecycle and reconnect acceptance are not claimed.

### Single offline holder: disposable PostgreSQL probe

The normal online device lock can hand over after 15 minutes of inactivity.
That handover cannot revoke a previously signed grant on a disconnected
device. Reserve the offline holder separately, by authenticated user across
all branches, before signing. A same-device reissue can never shorten the
reservation covering an older token; a different device must wait until the
reservation expires. A failure after reservation must not transfer ownership
or shorten a hold. Server uploads still recheck all active access and the
current device. The rollback-only probe uses a temporary table and function to
exercise these rules at exact expiry. It does not install a production
reservation service, issue tokens, or modify the existing online device policy.
A separate two-session probe executes the same reservation statement in a
private disposable schema. It waits for PostgreSQL to identify the first
writer as the actual blocker; after commit the contender loses, while after
rollback it acquires the reservation. The schema is removed and its absence
is checked before reporting the result.

### Fresh application entitlement

The server-only branch resolver consumes a fresh snapshot under the existing
service-only access check. It does not inherit the online administrator,
owner, general-assignment or cancelled-subscription retention paths.
A directly assigned technician needs both effective reading capabilities,
subject to the platform's denials. The branch and tenant must be active,
and any scheduled suspension or known membership/subscription end shortens
the grant window. No API calls this resolver yet; it does not authenticate
a user, select a device, reserve a grant or permit an offline upload.

The unmounted issuer candidate composes freshly resolved branch entitlement,
authoritative cycle bounds, and an exclusive committed device-fence receipt
before returning a signature. An uncertain commit returns no grant. Its tests
use an injected adapter and ephemeral signing keys; they do not prove production
storage, an authenticated HTTP path or browser acceptance. The eventual storage
adapter must verify the live device row in the same transaction as reservation,
and return only after commit. No runtime entry point or rollout is enabled.

### Installed persistent candidate reservation (not production activation)
The independently restored candidate now carries a private RLS-enabled device-fence table and a service-only RPC. The RPC validates the fresh online device row under its existing row-first lock and atomically reserves at most 48 hours; it cannot refresh the online lease. Same-device renewal never shortens an outstanding grant and a new online device cannot take over an unexpired offline hold. Application roles cannot read or write the underlying table directly. The authenticated disposable tRPC proof calls this RPC via the real local PostgREST adapter and observes the committed row from a separate connection. The multi-session race runs the installed routine under service_role and separately proves non-shortening and handover denial. The database-name guard still prevents hosted execution; application router mounting, persistent key provisioning, expired-fence retention policy and operational acceptance remain explicit release gates.
