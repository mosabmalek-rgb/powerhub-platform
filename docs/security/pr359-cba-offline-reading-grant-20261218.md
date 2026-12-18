# CB-A offline reading grant boundary

This source-bound candidate adds only an issuer and verifier for a queue-only
reading grant. It is not exposed by an API or used by the browser yet. The
existing local HMAC lease is not a server-issued staff permission and is not
accepted by this verifier. No general route is made accessible offline.

The future issuer must obtain the authenticated user, authorized tenant and
site, device session, open cycle and reading-entry permission from current
server state, not grant authority based on client-supplied IDs. Expiry may be
shorter than 48 hours and may not outlive the authorized cycle. Keys must be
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
