/** Display-only projection for the existing admin feature matrix. Never used to authorize a mutation. */
export function resolveAdminFeatureDisplay(input: {
  featureKey: string;
  subscriptionActive: boolean;
  globallyActive: boolean;
  genericPolicy?: string;
  status: string;
  isQuota: boolean;
  effectiveEnabledFromServer?: boolean;
  effectivePolicyFromServer?: string | null;
}): { enabled: boolean; policy?: string } {
  const specialized = input.featureKey === "payment_documentation" || input.featureKey === "subscriber_portal_logo";
  // Specialized RPCs resolve their own package JSON and entitlement policy.
  // Do not suppress an observed allowed state using a stale generic policy row,
  // and do not guess access from generic rows when either authority is missing.
  if (specialized) {
    const policy = input.effectivePolicyFromServer;
    const eligible = policy === "included" || policy === "addon";
    return { enabled: input.subscriptionActive && input.globallyActive && eligible && input.effectiveEnabledFromServer === true,
      policy: policy === "included" || policy === "addon" || policy === "not_included" ? policy : undefined };
  }
  const eligible = input.genericPolicy === "included" || input.genericPolicy === "addon";
  return { enabled: input.subscriptionActive && input.globallyActive && eligible &&
    (input.effectiveEnabledFromServer ?? (input.isQuota || input.status === "enabled" ||
      (input.status === "inherit" && input.genericPolicy === "included"))),
    policy: input.genericPolicy };
}
