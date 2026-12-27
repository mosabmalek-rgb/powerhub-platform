# CB-A outbound WhatsApp candidate (no runtime activation)

The exact-branch readiness audit identifies SMS-only automatic dispatch. A
WhatsApp status callback is not outbound capability. This detached preview
renders a static-template request shape published by
[Meta](https://developers.facebook.com/documentation/business-messaging/whatsapp/overview)
and classifies a synthetic provider response, without network code or
credentials. It does not establish that any template, phone ID or API version
is available to a PowerHub company. A separate invoice-button preview constructs only the dynamic path suffix
for an already-issued invoice and a matching, unexpired share record. It checks
the precise approved URL pattern and does not generate a new invoice token,
resolve a template, deliver traffic or support payment templates. The button
component follows the
[Meta template components example](https://developers.facebook.com/docs/whatsapp/api/messages/message-templates/interactive-message-templates);
that example is archived and does not substitute for Cloud API verification.

Before adding a live dispatcher, require all of the following:

1. Resolve the approved template, its exact language and input schema, sender,
   recipient eligibility and feature permission from the claimed tenant/site
   job; never trust a request-supplied sender, scope or approval label.
2. Persist one attempt before transport. Simultaneous claims for one operation
   must not both perform transport. A crash after that boundary, transport
   timeout, malformed reply, or failed receipt write must not requeue the
   operation automatically. Test each failure and reboot path using a fake
   transport and an independent reader of the committed attempt.
3. Bind incoming status to the authorized sender and tenant, and correlate it
   to one durable attempt. Keep a callback arriving before the send reply for
   reconciliation. Do not let duplicate or out-of-order statuses downgrade a
   terminal record. Prove tenant-scoped identity uniqueness and cross-tenant
   denial; repeated callbacks must not start new attempts.
4. Enforce the activation boundary before any provider call. Verify opt-in,
   exact templates, enabled account and worker/callback ownership separately
   on the intended configuration. No activation or live send is authorized
   by a passing preview test.

Provider submission, provider hold and delivery are different states. The
preview never labels a synchronous response delivered and always disables
automatic retry. Missing or unrecognized evidence requires reconciliation.
