// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import React from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { BulkSubscriberImport } from "./BulkSubscriberImport";
import { loadExcelJS } from "@/lib/lazy-report-deps";

const state = vi.hoisted(() => ({ mutate: vi.fn(), onSaved: vi.fn().mockResolvedValue(undefined), toastError: vi.fn(), options: null as null | { onSuccess: (value: { created: Array<{ sourceRow: number; fullName: string; subscriberNo: string }>; updated: Array<{ sourceRow: number; fullName: string; subscriberNo: string }>; failed: Array<{ sourceRow: number; fullName: string; reason: string }>; message: string }, variables: { siteId: number; clientOperationId: string }) => Promise<void>; onError: (error: { message: string }, variables: { siteId: number; clientOperationId: string }) => void } }));


vi.mock("@/lib/trpc", () => ({ trpc: { powerhub: { subscribers: { bulkImport: { useMutation: (options: typeof state.options) => { state.options = options; return { mutate: state.mutate, isPending: false }; } } } } } }));
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: state.toastError } }));

describe("استيراد المشتركين من Excel", () => {
  afterEach(() => { cleanup(); state.mutate.mockReset(); state.onSaved.mockClear(); state.toastError.mockReset(); state.options = null; });

  it("يعرض مدخل الملف والقالب مع توضيح أن الرقم المرجعي للتحديث فقط", () => {
    render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    expect(screen.getByText("إضافة مشتركين جماعياً")).toBeInTheDocument();
    expect(screen.getByText(/الرقم المرجعي في الملف يُستخدم فقط عند تفعيل تحديث/)).toBeInTheDocument();
    expect(screen.getByText("تنزيل القالب")).toBeInTheDocument();
    expect(screen.getByLabelText("رفع ملف Excel", { selector: "input" })).toHaveAttribute("accept", expect.stringContaining(".xlsx"));
  });

  it("ينقل التأمين الإحصائي فقط من عمود Excel الاختياري دون إنشاء بيانات دفع",async()=>{
    const {default:ExcelJS}=await loadExcelJS();
    const wb=new ExcelJS.Workbook(); const sheet=wb.addWorksheet("import");
    sheet.addRow(["الاسم الكامل","رقم الجوال الدولي","رقم واتساب","العنوان","نوع الاشتراك","الرقم المرجعي","القراءة الافتتاحية","تاريخ القراءة الافتتاحية","التأمين الإحصائي فقط"]);
    sheet.addRow(["مشترك إحصائي","+970599000098","","","سكني","","","","١٢٥٫٥"]);
    for (let index = 0; index < 12; index += 1) sheet.addRow(["", "", "", "", "سكني", "", "", "", ""]);
    const upload={name:"statistics.xlsx",arrayBuffer:vi.fn().mockResolvedValue(await wb.xlsx.writeBuffer())} as unknown as File;
    render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved}/>);
    const input=screen.getByLabelText("رفع ملف Excel",{selector:"input"});
    Object.defineProperty(input,"files",{configurable:true,value:[upload]});fireEvent.change(input);
    await vi.waitFor(()=>expect(screen.getByText("مشترك إحصائي")).toBeInTheDocument());
    expect(screen.getByText("125.5")).toBeInTheDocument();
    expect(screen.queryByText(/أدخل الاسم الكامل/)).toBeNull();
    fireEvent.click(screen.getByRole("button",{name:/حفظ 1 مشتركاً سليماً/}));
    expect(state.mutate).toHaveBeenCalledWith(expect.objectContaining({rows:[{sourceRow:2,subscriberNo:undefined,fullName:"مشترك إحصائي",phone:"+970599000098",whatsappNumber:undefined,address:undefined,subscriptionType:"residential",importedDepositStatistic:"125.5"}]}));
  });

  it("لا يرسل الرقم المرجعي عند إنشاء مشترك جديد، ويترك رقم المشترك للخادم", async () => {
    const { default: ExcelJS } = await loadExcelJS();
    const sourceWorkbook = new ExcelJS.Workbook();
    const sourceSheet = sourceWorkbook.addWorksheet("استيراد المشتركين");
    sourceSheet.addRow(["الاسم الكامل", "رقم الجوال الدولي", "العنوان", "نوع الاشتراك", "الرقم المرجعي", "القراءة الافتتاحية", "تاريخ القراءة الافتتاحية"]);
    sourceSheet.addRow(["أحمد العلي", "+970599000001", "غزة", "سكني", "SUB-NORTH-001", 12.52, "2026-10-10"]);
    sourceSheet.addRow(["", "", "", "", "", 99.25]);
    const workbookBuffer = await sourceWorkbook.xlsx.writeBuffer();
    const uploadFile = {
      name: "subscribers.xlsx",
      arrayBuffer: vi.fn().mockResolvedValue(workbookBuffer),
    } as unknown as File;
    render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    const uploadInput = screen.getByLabelText("رفع ملف Excel", { selector: "input" });
    Object.defineProperty(uploadInput, "files", { configurable: true, value: [uploadFile] });
    fireEvent.change(uploadInput);
    await vi.waitFor(() => expect(screen.getByText("أحمد العلي")).toBeInTheDocument());
    expect(state.toastError).not.toHaveBeenCalled();
    expect(screen.getByText("12.52")).toBeInTheDocument();
    expect(screen.getByText("99.25")).toBeInTheDocument();
    expect(screen.getByText(/أدخل الاسم الكامل/)).toBeInTheDocument();
    expect(screen.getByText(/سيُحفظ الملف كاملاً داخل معاملة ذرية/)).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: /حفظ 1 مشتركاً سليماً/ }));
    expect(state.mutate).toHaveBeenCalledWith(expect.objectContaining({
      siteId: 7,
      updateExisting: false,
      clientOperationId: expect.any(String),
      approveOpeningReadings: true,
      rows: [{ sourceRow: 2, subscriberNo: undefined, fullName: "أحمد العلي", phone: "+970599000001", whatsappNumber: undefined, address: "غزة", subscriptionType: "residential", openingReading: "12.52", openingReadingAt: expect.any(String) }],
    }));
  });
});
async function workbookFile(count: number, name = "subscribers.xlsx") {
  const { default: ExcelJS } = await loadExcelJS();
  const workbook = new ExcelJS.Workbook();
  const sheet = workbook.addWorksheet("import");
  sheet.addRow(["الاسم الكامل", "رقم الجوال", "رقم واتساب", "العنوان", "نوع الاشتراك", "الرقم المرجعي", "القراءة الافتتاحية", "تاريخ القراءة الافتتاحية", "التأمين الإحصائي فقط"]);
  for (let index = 0; index < count; index += 1) {
    sheet.addRow([`مشترك تجريبي ${index + 1}`, `+970599${String(index + 1).padStart(6, "0")}`, "", "", "سكني", "", "", "", ""]);
  }
  return { name, arrayBuffer: vi.fn().mockResolvedValue(await workbook.xlsx.writeBuffer()) } as unknown as File;
}

function uploadFile(file: File) {
  const input = screen.getByLabelText("رفع ملف Excel", { selector: "input" });
  Object.defineProperty(input, "files", { configurable: true, value: [file] });
  fireEvent.change(input);
}

describe("سلامة حدود ومعاينة الاستيراد الجماعي", () => {
  afterEach(() => { cleanup(); state.mutate.mockReset(); state.onSaved.mockClear(); state.toastError.mockReset(); state.options = null; });

  it("يقبل 300 صفاً ويرفض الملف الأكبر كاملاً ولا يترك معاينة الملف السابق قابلة للحفظ", async () => {
    const allowed = await workbookFile(300);
    const oversized = await workbookFile(301);
    render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(allowed);
    await screen.findByRole("button", { name: /حفظ 300 مشتركاً سليماً/ });
    uploadFile(oversized);
    await vi.waitFor(() => expect(state.toastError).toHaveBeenCalledWith(expect.stringContaining("أكثر من 300 صف بيانات")));
    expect(screen.queryByRole("button", { name: /حفظ .* مشتركاً سليماً/ })).toBeNull();
    expect(state.mutate).not.toHaveBeenCalled();
  });

  it("يلغي المعاينة القديمة عند اختيار ملف غير صالح بدل إرسال بيانات الملف السابق", async () => {
    const allowed = await workbookFile(1);
    render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(allowed);
    await screen.findByRole("button", { name: /حفظ 1 مشتركاً سليماً/ });
    uploadFile({ name: "invalid.csv" } as File);
    expect(state.toastError).toHaveBeenCalledWith("استخدم ملف Excel بصيغة .xlsx فقط.");
    expect(screen.queryByRole("button", { name: /حفظ .* مشتركاً سليماً/ })).toBeNull();
    expect(state.mutate).not.toHaveBeenCalled();
  });

  it("يحفظ مفتاح المحاولة غير المحسومة لإعادة المحاولة نفسها ويمنع تغيير حمولة الاستيراد", async () => {
    const allowed = await workbookFile(1);
    render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(allowed);
    const save = await screen.findByRole("button", { name: /حفظ 1 مشتركاً سليماً/ });
    fireEvent.click(save);
    const first = state.mutate.mock.calls[0][0];
    fireEvent.click(save);
    expect(state.mutate).toHaveBeenCalledTimes(1);
    act(() => state.options!.onError({ message: "تعذر تأكيد النتيجة" }, first));
    fireEvent.click(screen.getByLabelText("تحديث المشتركين المطابقين"));
    fireEvent.click(save);
    expect(state.mutate).toHaveBeenCalledTimes(1);
    expect(state.toastError).toHaveBeenCalledWith(expect.stringContaining("محاولة حفظ سابقة غير محسومة"));
    fireEvent.click(screen.getByLabelText("تحديث المشتركين المطابقين"));
    fireEvent.click(save);
    expect(state.mutate).toHaveBeenCalledTimes(2);
    expect(state.mutate.mock.calls[1][0]).toEqual(first);
    await act(async () => { await state.options!.onSuccess({ created: [], updated: [], failed: [], message: "synthetic" }, first); });
    expect(screen.getByRole("button", { name: "اكتمل الحفظ" })).toBeDisabled();
  });
});

describe("ربط معاينة ملف المشتركين بالفرع والمستخدم", () => {
  afterEach(() => { cleanup(); state.mutate.mockReset(); state.onSaved.mockClear(); state.toastError.mockReset(); state.options = null; });

  it("يلغي المعاينة عند تبديل الفرع أو المستخدم ولا ينقل ملفاً من نطاق إلى آخر", async () => {
    const file = await workbookFile(1);
    const view = render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(file);
    await screen.findByRole("button", { name: /حفظ 1 مشتركاً سليماً/ });
    view.rerender(<BulkSubscriberImport siteId={8} userId={17} onSaved={state.onSaved} />);
    expect(screen.queryByRole("button", { name: /حفظ .* مشتركاً سليماً/ })).toBeNull();
    uploadFile(file);
    await screen.findByRole("button", { name: /حفظ 1 مشتركاً سليماً/ });
    view.rerender(<BulkSubscriberImport siteId={8} userId={18} onSaved={state.onSaved} />);
    expect(screen.queryByRole("button", { name: /حفظ .* مشتركاً سليماً/ })).toBeNull();
    expect(state.mutate).not.toHaveBeenCalled();
  });

  it("يتجاهل قراءة Excel المتأخرة لفرع سابق حتى عند العودة لنفس الفرع", async () => {
    const original = await workbookFile(1);
    let release: ((buffer: ArrayBuffer) => void) | undefined;
    const bytes = await original.arrayBuffer();
    const delayed = { name: "delayed.xlsx", arrayBuffer: vi.fn(() => new Promise<ArrayBuffer>(resolve => { release = resolve; })) } as unknown as File;
    const view = render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(delayed);
    await vi.waitFor(() => expect(release).toBeDefined());
    view.rerender(<BulkSubscriberImport siteId={8} userId={17} onSaved={state.onSaved} />);
    view.rerender(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    await act(async () => { release?.(bytes); });
    expect(screen.queryByRole("button", { name: /حفظ .* مشتركاً سليماً/ })).toBeNull();
    expect(state.mutate).not.toHaveBeenCalled();
  });

  it("لا يعرض نتيجة الحفظ القديم في الفرع الجديد ويحتفظ بمفتاح إعادة المحاولة للفرع الأصلي", async () => {
    const file = await workbookFile(1);
    const view = render(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(file);
    fireEvent.click(await screen.findByRole("button", { name: /حفظ 1 مشتركاً سليماً/ }));
    const first = state.mutate.mock.calls[0][0];
    view.rerender(<BulkSubscriberImport siteId={8} userId={17} onSaved={state.onSaved} />);
    act(() => state.options!.onError({ message: "تعذر تأكيد النتيجة" }, first));
    expect(state.toastError).not.toHaveBeenCalled();
    view.rerender(<BulkSubscriberImport siteId={7} userId={17} onSaved={state.onSaved} />);
    uploadFile(file);
    fireEvent.click(await screen.findByRole("button", { name: /حفظ 1 مشتركاً سليماً/ }));
    expect(state.mutate.mock.calls[1][0]).toEqual(first);
    view.rerender(<BulkSubscriberImport siteId={8} userId={17} onSaved={state.onSaved} />);
    await act(async () => { await state.options!.onSuccess({ created: [], updated: [], failed: [], message: "synthetic" }, first); });
    expect(screen.queryByText(/نتيجة الاستيراد/)).toBeNull();
    expect(state.onSaved).not.toHaveBeenCalled();
  });
});
