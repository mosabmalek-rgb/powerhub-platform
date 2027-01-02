import { describe, expect, it } from "vitest";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

describe("admin feature controls production schema contract", () => {
  it("does not depend on legacy tenant plan/package columns", async () => {
    const source = await readFile(fileURLToPath(new URL("./admin-feature-controls-router.ts", import.meta.url)), "utf8");
    expect(source).not.toContain('select("id,name,status,slug,plan,package_code")');
    expect(source).not.toContain("legacyPlan: tenant.plan");
    expect(source).toContain('select("id,name,status,slug")');
    expect(source).toContain("subscription.package_code");
  });

  it("keeps bounded usage matrices free of expired tenant memberships", async () => {
    const source = await readFile(fileURLToPath(new URL("./admin-feature-controls-router.ts", import.meta.url)), "utf8");
    expect(source).toContain(".or(activeTenantMembershipOrFilter()).limit(5000)");
    expect(source).toContain(".or(activeTenantMembershipOrFilter()).limit(10000)");
    expect(source).toContain("isTenantMembershipUnexpired(row)");
  });

  it("uses the product's specialized access APIs for both display states and policies", async () => {
    const source = await readFile(fileURLToPath(new URL("./admin-feature-controls-router.ts", import.meta.url)), "utf8");
    for (const [key, result] of [["payment_documentation", "paymentDocumentationAccessResult"], ["subscriber_portal_logo", "portalLogoAccessResult"]]) {
      expect(source).toContain('rpc("powerhub_' + key + '_access",{p_tenant_id:tenantId})');
      expect(source).toContain(result + ".error");
      expect(source).toContain(key + ": " + result + ".data?.[0]?.allowed === true");
      expect(source).toContain(key + ": " + result + ".data?.[0]?.policy ?? null");
    }
  });
});
