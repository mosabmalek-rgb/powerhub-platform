import { describe, expect, it } from "vitest";
import { prepareSubscriberImport } from "./subscriber-import";

describe("تحضير استيراد المشتركين", () => {
  it("يقبل الصيغ العربية لنوع الاشتراك ويحدد الصفوف السليمة", () => {
    const [row] = prepareSubscriberImport([{ fullName: "أحمد العلي", phone: "+970599000001", address: "غزة", subscriptionType: "سكني" }]);
    expect(row).toMatchObject({ status: "ready", normalizedSubscriptionType: "residential", rowNumber: 2 });
  });

  it("يوحّد أرقام 059 و59 و056 و56 في معاينة الرفع الجماعي قبل الحفظ", () => {
    const rows = prepareSubscriberImport([
      { fullName: "أحمد 059", phone: "0599000001", whatsappNumber: "599000002", address: "", subscriptionType: "سكني" },
      { fullName: "محمد 59", phone: "599000003", address: "", subscriptionType: "تجاري" },
      { fullName: "خالد 056", phone: "0569000004", address: "", subscriptionType: "مؤسسات" },
      { fullName: "سليم 56", phone: "569000005", address: "", subscriptionType: "مساجد" },
    ]);
    expect(rows.every((row) => row.status === "ready")).toBe(true);
    expect(rows.map((row) => row.phone)).toEqual([
      "+970599000001",
      "+970599000003",
      "+970569000004",
      "+970569000005",
    ]);
    expect(rows[0].whatsappNumber).toBe("+970599000002");
  });

  it("يكشف التكرار بعد توحيد 059 و59 إلى الصيغة الدولية نفسها", () => {
    const rows = prepareSubscriberImport([
      { fullName: "مشترك أول", phone: "0599000010", address: "", subscriptionType: "سكني" },
      { fullName: "مشترك ثان", phone: "599000010", address: "", subscriptionType: "تجاري" },
    ]);
    expect(rows.every((row) => row.status === "error")).toBe(true);
    expect(rows[0].phone).toBe("+970599000010");
    expect(rows[1].phone).toBe("+970599000010");
    expect(rows[0].errors.join(" ")).toContain("مكرر");
    expect(rows[1].errors.join(" ")).toContain("مكرر");
  });

  it("يقبل نوعي المؤسسات والمساجد وأسماءهما العربية في الاستيراد الجماعي", () => {
    const rows = prepareSubscriberImport([
      { fullName: "مؤسسة الاختبار", phone: "+970599000011", address: "", subscriptionType: "مؤسسات" },
      { fullName: "مسجد الاختبار", phone: "+970599000012", address: "", subscriptionType: "مساجد" },
      { fullName: "Institution legacy", phone: "+970599000013", address: "", subscriptionType: "institution" },
      { fullName: "Mosque legacy", phone: "+970599000014", address: "", subscriptionType: "mosque" },
    ]);
    expect(rows.map((row) => row.normalizedSubscriptionType)).toEqual(["institution", "mosque", "institution", "mosque"]);
    expect(rows.every((row) => row.status === "ready")).toBe(true);
  });

  it("يكشف الرقم المكرر والبيانات غير المكتملة قبل الحفظ", () => {
    const rows = prepareSubscriberImport([
      { fullName: "أ", phone: "+970599000001", address: "", subscriptionType: "" },
      { fullName: "محمد علي", phone: "+970599000001", address: "", subscriptionType: "تجاري" },
    ]);
    expect(rows.every((row) => row.status === "error")).toBe(true);
    expect(rows[0].errors.join(" ")).toContain("مكرر");
  });

  it("يقبل الرقم المرجعي الاختياري ويمنع تكراره أو إدخال صيغة غير آمنة", () => {
    const rows = prepareSubscriberImport([
      { subscriberNo: "sub-north-001", fullName: "أحمد العلي", phone: "+970599000001", address: "", subscriptionType: "سكني" },
      { subscriberNo: "SUB-NORTH-001", fullName: "محمد علي", phone: "+970599000002", address: "", subscriptionType: "تجاري" },
      { subscriberNo: "مرجع غير صالح", fullName: "خالد سالم", phone: "+970599000003", address: "", subscriptionType: "سكني" },
    ]);
    expect(rows[0]).toMatchObject({ subscriberNo: "SUB-NORTH-001", status: "error" });
    expect(rows[1].errors.join(" ")).toContain("الرقم المرجعي مكرر");
    expect(rows[2].errors.join(" ")).toContain("الرقم المرجعي يجب");
  });
  it("يحافظ على قراءات مختلفة لكل صف ويرفض السالب وغير الرقمي ويترك الفارغ اختيارياً", () => {
    const rows = prepareSubscriberImport([
      { fullName: "أحمد العلي", phone: "+970599000001", address: "", subscriptionType: "سكني", openingReading: "12" },
      { fullName: "محمد سالم", phone: "+970599000002", address: "", subscriptionType: "سكني", openingReading: "12.5" },
      { fullName: "خالد ناصر", phone: "+970599000003", address: "", subscriptionType: "تجاري", openingReading: "12.52" },
      { fullName: "سليم حسن", phone: "+970599000004", address: "", subscriptionType: "سكني", openingReading: "-1" },
      { fullName: "فادي عمر", phone: "+970599000005", address: "", subscriptionType: "تجاري", openingReading: "abc" },
      { fullName: "رامي صالح", phone: "+970599000006", address: "", subscriptionType: "سكني", openingReading: "" },
    ]);
    expect(rows.slice(0, 3).map((row) => row.openingReading)).toEqual(["12", "12.5", "12.52"]);
    expect(rows.slice(0, 3).every((row) => row.status === "ready")).toBe(true);
    expect(rows[3].status).toBe("error");
    expect(rows[4].status).toBe("error");
    expect(rows[5]).toMatchObject({ status: "ready", openingReading: "" });
  });

  it("يقبل القراءة الافتتاحية الصحيحة حتى منزلتين عشريتين ويرفض أكثر من منزلتين", () => {
    const make = (openingReading: string) => prepareSubscriberImport([{ fullName: "أحمد العلي", phone: "+970599000001", address: "", subscriptionType: "سكني", openingReading }])[0];
    expect(make("12")).toMatchObject({ status: "ready", openingReading: "12" });
    expect(make("12.5")).toMatchObject({ status: "ready", openingReading: "12.5" });
    expect(make("12.52")).toMatchObject({ status: "ready", openingReading: "12.52" });
    expect(make("12.523").errors.join(" ")).toContain("منزلتين عشريتين");
  });
});

it("validates optional non-financial imported deposit statistics",()=>{
 const base={fullName:"CB-A import",phone:"+970599000099",address:"",subscriptionType:"سكني"};
 for(const value of ["0","125.50","12.5",""])expect(prepareSubscriberImport([{...base,importedDepositStatistic:value}])[0].status).toBe("ready");
 for(const value of ["-1","1.234","1e5","NaN","1000000000000"])expect(prepareSubscriberImport([{...base,importedDepositStatistic:value}])[0].status).toBe("error");
});

it("normalizes Arabic and Persian decimal notation without accepting grouping or excessive precision", () => {
  const base = { fullName: "مشترك تجريبي", phone: "+970599000099", address: "", subscriptionType: "سكني" };
  expect(prepareSubscriberImport([{ ...base, openingReading: "۱۲٫۳۴", importedDepositStatistic: "١٢٥٫٥" }])[0])
    .toMatchObject({ status: "ready", openingReading: "12.34", importedDepositStatistic: "125.5" });
  for (const value of ["١٬٠٠٠", "-١", "١٢٫٣٤٥", "١e٢"]) {
    expect(prepareSubscriberImport([{ ...base, openingReading: value }])[0].status).toBe("error");
    expect(prepareSubscriberImport([{ ...base, importedDepositStatistic: value }])[0].status).toBe("error");
  }
});
