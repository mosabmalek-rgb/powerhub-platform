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
  it("requires explicit scoped choices and replays the identical attempt after an uncertain result", () => {
    render(<QuickSecurityDepositDialog siteId={7} online onClose={vi.fn()} />);
    expect(screen.getByRole("button", { name:"حفظ التأمين" })).toBeDisabled();
    fireEvent.change(screen.getByLabelText("المشترك"), {target:{value:"11"}});
    fireEvent.change(screen.getByLabelText("الحساب المستقبِل"), {target:{value:"10"}});
    fireEvent.change(screen.getByLabelText("مبلغ التأمين"), {target:{value:"70.50"}});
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
  });
  it("blocks entry when disconnected", () => {
    render(<QuickSecurityDepositDialog siteId={7} online={false} onClose={vi.fn()} />);
    expect(screen.getByText(/يلزم الاتصال/)).toBeInTheDocument();
    expect(screen.getByRole("button", { name:"حفظ التأمين" })).toBeDisabled();
    expect(state.mutate).not.toHaveBeenCalled();
  });
});
