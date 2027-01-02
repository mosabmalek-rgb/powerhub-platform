import { normalizeArabicDecimal } from "@/lib/arabic-decimal";
import { useLayoutEffect, useRef, useState } from "react";
import type { FormEvent } from "react";
import { toast } from "sonner";
import { trpc } from "@/lib/trpc";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Dialog, DialogContent, DialogDescription, DialogHeader, DialogTitle } from "@/components/ui/dialog";

const methods = [["cash","نقداً"],["jawwal_pay","جوال باي"],["palpay","بال باي"],["bank_of_palestine","بنك فلسطين"],["wallet","محفظة"],["bank_transfer","تحويل بنكي"],["card","بطاقة"]] as const;
type Method = typeof methods[number][0];
type Attempt = { siteId: number; subscriberId: number; companyAccountId: number; amount: number; paymentMethod: Method; referenceNo?: string; clientOperationId: string; expectedAuthUserId: string };

export function QuickSecurityDepositDialog({ siteId, authUserId, scopeActive, onClose, online }: { siteId: number; authUserId: string; scopeActive: boolean; onClose: () => void; online: boolean }) {
  const [search, setSearch] = useState("");
  const [query, setQuery] = useState("");
  const [page, setPage] = useState(1);
  const [subscriber, setSubscriber] = useState("");
  const [account, setAccount] = useState("");
  const [method, setMethod] = useState<Method>("cash");
  const [amount, setAmount] = useState("");
  const [reference, setReference] = useState("");
  const [attempt, setAttempt] = useState<Attempt | null>(null);
  // React's pending state can lag two submit events in the same render.
  // Keep the financial operation and dispatch guard synchronous.
  const attemptRef = useRef<Attempt | null>(null);
  const sending = useRef(false);
  const outcomeUnconfirmed = useRef(false);
  const [error, setError] = useState("");
  const ready = online && scopeActive;
  const activeScopeRef = useRef(scopeActive);
  useLayoutEffect(() => { activeScopeRef.current = scopeActive; }, [scopeActive]);
  const utils = trpc.useUtils();
  const accounts = trpc.powerhub.quickSecurityDeposits.accounts.useQuery({ siteId }, { enabled: ready });
  const subscribers = trpc.powerhub.subscribers.directoryPage.useQuery({ siteId, search: query || undefined, page }, { enabled: ready });
  const mutation = trpc.powerhub.quickSecurityDeposits.receive.useMutation({
    retry: false,
    onSuccess: data => {
      if (activeScopeRef.current) toast.success("تم تسجيل التأمين. رقم الإيصال: " + data.paymentNo);
      void Promise.all([utils.powerhub.payments.invalidate(), utils.powerhub.subscribers.invalidate(), utils.powerhub.companyAccounts.invalidate()]);
      onClose();
    },
    onError: err => {
      setError(err.message);
      const rejected = ["BAD_REQUEST","NOT_FOUND","FORBIDDEN"].includes(err.data?.code ?? "");
      if (rejected && !outcomeUnconfirmed.current) {
        attemptRef.current = null;
        setAttempt(null);
      } else {
        // A later denial cannot establish that an earlier timed-out request
        // did not commit. Never replace that operation ID with a fresh one.
        outcomeUnconfirmed.current = true;
        if (rejected) setError(err.message + " لم تتأكد نتيجة المحاولة الأولى. بعد معالجة السبب، أعد محاولة نفس العملية حتى لا يُسجّل التأمين مرتين.");
      }
      sending.current = false;
    },
  });
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (!ready || mutation.isPending || sending.current) return;
    const previous = attemptRef.current;
    if (previous) {
      if (previous.siteId !== siteId || previous.expectedAuthUserId !== authUserId) return;
      sending.current = true;
      setError("");
      mutation.mutate(previous);
      return;
    }
    const selected = accounts.data?.find(row => row.id === Number(account));
    const amountText = normalizeArabicDecimal(amount);
    const amountValue = Number(amountText);
    if (accounts.isError || subscribers.isError || !selected ||
        !subscribers.data?.items.some(row => row.id === Number(subscriber)) ||
        selected.cash !== (method === "cash") || !/^\d{1,9}(?:\.\d{1,2})?$/.test(amountText) ||
        amountValue <= 0 || amountValue > 100000000) {
      setError("اختر المشترك والحساب وطريقة القبض المطابقة وأدخل مبلغاً صحيحاً."); return;
    }
    const next = { siteId, subscriberId: Number(subscriber), companyAccountId: Number(account),
      amount: amountValue, paymentMethod: method, referenceNo: reference.trim() || undefined, clientOperationId: crypto.randomUUID(), expectedAuthUserId: authUserId };
    attemptRef.current = next;
    sending.current = true;
    setAttempt(next); setError(""); mutation.mutate(next);
  };
  const selectionStyle = "block w-full rounded-md border bg-background p-2 text-sm";
  return <Dialog open onOpenChange={open => { if (!open && !attemptRef.current && !sending.current && !mutation.isPending) onClose(); }}>
    <DialogContent dir="rtl">
      <DialogHeader><DialogTitle>تسجيل تأمين لمشترك</DialogTitle>
        <DialogDescription>هذه العملية تسجل تأميناً مقبوضاً فعلياً في الحساب المحدد، لا سداد فاتورة.</DialogDescription></DialogHeader>
      {!scopeActive ? <p role="status">
        {attempt ? "عُد إلى الحساب والفرع اللذين بدأت منهما لتأكيد المحاولة نفسها." : "تغيّر الحساب أو الفرع. أغلق النموذج وافتحه من جديد."}
      </p> : <form className="space-y-3" onSubmit={submit}>
        <fieldset className="space-y-3" disabled={Boolean(attempt) || mutation.isPending}>
          <div className="flex gap-2"><Input aria-label="البحث عن المشترك" value={search} maxLength={160} onChange={e => setSearch(e.target.value)} />
            <Button type="button" variant="outline" disabled={!online} onClick={() => { setSubscriber(""); setQuery(search.trim()); setPage(1); }}>بحث</Button></div>
          <label className="block">المشترك<select aria-label="المشترك" className={selectionStyle} value={subscriber} onChange={e => setSubscriber(e.target.value)}>
            <option value="">اختر مشتركاً</option>{subscribers.data?.items.map(row => <option key={row.id} value={row.id}>{row.fullName} · {row.subscriberNo}</option>)}
          </select></label>
          {(subscribers.data?.totalPages ?? 1) > 1 && <div className="flex gap-2">
            <Button type="button" variant="outline" disabled={page === 1} onClick={() => { setSubscriber(""); setPage(page - 1); }}>السابق</Button>
            <Button type="button" variant="outline" disabled={page >= (subscribers.data?.totalPages ?? 1)} onClick={() => { setSubscriber(""); setPage(page + 1); }}>التالي</Button>
          </div>}
          <label className="block">الحساب المستقبِل<select aria-label="الحساب المستقبِل" className={selectionStyle} value={account} onChange={e => {
            setAccount(e.target.value);
            const selected = accounts.data?.find(row => row.id === Number(e.target.value));
            if (selected) setMethod(selected.cash ? "cash" : "bank_transfer");
          }}>
            <option value="">اختر حساباً</option>{accounts.data?.map(row => <option key={row.id} value={row.id}>{row.name}</option>)}
          </select></label>
          <label className="block">طريقة القبض<select aria-label="طريقة القبض" className={selectionStyle} value={method} onChange={e => setMethod(e.target.value as Method)}>
            {methods.filter(([value]) => (value === "cash") === (accounts.data?.find(row => row.id === Number(account))?.cash ?? true)).map(([value,label]) => <option key={value} value={value}>{label}</option>)}
          </select></label>
          <label className="block">مبلغ التأمين<Input aria-label="مبلغ التأمين" inputMode="decimal" value={amount} maxLength={12} onChange={e => setAmount(e.target.value)} /></label>
          <label className="block">مرجع القبض (اختياري)<Input aria-label="مرجع القبض" value={reference} maxLength={120} onChange={e => setReference(e.target.value)} /></label>
        </fieldset>
        {!online && <p role="status">يلزم الاتصال بالخادم لتسجيل التأمين.</p>}
        {(accounts.isError || subscribers.isError) && !attempt && <p role="alert">تعذر تحميل المشتركين أو الحسابات لهذا الفرع.</p>}
        {error && <p role="alert" className="text-rose-400">{error}</p>}
        <Button type="submit" disabled={!online || mutation.isPending || (!attempt && (!subscriber || !account || !amount))}>
          {mutation.isPending ? "جارٍ التسجيل…" : attempt ? "إعادة محاولة نفس العملية" : "حفظ التأمين"}
        </Button>
      </form>}
    </DialogContent>
  </Dialog>;
}
