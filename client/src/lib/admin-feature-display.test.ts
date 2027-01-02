import { describe, expect, it } from "vitest";
import { resolveAdminFeatureDisplay } from "./admin-feature-display";

const base = { subscriptionActive: true, globallyActive: true, genericPolicy: "not_included",
  status: "inherit", isQuota: false, effectiveEnabledFromServer: true, effectivePolicyFromServer: "included" };

describe("admin feature matrix: authoritative display only", () => {
  for (const featureKey of ["payment_documentation", "subscriber_portal_logo"]) {
    it("reflects the specialized policy instead of the legacy generic row: " + featureKey, () => {
      expect(resolveAdminFeatureDisplay({ ...base, featureKey })).toEqual({ enabled: true, policy: "included" });
      expect(resolveAdminFeatureDisplay({ ...base, featureKey, effectivePolicyFromServer: "addon" })).toEqual({ enabled: true, policy: "addon" });
    });
    it("never guesses an allowed state without specialized evidence: " + featureKey, () => {
      for (const patch of [{ effectiveEnabledFromServer: false }, { effectiveEnabledFromServer: undefined },
        { effectivePolicyFromServer: null }, { effectivePolicyFromServer: "not_included" },
        { subscriptionActive: false }, { globallyActive: false }]) {
        expect(resolveAdminFeatureDisplay({ ...base, featureKey, genericPolicy: "included", ...patch }).enabled).toBe(false);
      }
    });
  }
  it("preserves generic behavior and does not use another feature's specialized policy", () => {
    expect(resolveAdminFeatureDisplay({ ...base, featureKey: "support_chat" }).enabled).toBe(false);
    expect(resolveAdminFeatureDisplay({ ...base, featureKey: "support_chat", genericPolicy: "addon", effectiveEnabledFromServer: true }).enabled).toBe(true);
    expect(resolveAdminFeatureDisplay({ ...base, featureKey: "reports", genericPolicy: "included", effectiveEnabledFromServer: undefined }).enabled).toBe(true);
    expect(resolveAdminFeatureDisplay({ ...base, featureKey: "reports", genericPolicy: "included", effectiveEnabledFromServer: false }).enabled).toBe(false);
  });
});
