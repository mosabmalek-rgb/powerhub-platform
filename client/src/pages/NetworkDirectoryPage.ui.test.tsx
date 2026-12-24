// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { SubscriberEditor } from "./NetworkDirectoryPage";
vi.mock("@/lib/supabase", () => ({ supabase: {} }));

function editor(submit = vi.fn()) {
  const view = render(<SubscriberEditor editing={undefined} pending={false} onCancel={vi.fn()}
    onSubmit={submit} companyAccounts={[{id: 12, name:"صندوق", accountType:"cash"}]}
    accountsLoading={false} canReceiveDeposit />);
  const form = view.container.querySelector("form")!;
  const input = (name: string) => form.querySelector<HTMLInputElement>(`input[name=${name}]`)!;
  fireEvent.change(input("fullName"), {target:{value:"مشترك تجريبي"}});
  fireEvent.change(input("phone"), {target:{value:"0000001111"}});
  fireEvent.change(input("openingReading"), {target:{value:"12.25"}});
  fireEvent.click(input("securityDepositEnabled"));
  fireEvent.change(input("securityDepositAmount"), {target:{value:"1.13"}});
  fireEvent.change(form.querySelector("select[name=securityDepositCompanyAccountId]")!, {target:{value:"12"}});
  return {...view,form,input,submit};
}
// jsdom's FormData does not serialize synthetic input.files assignments.
function supplyFile() {
  const nativeGet = FormData.prototype.get;
  const file = new File(["photo"],"meter.png",{type:"image/png"});
  vi.spyOn(FormData.prototype,"get").mockImplementation(function(this: FormData, key: string) {
    return key === "openingReadingImage" ? file : nativeGet.call(this,key);
  });
}
afterEach(() => {cleanup(); vi.restoreAllMocks();});

it("holds a single subscriber and receipt submission until the request settles, including image reads", async () => {
  let resolve!: () => void;
  const pending = new Promise<void>(r => { resolve = r; });
  const {form,submit} = editor(vi.fn((_values: unknown) => pending));
  supplyFile();
  act(() => { fireEvent.submit(form); fireEvent.submit(form); });
  await waitFor(() => expect(submit).toHaveBeenCalledTimes(1));
  const first = submit.mock.calls[0][0];
  expect(first).toMatchObject({securityDepositAmount:1.13,securityDepositCompanyAccountId:12,
    openingReadingImageData:"cGhvdG8=",clientOperationId:expect.any(String),
    securityDepositOperationId:expect.any(String),securityDepositPaymentNo:expect.any(String)});
  fireEvent.submit(form);
  expect(submit).toHaveBeenCalledTimes(1);
  await act(async () => resolve());
  fireEvent.submit(form);
  await waitFor(() => expect(submit).toHaveBeenCalledTimes(2));
  expect(submit.mock.calls[1][0]).toEqual(first);
});

it("does not submit a reading image after leaving the subscriber form", async () => {
  const {form,submit,unmount} = editor();
  supplyFile();
  const read = vi.spyOn(FileReader.prototype,"readAsDataURL");
  fireEvent.submit(form);
  expect(read).toHaveBeenCalledTimes(1);
  unmount();
  await new Promise(resolve => setTimeout(resolve,15));
  expect(submit).not.toHaveBeenCalled();
});

it.each(["١٫١٣","۱٫۱۳"])("accepts security deposit %s on new subscriber with the explicit account", async (amount) => {
  const {form,input,submit}=editor();
  fireEvent.change(input("securityDepositAmount"),{target:{value:amount}});
  fireEvent.submit(form);
  await waitFor(()=>expect(submit).toHaveBeenCalledTimes(1));
  expect(submit.mock.calls[0][0]).toMatchObject({
    securityDepositAmount:1.13,securityDepositCompanyAccountId:12,
    securityDepositOperationId:expect.any(String),
  });
});
