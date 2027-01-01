// This is a client transport selector only. The server's public token,
// entitlement, validation and rate-limit checks remain authoritative.
export function isAnonymousPublicPaymentDocumentationOperation(
  pathname: string, operation: { path: string; type: string },
): boolean {
  if (!/^\/payment-documentation\/public\/[^/]+\/?$/.test(pathname)) return false;
  return (operation.type === "query" && operation.path === "powerhub.paymentDocumentation.publicContext") ||
    (operation.type === "mutation" && operation.path === "powerhub.paymentDocumentation.publicSubmit");
}
