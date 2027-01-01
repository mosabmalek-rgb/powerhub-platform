// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen, waitFor } from "@testing-library/react";
import React from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { RouteAccessGate } from "./RouteAccessGate";

const state = vi.hoisted(() => ({
  user: null as { role: string } | null,
  isAuthenticated: false,
  loading: false,
  setLocation: vi.fn(),
  branchId: 1,
  path: "/readings",
  staffAccessQuery: { data: { role: "owner", permissions: ["manageGenerators", "recordReadings", "manageTeam"], usesPermissionOverride: false }, isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() },
  documentationAccessQuery: { data: { allowed: true }, isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() },
  sitesQuery: { data: [{ id: 1 }] as { id: number }[] | undefined, isLoading: false, isError: false, refetch: vi.fn() },
  featureAccessQuery: { data: { support_chat: true, powerhub_ai_assistant: true } as Record<string, boolean> | undefined, isLoading: false, isError: false, refetch: vi.fn() },
  sitesUseQuery: vi.fn(),
  multiBranchUseQuery: vi.fn(),
  multiBranchQuery: { data: {siteId:1,enabled:false}, isLoading:false, isFetching:false, isError:false },
  featureAccessUseQuery: vi.fn(),
}));

vi.mock("@/_core/hooks/useAuth", () => ({
  useAuth: () => ({ user: state.user, isAuthenticated: state.isAuthenticated, loading: state.loading, error: null, logout: vi.fn(), refresh: vi.fn(), hasSession: state.isAuthenticated, powerHubReachable: true }),
}));
vi.mock("wouter", () => ({ useLocation: () => [state.path, state.setLocation] }));
vi.mock("@/hooks/useBranchFilter", () => ({ useBranchFilter: () => ({ branchId: state.branchId }) }));
vi.mock("@/lib/trpc", () => ({
  trpc: { powerhub: {
    sites: { list: { useQuery: (...args: unknown[]) => { state.sitesUseQuery(...args); return state.sitesQuery; } }, multiBranchAccess: { useQuery: (...args: unknown[]) => { state.multiBranchUseQuery(...args); return state.multiBranchQuery; } } },
    staff: { myFeatureAccess: { useQuery: (...args: unknown[]) => { state.featureAccessUseQuery(...args); return state.featureAccessQuery; } },
      myAccess: { useQuery: () => state.staffAccessQuery } },
    paymentDocumentation: { access: { useQuery: () => state.documentationAccessQuery } },
  } },
}));

afterEach(() => {
  cleanup();
  state.user = null; state.isAuthenticated = false; state.loading = false; state.branchId = 1; state.path = "/readings";
  state.staffAccessQuery = { data: { role: "owner", permissions: ["manageGenerators", "recordReadings", "manageTeam"], usesPermissionOverride: false }, isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() };
  state.documentationAccessQuery = { data: { allowed: true }, isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() };
  state.sitesQuery = { data: [{ id: 1 }], isLoading: false, isError: false, refetch: vi.fn() };
  state.featureAccessQuery = { data: { support_chat: true, powerhub_ai_assistant: true }, isLoading: false, isError: false, refetch: vi.fn() };
  state.multiBranchQuery = { data: {siteId:1,enabled:false}, isLoading:false, isFetching:false, isError:false };
  state.setLocation.mockClear(); state.sitesUseQuery.mockClear(); state.featureAccessUseQuery.mockClear(); state.multiBranchUseQuery.mockClear();
});

describe("RouteAccessGate", () => {
  it("allows an approve-payment-documentation-only account to review, not to open reports", () => {
    state.user = { role: "user" }; state.isAuthenticated = true;
    state.staffAccessQuery = {
      data: { role: "accountant", permissions: ["approvePaymentDocumentation"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn(),
    };
    state.path = "/payment-documentation/review";
    const view = render(<RouteAccessGate><p>توثيق الدفع فقط</p></RouteAccessGate>);
    expect(screen.getByText("توثيق الدفع فقط")).toBeInTheDocument();
    view.unmount();
    state.path = "/reports";
    render(<RouteAccessGate><p>تقارير محظورة</p></RouteAccessGate>);
    expect(screen.queryByText("تقارير محظورة")).not.toBeInTheDocument();
    expect(screen.getByText("هذه الصفحة ليست ضمن صلاحيات حسابك")).toBeInTheDocument();
  });

  it("holds an approval-only route behind a fresh staff access response even when cached rights allow it", () => {
    state.user = { role: "user" }; state.isAuthenticated = true;
    state.path = "/payment-documentation/review";
    state.staffAccessQuery = {
      data: { role: "accountant", permissions: ["approvePaymentDocumentation"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: false, refetch: vi.fn(),
    };
    const view = render(<RouteAccessGate><p>protected review</p></RouteAccessGate>);
    expect(screen.queryByText("protected review")).not.toBeInTheDocument();
    expect(screen.getByText("جارٍ التحقق من صلاحيات الصفحة…")).toBeInTheDocument();

    // A fresh server snapshot revokes the only grant while the component is mounted.
    state.staffAccessQuery = {
      data: { role: "accountant", permissions: [], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn(),
    };
    view.rerender(<RouteAccessGate><p>protected review</p></RouteAccessGate>);
    expect(screen.queryByText("protected review")).not.toBeInTheDocument();
    expect(screen.getByText("هذه الصفحة ليست ضمن صلاحيات حسابك")).toBeInTheDocument();
  });

  it("requires fresh payment-documentation entitlement and fails closed if the feature was disabled", () => {
    state.user = { role: "user" }; state.isAuthenticated = true;
    state.path = "/payment-documentation/review";
    state.staffAccessQuery = {
      data: { role: "collector", permissions: ["approvePaymentDocumentation"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn(),
    };
    state.documentationAccessQuery = {
      data: { allowed: true }, isPending: false, isError: false, isFetchedAfterMount: false, refetch: vi.fn(),
    };
    const view = render(<RouteAccessGate><p>protected review</p></RouteAccessGate>);
    expect(screen.queryByText("protected review")).not.toBeInTheDocument();
    expect(screen.getByText("جارٍ التحقق من صلاحيات الصفحة…")).toBeInTheDocument();
    state.documentationAccessQuery = {
      data: { allowed: false }, isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn(),
    };
    view.rerender(<RouteAccessGate><p>protected review</p></RouteAccessGate>);
    expect(screen.queryByText("protected review")).not.toBeInTheDocument();
    expect(screen.getByText("هذه الصفحة ليست ضمن صلاحيات حسابك")).toBeInTheDocument();
  });

  it.each([
    "/payment-documentation", "/reports", "/collections", "/invoices",
    "/settings", "/inventory", "/workspace", "/financial-dashboard",
  ])("blocks direct navigation to %s for an approval-only customized employee", (path) => {
    state.user = { role: "user" }; state.isAuthenticated = true;
    state.path = path;
    state.staffAccessQuery = {
      data: { role: "accountant", permissions: ["approvePaymentDocumentation"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn(),
    };
    render(<RouteAccessGate><p>sensitive page</p></RouteAccessGate>);
    expect(screen.queryByText("sensitive page")).not.toBeInTheDocument();
    if (path === "/workspace")
      expect(state.setLocation).toHaveBeenCalledWith("/payment-documentation/review");
    else
      expect(screen.getByText("هذه الصفحة ليست ضمن صلاحيات حسابك")).toBeInTheDocument();
  });

  it("selects an ordinary permitted fallback when documentation is disabled", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/workspace";
    state.staffAccessQuery = { data: { role: "accountant", permissions: ["collectPayments", "issueInvoices", "recordReadings"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() };
    state.documentationAccessQuery = { data: { allowed: false }, isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() };
    render(<RouteAccessGate><p>workspace restricted</p></RouteAccessGate>);
    expect(screen.queryByText("workspace restricted")).not.toBeInTheDocument();
    expect(state.setLocation).toHaveBeenCalledWith("/subscribers");
    expect(state.setLocation).not.toHaveBeenCalledWith("/payment-documentation");
  });

  it("does not redirect an approval-only user from workspace until a fresh feature decision", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/workspace";
    state.staffAccessQuery = { data: { role: "accountant", permissions: ["approvePaymentDocumentation"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() };
    state.documentationAccessQuery = { data: { allowed: true }, isPending: false, isError: false, isFetchedAfterMount: false, refetch: vi.fn() };
    const view = render(<RouteAccessGate><p>workspace restricted</p></RouteAccessGate>);
    expect(screen.getByText("جارٍ التحقق من صلاحيات الصفحة…")).toBeInTheDocument();
    expect(state.setLocation).not.toHaveBeenCalled();
    state.documentationAccessQuery = { ...state.documentationAccessQuery, data: { allowed: false }, isFetchedAfterMount: true };
    view.rerender(<RouteAccessGate><p>workspace restricted</p></RouteAccessGate>);
    expect(state.setLocation).not.toHaveBeenCalled();
    expect(screen.getByText("هذه الصفحة ليست ضمن صلاحيات حسابك")).toBeInTheDocument();
    state.documentationAccessQuery = { ...state.documentationAccessQuery, data: { allowed: true } };
    view.rerender(<RouteAccessGate><p>workspace restricted</p></RouteAccessGate>);
    expect(state.setLocation).toHaveBeenCalledWith("/payment-documentation/review");
  });

  it("redirects reading-only staff to readings without a documentation entitlement", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/workspace";
    state.staffAccessQuery = { data: { role: "accountant", permissions: ["recordReadings"], usesPermissionOverride: true },
      isPending: false, isError: false, isFetchedAfterMount: true, refetch: vi.fn() };
    state.documentationAccessQuery = { data: { allowed: false }, isPending: true, isError: false, isFetchedAfterMount: false, refetch: vi.fn() };
    render(<RouteAccessGate><p>workspace restricted</p></RouteAccessGate>);
    expect(state.setLocation).toHaveBeenCalledWith("/readings");
  });

  it("never renders from stale permissions after a failed live authorization check", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/reports";
    state.staffAccessQuery = {
      data: { role: "accountant", permissions: ["viewFinancialReports"], usesPermissionOverride: true },
      isPending: false, isError: true, isFetchedAfterMount: false, refetch: vi.fn(),
    };
    render(<RouteAccessGate><p>sensitive report</p></RouteAccessGate>);
    expect(screen.queryByText("sensitive report")).not.toBeInTheDocument();
    expect(screen.getByText("تعذر التحقق من الصلاحيات")).toBeInTheDocument();
  });

  it("returns an unauthenticated visitor to login", async () => {
    render(<RouteAccessGate><p>تشغيل المولد</p></RouteAccessGate>);
    expect(screen.queryByText("تشغيل المولد")).not.toBeInTheDocument();
    await waitFor(() => expect(state.setLocation).toHaveBeenCalledWith("/login"));
    expect(state.sitesUseQuery).not.toHaveBeenCalled();
  });
  it("renders an authorized generator operational route after checking branch capabilities", () => {
    state.user = { role: "user" }; state.isAuthenticated = true;
    render(<RouteAccessGate><p>تشغيل المولد</p></RouteAccessGate>);
    expect(screen.getByText("تشغيل المولد")).toBeInTheDocument();
    expect(state.sitesUseQuery).toHaveBeenCalled();
  });
  it("prevents a generator entering platform admin route", async () => {
    state.user = { role: "user" }; state.isAuthenticated = true;
    render(<RouteAccessGate platformAdminOnly><p>مركز إدارة المنصة</p></RouteAccessGate>);
    expect(screen.queryByText("مركز إدارة المنصة")).not.toBeInTheDocument();
    await waitFor(() => expect(state.setLocation).toHaveBeenCalledWith("/"));
    expect(state.sitesUseQuery).not.toHaveBeenCalled();
  });
  it("allows chat only when server entitlement is true", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/support-chat";
    render(<RouteAccessGate featureKey="support_chat"><p>مركز الدردشة</p></RouteAccessGate>);
    expect(screen.getByText("مركز الدردشة")).toBeInTheDocument();
    expect(state.featureAccessUseQuery).toHaveBeenCalledWith({ siteId: 1 }, expect.objectContaining({ enabled: true }));
  });
  it("blocks chat when tenant entitlement is disabled", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/support-chat";
    state.featureAccessQuery = { data: { support_chat: false, powerhub_ai_assistant: true }, isLoading: false, isError: false, refetch: vi.fn() };
    render(<RouteAccessGate featureKey="support_chat"><p>مركز الدردشة</p></RouteAccessGate>);
    expect(screen.queryByText("مركز الدردشة")).not.toBeInTheDocument();
    expect(screen.getByText("الميزة غير متاحة لهذا الاشتراك")).toBeInTheDocument();
  });
  it("fails closed when AI entitlement cannot be loaded", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/support-chat";
    state.featureAccessQuery = { data: undefined, isLoading: false, isError: true, refetch: vi.fn() };
    render(<RouteAccessGate featureKey="powerhub_ai_assistant"><p>مساعد PowerHub</p></RouteAccessGate>);
    expect(screen.queryByText("مساعد PowerHub")).not.toBeInTheDocument();
    expect(screen.getByText("تعذر التحقق من إتاحة الميزة")).toBeInTheDocument();
  });
  it("uses the selected branch entitlement", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.branchId = 22; state.path = "/support-chat";
    state.sitesQuery = { data: [{ id: 11 }, { id: 22 }], isLoading: false, isError: false, refetch: vi.fn() };
    render(<RouteAccessGate featureKey="support_chat"><p>مركز الدردشة</p></RouteAccessGate>);
    expect(state.featureAccessUseQuery).toHaveBeenCalledWith({ siteId: 22 }, expect.objectContaining({ enabled: true }));
  });
  it("does not render feature content while sites are loading", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/support-chat";
    state.sitesQuery = { data: undefined, isLoading: true, isError: false, refetch: vi.fn() };
    render(<RouteAccessGate featureKey="support_chat"><p>مركز الدردشة</p></RouteAccessGate>);
    expect(screen.queryByText("مركز الدردشة")).not.toBeInTheDocument();
    expect(screen.getByText("جارٍ التحقق من إتاحة الميزة…")).toBeInTheDocument();
  });
  it("hides the multi-branch route whenever the subscription limit is one", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/branches";
    render(<RouteAccessGate multiBranchOnly><p>إدارة الأفرع</p></RouteAccessGate>);
    expect(screen.queryByText("إدارة الأفرع")).not.toBeInTheDocument();
    expect(screen.getByText("هذه الصفحة غير متاحة لهذا الاشتراك")).toBeInTheDocument();
    expect(state.multiBranchUseQuery).toHaveBeenCalledWith({siteId:1},expect.objectContaining({enabled:true}));
  });

  it("never renders multi-branch content from an unknown or loading entitlement", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/branches";
    state.multiBranchQuery = { data: {siteId:1,enabled:true}, isLoading:false, isFetching:true, isError:false };
    const view = render(<RouteAccessGate multiBranchOnly><p>إدارة الأفرع</p></RouteAccessGate>);
    expect(screen.queryByText("إدارة الأفرع")).not.toBeInTheDocument();
    expect(screen.getByText("جارٍ التحقق من إتاحة الخدمة…")).toBeInTheDocument();
    view.unmount();
    state.multiBranchQuery = { data: {siteId:1,enabled:true}, isLoading:false, isFetching:false, isError:true };
    render(<RouteAccessGate multiBranchOnly><p>إدارة الأفرع</p></RouteAccessGate>);
    expect(screen.queryByText("إدارة الأفرع")).not.toBeInTheDocument();
    expect(screen.getByText("هذه الصفحة غير متاحة لهذا الاشتراك")).toBeInTheDocument();
  });

  it("allows the multi-site workspace only for the selected site and positive entitlement", () => {
    state.user = { role: "user" }; state.isAuthenticated = true; state.path = "/branches";
    state.multiBranchQuery = { data: {siteId:1,enabled:true}, isLoading:false, isFetching:false, isError:false };
    const v = render(<RouteAccessGate multiBranchOnly><p>إدارة الأفرع</p></RouteAccessGate>);
    expect(screen.getByText("إدارة الأفرع")).toBeInTheDocument();
    v.unmount();
    state.multiBranchQuery = { data: {siteId:99,enabled:true}, isLoading:false, isFetching:false, isError:false };
    render(<RouteAccessGate multiBranchOnly><p>إدارة الأفرع</p></RouteAccessGate>);
    expect(screen.queryByText("إدارة الأفرع")).not.toBeInTheDocument();
  });

});
