export const supplierCorrectionReplayBusyNotice =
  "سجل الدفعة أو الحساب قيد الاستخدام. لم يُنشأ قيد جديد بهذه المحاولة. حدّث الحالة قبل إعادة المحاولة.";

export function isSupplierCorrectionReplayBusy(error: {code?: string; message?: string} | null | undefined) {
  return error?.code === "40001" && error.message === "B416_POSTED_REPLAY_SOURCE_BUSY";
}
