// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { SubscriberQuotaDashboardCard } from "./SubscriberQuotaDashboardCard";

describe("SubscriberQuotaDashboardCard", () => {
  afterEach(() => cleanup());

  it("distinguishes unlimited capacity from a zero quota", () => {
    const props = { canRequestUpgrade: true, requesting: false, onRequestUpgrade: vi.fn() };
    const { rerender } = render(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: null, currentCount: 25, remaining: null }} />);
    expect(screen.getByText("حصة غير محدودة · 25 مشترك")).toBeInTheDocument();
    expect(screen.queryByRole("progressbar")).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "طلب إضافة +50" })).not.toBeInTheDocument();
    rerender(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 0, currentCount: 0, remaining: 0 }} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "100");
  });

  it("يعرض تنبيه الاقتراب عند تجاوز 80% من الحصة", () => {
    render(<SubscriberQuotaDashboardCard packageCodes={["basic","advanced","professional","business","vip"]} quota={{ plan: "professional", limit: 500, currentCount: 420, remaining: 80 }} canRequestUpgrade={false} requesting={false} onRequestUpgrade={vi.fn()}  requestingAddon={false} onRequestAddon={vi.fn()}/>);
    expect(screen.getByText("استهلكت 84% من الحد المسموح. اقتربت من الحد الأقصى.")).toBeInTheDocument();
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "84");
    expect(screen.queryByRole("button", { name: "طلب ترقية الباقة" })).not.toBeInTheDocument();
  });

  it("يظهر زر طلب الترقية وينفذ الإجراء عند بلوغ الحد", () => {
    const requestUpgrade = vi.fn();
    render(<SubscriberQuotaDashboardCard packageCodes={["basic","advanced","professional","business","vip"]} quota={{ plan: "basic", limit: 100, currentCount: 100, remaining: 0 }} canRequestUpgrade requesting={false} onRequestUpgrade={requestUpgrade}  requestingAddon={false} onRequestAddon={vi.fn()}/>);
    fireEvent.click(screen.getByRole("button", { name: "طلب ترقية الباقة" }));
    expect(screen.getByText("اختر الباقة المطلوبة")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: /باقة advanced/ }));
    expect(requestUpgrade).toHaveBeenCalledWith("advanced");
    expect(screen.getByText("بلغت الحد الأقصى للمشتركين في باقتك.")).toBeInTheDocument();
  });

  it("updates exhaustion and upgrade controls when refreshed capacity changes", () => {
    const props = { packageCodes: ["basic", "advanced"], canRequestUpgrade: true, requesting: false, onRequestUpgrade: vi.fn() };
    const { rerender } = render(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 100, currentCount: 100, remaining: 0 }} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "100");
    expect(screen.getByRole("button", { name: "طلب ترقية الباقة" })).toBeInTheDocument();

    rerender(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 100, currentCount: 99, remaining: 1 }} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "99");
    expect(screen.getByText("المتبقي: 1 مشترك")).toBeInTheDocument();
    expect(screen.queryByText("بلغت الحد الأقصى للمشتركين في باقتك.")).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "طلب ترقية الباقة" })).not.toBeInTheDocument();

    rerender(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 100, currentCount: 100, remaining: 0 }} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "100");
    expect(screen.getByRole("button", { name: "طلب ترقية الباقة" })).toBeInTheDocument();
  });

  it("keeps the progress indicator bounded when a reduced quota is below current usage", () => {
    render(<SubscriberQuotaDashboardCard packageCodes={["basic", "advanced"]} quota={{ plan: "basic", limit: 100, currentCount: 110, remaining: 0 }} canRequestUpgrade={false} requesting={false} onRequestUpgrade={vi.fn()} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "100");
    expect(screen.getByText("110 مستخدم من 100")).toBeInTheDocument();
    expect(screen.getByText("المتبقي: 0 مشترك")).toBeInTheDocument();
    expect(screen.getByText("بلغت الحد الأقصى للمشتركين في باقتك.")).toBeInTheDocument();
  });

  it("does not display 100 percent while one slot remains or warn below 80 percent", () => {
    const props = { packageCodes: ["basic", "advanced"], canRequestUpgrade: true, requesting: false, onRequestUpgrade: vi.fn() };
    const { rerender } = render(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 1000, currentCount: 999, remaining: 1 }} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "99");
    expect(screen.queryByRole("button", { name: "طلب ترقية الباقة" })).not.toBeInTheDocument();
    rerender(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 1000, currentCount: 799, remaining: 201 }} />);
    expect(screen.getByRole("progressbar")).toHaveAttribute("aria-valuenow", "79");
    expect(screen.queryByText(/اقتربت من الحد الأقصى/)).not.toBeInTheDocument();
    rerender(<SubscriberQuotaDashboardCard {...props} quota={{ plan: "basic", limit: 1000, currentCount: 800, remaining: 200 }} />);
    expect(screen.getByText(/استهلكت 80%/)).toBeInTheDocument();
  });

  it.each([{ eligible: false, enabled: true }, { eligible: true, enabled: false }])("keeps disabled admission distinct from exhaustion: %o", (policy) => {
    const props = { packageCodes: ["basic", "advanced"], canRequestUpgrade: true, requesting: false, onRequestUpgrade: vi.fn() };
    const quota = { plan: "basic", limit: 5, currentCount: 5, remaining: 0, ...policy };
    const { rerender } = render(<SubscriberQuotaDashboardCard {...props} quota={quota} />);
    expect(screen.getByText("إضافة المشتركين غير متاحة وفق السياسة الحالية.")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "طلب ترقية الباقة" })).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "طلب إضافة +50" })).not.toBeInTheDocument();
    rerender(<SubscriberQuotaDashboardCard {...props} quota={{ ...quota, eligible: true, enabled: true }} />);
    expect(screen.queryByText("إضافة المشتركين غير متاحة وفق السياسة الحالية.")).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "طلب ترقية الباقة" })).toBeInTheDocument();
  });

});
