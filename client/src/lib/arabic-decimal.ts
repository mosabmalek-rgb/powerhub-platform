// Canonicalize the Arabic keyboard's decimal notation, not grouping or signs.
export const normalizeArabicDecimal=(value:string)=>value.trim()
 .replace(/[٠-٩۰-۹]/g,digit=>String(digit.charCodeAt(0)-(digit.charCodeAt(0)>=0x06f0?0x06f0:0x0660)))
 .replace(/٫/g,".");
