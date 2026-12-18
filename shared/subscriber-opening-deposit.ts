// Spreadsheet amounts are decimal strings: no floating point conversion,
// currency decoration, grouping separators, negative amounts or rounding.
export function normalizeSubscriberOpeningDeposit(input?: string): string | null | undefined {
  const value = input?.trim();
  if (!value) return undefined;
  const ascii = value
    .replace(/[٠-٩]/g, digit => String(digit.charCodeAt(0) - 0x660))
    .replace(/[۰-۹]/g, digit => String(digit.charCodeAt(0) - 0x6f0))
    .replace(/٫/g, ".");
  if (!/^\d{1,9}(?:\.\d{1,2})?(?![\s\S])/.test(ascii)) return null;
  const [integerPart, fraction = ""] = ascii.split(".");
  const integer = Number(integerPart);
  const cents = Number(fraction.padEnd(2, "0"));
  if (integer > 100_000_000 || (integer === 100_000_000 && cents !== 0)) return null;
  if (integer === 0 && cents === 0) return undefined;
  return `${integer}.${String(cents).padStart(2, "0")}`;
}

export const openingDepositImportHeader = "مبلغ التأمين (اختياري)";
export const invalidOpeningDepositAmount = "مبلغ التأمين يجب أن يكون صفراً أو موجباً، حتى منزلتين عشريتين.";
