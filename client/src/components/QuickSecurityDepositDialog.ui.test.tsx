// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { QuickSecurityDepositDialog } from "./QuickSecurityDepositDialog";

const state = vi.hoisted(() => ({ mutate: vi.fn(), options: null as null | { onError: (err: { message: string; data?: {code: string} }) => void } }));
vi.mock("@/lib/trpc", () => ({ trpc: {
  useUtils: () => ({}),
  powerhub: {
    quickSecurityDeposits: {
      accounts: { useQuery: () => ({ data: [{id: 9,name:"صندوق",cash:true},{id:10,name:"مصرف",cash:false}] }) },
      receive: { useMutation: (options: typeof state.options) => { state.options = options; return { mutate: state.mutate, isPending: false }; } },
    },
    subscribers: { directoryPage: { useQuery: () => ({ data: {items:[{id:11,fullName:"مشترك",subscriberNo:"SUB-11"}],totalPages:1} }) } },
  },
} }));
afterEach(() => { cleanup(); state.mutate.mockReset(); });

describe("quick security deposit", () => {
  it.each(["70.50","٧٠٫٥٠","۷۰٫۵۰"])("requires scoped choices and replays the identical amount %s after an uncertain result", (amount) => {
    render(<QuickSecurityDepositDialog siteId={7} online onClose={vi.fn()} />);
    expect(screen.getByRole("button", { name:"حفظ التأمين" })).toBeDisabled();
    fireEvent.change(screen.getByLabelText("المشترك"), {target:{value:"11"}});
    fireEvent.change(screen.getByLabelText("الحساب المستقبِل"), {target:{value:"10"}});
    fireEvent.change(screen.getByLabelText("مبلغ التأمين"), {target:{value:amount}});
    const form = screen.getByRole("button", { name:"حفظ التأمين" }).closest("form")!;
    act(() => {
      fireEvent.submit(form);
      fireEvent.submit(form);
    });
    expect(state.mutate).toHaveBeenCalledTimes(1);
    const saved = state.mutate.mock.calls[0][0];
    expect(saved).toEqual({ siteId:7, subscriberId:11, companyAccountId:10, amount:70.5, paymentMethod:"bank_transfer", referenceNo:undefined, clientOperationId:expect.any(String) });
    expect(screen.getByLabelText("الحساب المستقبِل")).toBeDisabled();
    // A retry cannot be dispatched while the initial request is still in flight.
    fireEvent.submit(form);
    expect(state.mutate).toHaveBeenCalledTimes(1);
    act(() => state.options!.onError({message:"تعذر التحقق من نتيجة الطلب"}));
    act(() => {
      fireEvent.submit(form);
      fireEvent.submit(form);
    });
    expect(state.mutate).toHaveBeenCalledTimes(2);
    expect(state.mutate.mock.calls[1][0]).toEqual(saved);
    act(() => state.options!.onError({message:"الفترة المالية مقفلة",data:{code:"FORBIDDEN"}}));
    expect(screen.getByText(/لم تتأكد نتيجة المحاولة الأولى/)).toBeInTheDocument();
    expect(screen.getByLabelText("الحساب المستقبِل")).toBeDisabled();
    fireEvent.submit(form);
    expect(state.mutate).toHaveBeenCalledTimes(3);
    expect(state.mutate.mock.calls[2][0]).toEqual(saved);
  });
  it("allows correcting a deterministic rejection on the first attempt", () => {
    render(<QuickSecurityDepositDialog siteId={7} online onClose={vi.fn()} />);
    fireEvent.change(screen.getByLabelText("المشترك"), {target:{value:"11"}});
    fireEvent.change(screen.getByLabelText("الحساب المستقبِل"), {target:{value:"9"}});
    fireEvent.change(screen.getByLabelText("مبلغ التأمين"), {target:{value:"10"}});
    const form = screen.getByRole("button", {name:"حفظ التأمين"}).closest("form")!;
    fireEvent.submit(form);
    act(() => state.options!.onError({message:"طريقة القبض لا تطابق نوع الحساب",data:{code:"BAD_REQUEST"}}));
    expect(screen.getByLabelText("الحساب المستقبِل")).not.toBeDisabled();
    fireEvent.change(screen.getByLabelText("الحساب المستقبِل"), {target:{value:"10"}});
    fireEvent.submit(form);
    expect(state.mutate).toHaveBeenCalledTimes(2);
    expect(state.mutate.mock.calls[1][0]).toMatchObject({companyAccountId:10,paymentMethod:"bank_transfer"});
    expect(state.mutate.mock.calls[1][0].clientOperationId).not.toBe(state.mutate.mock.calls[0][0].clientOperationId);
  });
  it.each(["١٬٢٣٤٫٥٠","١٫٠٠١"])("does not submit invalid amount %s", (amount) => {
    render(<QuickSecurityDepositDialog siteId={7} online onClose={vi.fn()} />);
    fireEvent.change(screen.getByLabelText("المشترك"), {target:{value:"11"}});
    fireEvent.change(screen.getByLabelText("الحساب المستقبِل"), {target:{value:"10"}});
    fireEvent.change(screen.getByLabelText("مبلغ التأمين"), {target:{value:amount}});
    fireEvent.submit(screen.getByRole("button",{name:"حفظ التأمين"}).closest("form")!);
    expect(state.mutate).not.toHaveBeenCalled();
  });
  it("blocks entry when disconnected", () => {
    render(<QuickSecurityDepositDialog siteId={7} online={false} onClose={vi.fn()} />);
    expect(screen.getByText(/يلزم الاتصال/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name:"حفظ التأمين" })).toBeDisabled();
    expect(state.mutate).not.toHaveBeenCalled();
  });
});
