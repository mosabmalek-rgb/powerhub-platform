// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { downloadSubscriberPortalInvoicePdf, type PortalInvoicePdfData } from "./subscriber-portal-pdf";

const mocks = vi.hoisted(() => ({
  raster: vi.fn(), addPage: vi.fn(), addImage: vi.fn(), save: vi.fn(),
}));
vi.mock("html2canvas", () => ({ default: mocks.raster }));
vi.mock("jspdf", () => ({
  jsPDF: class {
    internal = { pageSize: { getWidth: () => 210, getHeight: () => 297 } };
    addPage = mocks.addPage;
    addImage = mocks.addImage;
    save = mocks.save;
  },
}));

const input: PortalInvoicePdfData = {
  portal: { displayName: "مولد تجريبي", primaryColor: "#0D1117", accentColor: "#F5B800" },
  subscriber: { fullName: "مشترك تجريبي", subscriberNo: "S-1", phone: "000", address: null },
  invoice: {
    invoiceNo: "INV-1", billingPeriod: "2026-12", issueDate: "2026-12-01", dueDate: "2026-12-15",
    previousReading: 10, currentReading: 20, consumptionKwh: 10, pricePerKwh: 2, fixedFee: 0,
    taxAmount: 0, discountAmount: 0, totalAmount: 20, paidAmount: 5, balanceDue: 15, status: "partially_paid",
  },
  lines: Array.from({ length: 80 }, (_, i) => ({
    description: `البند التجريبي ${i + 1}`, quantity: 1, unitPrice: 0.25, amount: 0.25,
  })),
};
const drawImage = vi.fn();

function rasterWithHeight(height: number) {
  const canvas = document.createElement("canvas");
  canvas.width = 1588; canvas.height = height;
  mocks.raster.mockImplementation(async (root: HTMLElement) => {
    expect(root.textContent).toContain("البند التجريبي 80");
    expect(root.textContent).toContain("المتبقي للسداد");
    return canvas;
  });
  return canvas;
}

beforeEach(() => {
  vi.clearAllMocks();
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockImplementation(
    (() => ({ drawImage })) as unknown as typeof HTMLCanvasElement.prototype.getContext,
  );
  vi.spyOn(HTMLCanvasElement.prototype, "toDataURL").mockImplementation(function (this: HTMLCanvasElement) {
    return `data:image/png;synthetic,${this.width}x${this.height}`;
  });
});
afterEach(() => {
  vi.restoreAllMocks();
  document.body.replaceChildren();
});

describe("subscriber portal invoice PDF download", () => {
  it("retains the original single-page export when the invoice fits", async () => {
    rasterWithHeight(1500);
    await downloadSubscriberPortalInvoicePdf(input);
    expect(mocks.addPage).not.toHaveBeenCalled();
    expect(drawImage).not.toHaveBeenCalled();
    expect(mocks.addImage).toHaveBeenCalledTimes(1);
    expect(mocks.addImage.mock.calls[0][5]).toBeCloseTo(1500 * 210 / 1588);
    expect(mocks.save).toHaveBeenCalledTimes(1);
    expect(document.querySelector('section[aria-hidden="true"]')).toBeNull();
  });

  it("exports every raster row exactly once, including the final balance, across A4 pages", async () => {
    const canvas = rasterWithHeight(6000);
    await downloadSubscriberPortalInvoicePdf(input);
    const cap = Math.floor(297 * 1588 / 210);
    const heights = [cap, cap, 6000 - 2 * cap];
    expect(mocks.addPage).toHaveBeenCalledTimes(2);
    expect(mocks.addImage).toHaveBeenCalledTimes(3);
    expect(drawImage.mock.calls).toEqual([
      [canvas, 0, 0, 1588, heights[0], 0, 0, 1588, heights[0]],
      [canvas, 0, cap, 1588, heights[1], 0, 0, 1588, heights[1]],
      [canvas, 0, 2 * cap, 1588, heights[2], 0, 0, 1588, heights[2]],
    ]);
    for (const [index, call] of mocks.addImage.mock.calls.entries()) {
      expect(call[4]).toBe(210);
      expect(call[5]).toBeCloseTo(heights[index] * 210 / 1588);
      expect(call[5]).toBeLessThanOrEqual(297);
    }
    expect(mocks.save).toHaveBeenCalledTimes(1);
    expect(document.querySelector('section[aria-hidden="true"]')).toBeNull();
  });

  it("does not save an incomplete or blank invoice when rasterization fails", async () => {
    rasterWithHeight(0);
    await expect(downloadSubscriberPortalInvoicePdf(input)).rejects.toThrow("تعذر تجهيز صفحات الفاتورة.");
    expect(mocks.save).not.toHaveBeenCalled();
    expect(document.querySelector('section[aria-hidden="true"]')).toBeNull();
  });
});
