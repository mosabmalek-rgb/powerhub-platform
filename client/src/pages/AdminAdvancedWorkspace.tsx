import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { Input } from "@/components/ui/input";
import { trpc } from "@/lib/trpc";
import { can, powerCapabilityLabels, powerRoleLabels, type PowerCapability, type PowerRole } from "@shared/powerhub-rbac";
import { AlertTriangle, BarChart3, Building2, CircleDollarSign, Database, Radio, Search, ShieldAlert, Ticket, UsersRound, WalletCards, Wrench } from "lucide-react";
import { FormEvent, useEffect, useRef, useState } from "react";
import { Bar, BarChart, CartesianGrid, Cell, Line, LineChart, Pie, PieChart, ResponsiveContainer, Tooltip, XAxis, YAxis } from "recharts";
import { toast } from "sonner";

const inputClass = "h-10 w-full rounded-xl border border-white/10 bg-white/[.025] px-3 text-sm text-white outline-none placeholder:text-slate-600 focus:border-[#F5B800]/70";
const format = (value: unknown) => new Intl.NumberFormat("ar").format(Number(value ?? 0));
const date = (value: Date | string | null | undefined) => value ? new Date(value).toLocaleDateString("ar-IQ", { year: "numeric", month: "short", day: "numeric" }) : "—";
const complaintStatus: Record<string, string> = { open: "مفتوحة", assigned: "مُسندة", in_progress: "قيد المعالجة", resolved: "محلولة", closed: "مغلقة" };

function Metric({ label, value, suffix = "", icon: Icon, tone = "gold" }: { label: string; value: unknown; suffix?: string; icon: typeof Building2; tone?: "gold" | "green" | "red" }) {
  const color = tone === "green" ? "text-emerald-400" : tone === "red" ? "text-rose-400" : "text-[#F5B800]";
  return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><Icon className={`h-5 w-5 ${color}`} /><p className="mt-5 text-sm text-slate-400">{label}</p><p className="mt-2 text-3xl font-extrabold text-white">{typeof value === "number" || (typeof value === "string" && value.trim() !== "" && Number.isFinite(Number(value))) ? format(value) : String(value ?? "—")}{suffix}</p></CardContent></Card>;
}

const DASHBOARD_REFRESH_MS = 30_000;

function AdminActivityMetricsPanel() {
  const toGazaDate = (value: Date) => {
    const parts = new Intl.DateTimeFormat("en-GB", {
      timeZone: "Asia/Gaza",
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
    }).formatToParts(value);
    const part = (type: "year" | "month" | "day") => parts.find((item) => item.type === type)?.value ?? "";
    return `${part("year")}-${part("month")}-${part("day")}`;
  };
  const shiftDate = (dateValue: string, days: number) => {
    const [year, month, day] = dateValue.split("-").map(Number);
    const shifted = new Date(Date.UTC(year, month - 1, day + days));
    return `${shifted.getUTCFullYear()}-${String(shifted.getUTCMonth() + 1).padStart(2, "0")}-${String(shifted.getUTCDate()).padStart(2, "0")}`;
  };
  const todayDate = toGazaDate(new Date());
  const defaultFromDate = shiftDate(todayDate, -29);
  const [periodMode, setPeriodMode] = useState<"7d" | "30d" | "90d" | "all" | "custom">("30d");
  const [customFromDate, setCustomFromDate] = useState(defaultFromDate);
  const [customToDate, setCustomToDate] = useState(todayDate);
  const [appliedPeriod, setAppliedPeriod] = useState<{ fromDate: string | null; toDate: string | null }>({ fromDate: defaultFromDate, toDate: todayDate });
  const [dateError, setDateError] = useState("");
  const metrics = trpc.admin.activityMetrics.useQuery(appliedPeriod, {
    refetchInterval: DASHBOARD_REFRESH_MS,
    refetchIntervalInBackground: false,
    staleTime: 10_000,
  });
  const data = metrics.data as any;
  const payment = data?.paymentDocumentation;
  const search = data?.search;
  const ownerMetrics = trpc.admin.ownerActivityMetrics.useQuery(appliedPeriod, { refetchInterval: DASHBOARD_REFRESH_MS, refetchIntervalInBackground: false, staleTime: 10_000 });
  const ownerRows = ownerMetrics.data?.owners ?? [];
  const dateLabel = (value: string | null | undefined) => value
    ? new Date(value).toLocaleDateString("ar-PS", { timeZone: "Asia/Gaza" })
    : "لا توجد بيانات ضمن الفترة";
  const percentLabel = (value: number | null | undefined) => value === null || value === undefined
    ? "لا توجد بيانات كافية"
    : `${format(value)}٪`;
  const applyPreset = (mode: "7d" | "30d" | "90d" | "all") => {
    setPeriodMode(mode);
    setDateError("");
    if (mode === "all") {
      setAppliedPeriod({ fromDate: null, toDate: null });
      return;
    }
    const days = mode === "7d" ? 7 : mode === "30d" ? 30 : 90;
    setAppliedPeriod({ fromDate: shiftDate(todayDate, -(days - 1)), toDate: todayDate });
  };
  const applyCustomPeriod = () => {
    if (!customFromDate || !customToDate) {
      setDateError("حدد تاريخ البداية والنهاية.");
      return;
    }
    if (customToDate < customFromDate) {
      setDateError("تاريخ النهاية يجب ألا يسبق تاريخ البداية.");
      return;
    }
    const from = Date.parse(`${customFromDate}T00:00:00.000Z`);
    const to = Date.parse(`${customToDate}T00:00:00.000Z`);
    if (!Number.isFinite(from) || !Number.isFinite(to) || to - from > 3650 * 86_400_000) {
      setDateError("النطاق الزمني يجب أن يكون صحيحًا وألا يتجاوز عشر سنوات.");
      return;
    }
    setDateError("");
    setPeriodMode("custom");
    setAppliedPeriod({ fromDate: customFromDate, toDate: customToDate });
  };
  const activePeriodLabel = appliedPeriod.fromDate && appliedPeriod.toDate
    ? `من ${appliedPeriod.fromDate} إلى ${appliedPeriod.toDate}`
    : "كل الفترات";

  if (metrics.isLoading) return <Card className="border-white/8 bg-[#111823]"><CardContent className="p-5 text-sm text-slate-400">جارٍ تحميل إحصاءات البحث وتوثيق الدفع…</CardContent></Card>;
  if (metrics.isError) return <Card role="alert" className="border-rose-400/25 bg-rose-400/[.04]"><CardContent className="p-5"><h3 className="font-bold text-rose-200">تعذر تحميل إحصاءات البحث وتوثيق الدفع</h3><p className="mt-2 text-sm text-slate-400">{metrics.error.message}</p><Button type="button" variant="outline" size="sm" className="mt-3 border-white/10 text-slate-200" onClick={() => void metrics.refetch()}>إعادة المحاولة</Button></CardContent></Card>;

  return <section className="space-y-4">
    <div className="flex flex-wrap items-end justify-between gap-2">
      <div><h2 className="text-lg font-extrabold text-white">إحصاءات البحث وتوثيق الدفع</h2><p className="mt-1 text-xs text-slate-500">بيانات تشغيلية مجمعة، دون حفظ عبارات البحث أو بيانات المشتركين في سجل الإحصاءات.</p></div>
      <Button type="button" variant="outline" size="sm" onClick={() => void metrics.refetch()} disabled={metrics.isFetching} className="border-white/10 text-slate-200">{metrics.isFetching ? "جارٍ التحديث…" : "تحديث الإحصاءات"}</Button>
    </div>
    <Card className="border-white/8 bg-[#111823]"><CardContent className="space-y-3 p-4">
      <div className="flex flex-wrap items-center justify-between gap-2"><div><h3 className="font-bold text-white">الفترة الزمنية للإحصاءات</h3><p className="mt-1 text-xs text-slate-500">يُطبّق النطاق نفسه على إحصاءات البحث وطلبات توثيق الدفع.</p></div><Badge className="bg-[#F5B800]/10 text-[#F5B800]">{activePeriodLabel}</Badge></div>
      <div className="flex flex-wrap gap-2">
        <Button type="button" size="sm" variant={periodMode === "7d" ? "default" : "outline"} onClick={() => applyPreset("7d")}>آخر 7 أيام</Button>
        <Button type="button" size="sm" variant={periodMode === "30d" ? "default" : "outline"} onClick={() => applyPreset("30d")}>آخر 30 يومًا</Button>
        <Button type="button" size="sm" variant={periodMode === "90d" ? "default" : "outline"} onClick={() => applyPreset("90d")}>آخر 90 يومًا</Button>
        <Button type="button" size="sm" variant={periodMode === "all" ? "default" : "outline"} onClick={() => applyPreset("all")}>كل الفترات</Button>
        <Button type="button" size="sm" variant={periodMode === "custom" ? "default" : "outline"} onClick={() => { setCustomFromDate(appliedPeriod.fromDate ?? defaultFromDate); setCustomToDate(appliedPeriod.toDate ?? todayDate); setPeriodMode("custom"); }}>فترة مخصصة</Button>
      </div>
      {periodMode === "custom" && <div className="grid gap-3 sm:grid-cols-[1fr_1fr_auto] sm:items-end">
        <label className="space-y-1 text-xs text-slate-400">من تاريخ<Input type="date" value={customFromDate} max={customToDate || undefined} onChange={(event) => setCustomFromDate(event.target.value)} className={inputClass} /></label>
        <label className="space-y-1 text-xs text-slate-400">إلى تاريخ<Input type="date" value={customToDate} min={customFromDate || undefined} onChange={(event) => setCustomToDate(event.target.value)} className={inputClass} /></label>
        <Button type="button" onClick={applyCustomPeriod} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">تطبيق الفترة</Button>
      </div>}
      {dateError && <p role="alert" className="text-xs text-rose-300">{dateError}</p>}
    </CardContent></Card>
    <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-4">
      <Metric label="طلبات توثيق الدفع ضمن الفترة" value={payment?.totalRequests} icon={WalletCards} />
      <Metric label="طلبات قيد التحقق" value={payment?.pendingRequests} icon={AlertTriangle} tone={payment?.pendingRequests ? "red" : "green"} />
      <Metric label="طلبات معتمدة" value={payment?.approvedRequests} icon={CircleDollarSign} tone="green" />
      <Metric label="طلبات مرفوضة" value={payment?.rejectedRequests} icon={AlertTriangle} tone={payment?.rejectedRequests ? "red" : "green"} />
      <Metric label="المبالغ المعتمدة ضمن الفترة" value={payment ? format(payment.approvedAmountInPeriod) : undefined} suffix="" icon={WalletCards} tone="green" />
      <Metric label="نسبة الاعتماد من الطلبات المحسومة" value={payment ? percentLabel(payment.approvalRatePercent) : undefined} icon={BarChart3} />
      <Metric label="عمليات البحث ضمن الفترة" value={search?.searchesInPeriod} icon={Search} />
      <Metric label="عمليات البحث دون نتائج" value={search?.noResultSearchesInPeriod} icon={Search} />
    </div>
    <div className="grid gap-4 xl:grid-cols-2">
      <Card className="border-white/8 bg-[#111823]"><CardContent className="p-5">
        <h3 className="font-bold text-white">تفاصيل توثيق الدفع</h3>
        <div className="mt-4 grid grid-cols-2 gap-3 text-sm">
          <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">طلبات محسومة</p><p className="mt-1 text-xl font-bold text-white">{format(payment?.decidedRequests)}</p></div>
          <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">آخر طلب ضمن الفترة</p><p className="mt-1 text-sm font-bold text-white">{payment?.latestSubmittedAt ? new Date(payment.latestSubmittedAt).toLocaleString("ar-PS", { timeZone: "Asia/Gaza" }) : "—"}</p></div>
        </div>
        <p className="mt-3 text-xs leading-5 text-slate-500">تعتمد حالات الطلبات والمبالغ على تاريخ تقديم الطلب ضمن الفترة المختارة؛ المبالغ المعتمدة تخص الطلبات المعتمدة من هذه المجموعة فقط.</p>
      </CardContent></Card>
      <Card className="border-white/8 bg-[#111823]"><CardContent className="p-5">
        <h3 className="font-bold text-white">تفاصيل البحث المركزي</h3>
        <div className="mt-4 grid grid-cols-2 gap-3 text-sm">
          <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">معدل البحث دون نتائج</p><p className="mt-1 text-xl font-bold text-white">{percentLabel(search?.noResultRatePercentInPeriod)}</p></div>
          <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">آخر عملية بحث</p><p className="mt-1 text-sm font-bold text-white">{search?.lastSearchAt ? new Date(search.lastSearchAt).toLocaleString("ar-PS", { timeZone: "Asia/Gaza" }) : "—"}</p></div>
        </div>
        <div className="mt-4 space-y-2 text-xs text-slate-400">
          <div className="flex justify-between gap-3"><span>أول يوم قياس ضمن الفترة</span><strong className="text-white">{dateLabel(search?.trackingStartedAt)}</strong></div>
          <div className="flex justify-between gap-3"><span>نتائج المولدات</span><strong className="text-white">{format(search?.generatorResultHitsInPeriod)}</strong></div>
          <div className="flex justify-between gap-3"><span>نتائج المشتركين</span><strong className="text-white">{format(search?.subscriberResultHitsInPeriod)}</strong></div>
          <div className="flex justify-between gap-3"><span>نتائج أصحاب المولدات</span><strong className="text-white">{format(search?.ownerResultHitsInPeriod)}</strong></div>
        </div>
        <p className="mt-3 text-xs leading-5 text-slate-500">أعداد النتائج والفئات تخص عمليات البحث الواقعة ضمن الفترة المحددة، دون عبارة البحث أو تفاصيل النتائج.</p>
      </CardContent></Card>
    </div>
    <Card className="border-white/8 bg-[#111823]">
      <CardContent className="p-5">
        <div className="flex flex-wrap items-start justify-between gap-3">
          <div><h3 className="font-bold text-white">تفاصيل النشاط حسب صاحب المولد والاشتراك</h3><p className="mt-1 text-xs leading-6 text-slate-500">يشمل كل مساحة مالك، حتى التي لا تملك نشاطًا. البحث المقاس هو بحث دليل المشتركين في الصفحة الأولى فقط؛ إعادة الجلب قد تُحتسب مرة أخرى. لا تُحفظ عبارة البحث أو بيانات المشترك.</p></div>
          <Badge className="bg-white/5 text-slate-300">{ownerMetrics.isLoading ? "جارٍ التحميل…" : `${format(ownerMetrics.data?.ownerCount ?? 0)} مساحة`}</Badge>
        </div>
        {ownerMetrics.isError ? <div role="alert" className="mt-4 rounded-xl border border-rose-400/20 p-3 text-sm text-rose-200">تعذر تحميل إحصاءات المالكين. <Button type="button" variant="outline" size="sm" className="mr-2 border-white/10" onClick={() => void ownerMetrics.refetch()}>إعادة المحاولة</Button></div> : null}
        {ownerMetrics.data?.ownerBreakdownTruncated ? <p className="mt-3 text-xs text-amber-200">يعرض التقرير أول 500 مساحة مرتبة حسب حجم النشاط؛ إجمالي المساحات: {format(ownerMetrics.data.ownerCount)}.</p> : null}
        <div className="mt-4 overflow-x-auto"><table className="w-full min-w-[1120px] text-right text-xs">
          <thead><tr className="border-b border-white/10 text-slate-400"><th className="p-3">صاحب المولد / المساحة</th><th className="p-3">الباقة / الاشتراك</th><th className="p-3">طلبات التوثيق</th><th className="p-3">معلقة</th><th className="p-3">معتمدة</th><th className="p-3">مرفوضة</th><th className="p-3">المبالغ المعتمدة</th><th className="p-3">بحث المشتركين</th><th className="p-3">دون نتائج</th><th className="p-3">معدل دون نتائج</th><th className="p-3">آخر بحث</th></tr></thead>
          <tbody>
            {ownerRows.map((owner) => <tr key={owner.tenantId} className="border-b border-white/5 last:border-0">
              <td className="p-3"><strong className="block text-white">{owner.ownerName}</strong><span className="mt-1 block text-slate-400">{owner.companyName ?? owner.tenantName}</span><span className="mt-1 block text-[10px] text-slate-600">{owner.tenantName} · #{owner.tenantId}</span></td>
              <td className="p-3 text-slate-300"><strong className="block">{owner.packageCode ?? "—"}</strong><span className="mt-1 block text-slate-500">{owner.subscriptionStatus ?? "لا يوجد اشتراك"}</span></td>
              <td className="p-3 text-white">{format(owner.payment.totalRequests)}</td><td className="p-3 text-amber-200">{format(owner.payment.pendingRequests)}</td><td className="p-3 text-emerald-300">{format(owner.payment.approvedRequests)}</td><td className="p-3 text-rose-300">{format(owner.payment.rejectedRequests)}</td><td className="p-3 text-emerald-200">{format(owner.payment.approvedAmountInPeriod)}</td><td className="p-3 text-white">{format(owner.search.searchesInPeriod)}</td><td className="p-3 text-slate-300">{format(owner.search.noResultSearchesInPeriod)}</td><td className="p-3 text-slate-300">{percentLabel(owner.search.noResultRatePercentInPeriod)}</td><td className="p-3 text-slate-400">{owner.search.lastSearchAt ? new Date(owner.search.lastSearchAt).toLocaleString("ar-PS", { timeZone: "Asia/Gaza" }) : "—"}</td>
            </tr>)}
            {!ownerMetrics.isLoading && !ownerMetrics.isError && ownerRows.length === 0 ? <tr><td colSpan={11} className="p-8 text-center text-slate-500">لا توجد مساحات لعرضها.</td></tr> : null}
          </tbody>
        </table></div>
      </CardContent>
    </Card>
  </section>;
}

export function AdvancedDashboard() {
  const dashboard = trpc.admin.advancedDashboard.useQuery(undefined, { refetchInterval: DASHBOARD_REFRESH_MS, refetchIntervalInBackground: false, staleTime: 10_000 });
  const [query, setQuery] = useState("");
  const [debouncedQuery, setDebouncedQuery] = useState("");
  useEffect(() => {
    const handle = window.setTimeout(() => setDebouncedQuery(query.trim()), 250);
    return () => window.clearTimeout(handle);
  }, [query]);
  const search = trpc.admin.globalSearch.useQuery({ query: debouncedQuery }, { enabled: debouncedQuery.length >= 2 });
  const data = dashboard.data;
  const collections = (data?.collectionsByGenerator ?? []) as Array<{ generatorName: string; code: string; amount: number }>;
  const top = collections.slice(0, 5);
  const low = [...collections].sort((a, b) => a.amount - b.amount).slice(0, 5);
  const collectionRate = Number(data?.kpis.collectionRate);
  return <section className="space-y-6">
    <Card className="border-[#F5B800]/15 bg-gradient-to-l from-[#111823] to-[#131d2b] shadow-panel"><CardContent className="p-5"><div className="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between"><div><p className="text-sm font-bold text-[#F5B800]">لوحة التحكم الرئيسية</p><h2 className="mt-2 text-2xl font-extrabold text-white">متابعة تشغيل PowerHub من مركز واحد</h2><p className="mt-2 text-sm leading-7 text-slate-400">مؤشرات حية وتحليلات مركزية للمولدات والمشتركين والتحصيل والشكاوى.</p></div><div className="relative w-full lg:max-w-md"><Search className="absolute right-3 top-3 h-4 w-4 text-slate-500" /><Input value={query} onChange={(event) => setQuery(event.target.value)} placeholder="بحث باسم مولد أو رقم اشتراك أو هاتف…" className={inputClass + " pr-9"} /><div className="absolute z-20 mt-2 w-full rounded-xl border border-white/10 bg-[#111823] shadow-xl">{debouncedQuery.length >= 2 && (search.data ?? []).map((result) => <div key={`${result.kind}-${result.id}`} className="border-b border-white/6 px-3 py-2 text-sm last:border-0"><p className="font-bold text-white">{result.label}</p><p className="mt-1 text-xs text-slate-500">{result.reference} · {result.tenantName}</p></div>)}{debouncedQuery.length >= 2 && !search.data?.length && <p className="p-3 text-sm text-slate-500">لا توجد نتائج مطابقة.</p>}</div></div></div></CardContent></Card>
    <div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-4"><Metric label="المولدات النشطة" value={data?.kpis.activeGenerators} icon={Building2} tone="green" /><Metric label="إجمالي المشتركين" value={data?.kpis.subscribers} icon={UsersRound} /><Metric label="استهلاك اليوم kWh" value={data?.kpis.dailyConsumption} icon={BarChart3} /><Metric label="تحصيل هذا الشهر" value={data?.kpis.monthlyCollections} icon={CircleDollarSign} tone="green" /><Metric label="شكاوى مفتوحة" value={data?.kpis.openComplaints} icon={Ticket} tone="red" /><Metric label="مولدات تحتاج مراجعة" value={data?.kpis.generatorsToReview} icon={Wrench} tone="red" /><Metric label="استهلاك الشهر kWh" value={data?.kpis.monthlyConsumption} icon={BarChart3} /><Metric label="نسبة التحصيل" value={Number.isFinite(collectionRate) ? collectionRate : 0} suffix="%" icon={CircleDollarSign} tone="green" /></div>
    <div className="grid gap-6 xl:grid-cols-2"><ChartCard title="نمو المشتركين خلال آخر 12 شهراً"><ResponsiveContainer width="100%" height={240}><LineChart data={data?.monthlyGrowth ?? []}><CartesianGrid stroke="#ffffff12" vertical={false} /><XAxis dataKey="month" stroke="#64748b" fontSize={11} /><YAxis stroke="#64748b" fontSize={11} /><Tooltip contentStyle={{ background: "#111823", border: "1px solid #ffffff1a", borderRadius: 12 }} /><Line type="monotone" dataKey="count" stroke="#F5B800" strokeWidth={3} dot={{ fill: "#F5B800" }} /></LineChart></ResponsiveContainer></ChartCard><ChartCard title="توزيع الاستهلاك حسب المناطق"><ResponsiveContainer width="100%" height={240}><BarChart data={data?.consumptionByRegion ?? []}><CartesianGrid stroke="#ffffff12" vertical={false} /><XAxis dataKey="region" stroke="#64748b" fontSize={11} /><YAxis stroke="#64748b" fontSize={11} /><Tooltip contentStyle={{ background: "#111823", border: "1px solid #ffffff1a", borderRadius: 12 }} /><Bar dataKey="consumptionKwh" fill="#2dd4bf" radius={[6, 6, 0, 0]} /></BarChart></ResponsiveContainer></ChartCard></div>
    <div className="grid gap-6 xl:grid-cols-2"><ChartCard title="أعلى المولدات تحصيلاً"><GeneratorRank rows={top} color="#22c55e" /></ChartCard><ChartCard title="الأقل تحصيلاً"><GeneratorRank rows={low} color="#fb7185" /></ChartCard></div>
    <div className="grid gap-6 xl:grid-cols-3"><QuickList title="آخر المولدات المسجلة" rows={(data?.latestGenerators ?? []).map((item) => ({ title: item.name, detail: `${item.tenantName} · ${item.status}`, meta: item.code }))} /><QuickList title="الشكاوى الجديدة" rows={(data?.recentComplaints ?? []).map((item) => ({ title: item.title, detail: `${item.tenantName} · ${complaintStatus[item.status] ?? item.status}`, meta: item.priority }))} /><QuickList title="الاشتراكات الأقرب انتهاءً" rows={(data?.expiringSubscriptions ?? []).map((item) => ({ title: item.ownerName ?? item.tenantName, detail: item.tenantName, meta: date(item.endsAt) }))} /></div>
    <AdminActivityMetricsPanel />
  </section>;
}

export function OperationalMonitoringPanel({ onNavigate }: { onNavigate: (target: "notifications" | "security" | "reports" | "field_sync") => void }) {
  const monitoring = trpc.admin.operationalMonitoring.useQuery(undefined, { refetchInterval: DASHBOARD_REFRESH_MS, refetchIntervalInBackground: false, staleTime: 10_000 });
  const data = monitoring.data;
  const iconByKey = { database: Database, messaging: Radio, sync: Wrench, security: ShieldAlert } as const;
  const tone = (state: string) => state === "healthy" ? "border-emerald-400/20 bg-emerald-400/[.055] text-emerald-200" : state === "warning" ? "border-amber-400/25 bg-amber-400/[.06] text-amber-100" : "border-rose-400/25 bg-rose-400/[.07] text-rose-100";
  const label = (state: string) => state === "healthy" ? "سليم" : state === "warning" ? "يحتاج متابعة" : "حرج";
  return <section className="grid gap-6 xl:grid-cols-[.95fr_1.35fr]"><Card className="border-sky-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex items-start justify-between gap-3"><div><h2 className="font-bold text-white">الصحة التشغيلية</h2><p className="mt-1 text-sm leading-6 text-slate-400">حالة لحظية مبنية على استجابة البيانات والرسائل والمزامنة والأمان.</p></div><Badge className="bg-sky-400/10 text-sky-200">تحديث تلقائي</Badge></div><div className="mt-5 grid gap-3 sm:grid-cols-2">{monitoring.isLoading ? Array.from({ length: 4 }).map((_, index) => <div key={index} className="h-28 animate-pulse rounded-2xl border border-white/8 bg-white/[.025]" />) : (data?.health ?? []).map((item) => { const Icon = iconByKey[item.key as keyof typeof iconByKey] ?? ShieldAlert; return <button key={item.key} type="button" onClick={() => onNavigate(item.target)} className={`rounded-2xl border p-4 text-right transition hover:brightness-110 focus:outline-none focus:ring-2 focus:ring-[#F5B800]/60 ${tone(item.state)}`}><div className="flex items-center justify-between gap-3"><span className="grid h-9 w-9 place-items-center rounded-xl bg-black/15"><Icon className="h-4 w-4" /></span><Badge className="border border-current bg-transparent text-current">{label(item.state)}</Badge></div><p className="mt-4 font-bold">{item.label}</p><p className="mt-1 text-xs leading-5 opacity-80">{item.detail}</p></button>; })}</div></CardContent></Card><Card className="border-amber-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex items-start justify-between gap-3"><div><h2 className="font-bold text-white">التنبيهات الموحدة</h2><p className="mt-1 text-sm leading-6 text-slate-400">فشل الرسائل ومشكلات المزامنة والأحداث الأمنية المفتوحة، مرتبة حسب الأحدث والأولوية.</p></div><Badge className={(data?.alerts?.length ?? 0) ? "bg-amber-400/10 text-amber-200" : "bg-emerald-400/10 text-emerald-300"}>{data?.alerts?.length ?? 0} متابعة</Badge></div><div className="mt-5 max-h-88 space-y-3 overflow-y-auto pr-1">{monitoring.isLoading ? Array.from({ length: 3 }).map((_, index) => <div key={index} className="h-20 animate-pulse rounded-xl border border-white/8 bg-white/[.025]" />) : data?.alerts?.map((alert) => <button key={alert.id} type="button" onClick={() => onNavigate(alert.target)} className={`w-full rounded-xl border p-3 text-right transition hover:bg-white/[.035] ${alert.severity === "critical" ? "border-rose-400/25 bg-rose-400/[.045]" : "border-amber-400/20 bg-amber-400/[.035]"}`}><div className="flex items-start justify-between gap-3"><div><p className="font-bold text-white">{alert.title}</p><p className="mt-1 line-clamp-2 text-xs leading-5 text-slate-400">{alert.detail}</p>{alert.tenantName ? <p className="mt-1 text-[11px] text-slate-500">{alert.tenantName}</p> : null}</div><Badge className={alert.severity === "critical" ? "bg-rose-400/10 text-rose-200" : "bg-amber-400/10 text-amber-200"}>{alert.severity === "critical" ? "عاجل" : "متابعة"}</Badge></div></button>)}{!monitoring.isLoading && !data?.alerts?.length ? <div className="rounded-xl border border-dashed border-emerald-400/25 bg-emerald-400/[.035] p-8 text-center text-sm text-emerald-200">لا توجد تنبيهات تشغيلية مفتوحة حالياً.</div> : null}</div></CardContent></Card></section>;
}

function ChartCard({ title, children }: { title: string; children: React.ReactNode }) { return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h3 className="font-bold text-white">{title}</h3><div className="mt-5">{children}</div></CardContent></Card>; }
function GeneratorRank({ rows, color }: { rows: Array<{ generatorName: string; code: string; amount: number }>; color: string }) { return <ResponsiveContainer width="100%" height={240}><BarChart data={rows} layout="vertical"><CartesianGrid stroke="#ffffff12" horizontal={false} /><XAxis type="number" stroke="#64748b" fontSize={11} /><YAxis type="category" dataKey="generatorName" width={120} stroke="#94a3b8" fontSize={11} /><Tooltip contentStyle={{ background: "#111823", border: "1px solid #ffffff1a", borderRadius: 12 }} /><Bar dataKey="amount" fill={color} radius={[0, 6, 6, 0]} /></BarChart></ResponsiveContainer>; }
function QuickList({ title, rows }: { title: string; rows: Array<{ title: string; detail: string; meta: string }> }) { return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h3 className="font-bold text-white">{title}</h3><div className="mt-4 space-y-3">{rows.map((row, index) => <div key={`${row.title}-${index}`} className="rounded-xl border border-white/8 bg-white/[.02] p-3"><div className="flex items-center justify-between gap-3"><p className="font-bold text-sm text-white">{row.title}</p><Badge className="bg-white/5 text-slate-300">{row.meta}</Badge></div><p className="mt-1 text-xs text-slate-500">{row.detail}</p></div>)}{!rows.length && <p className="py-6 text-center text-sm text-slate-500">لا توجد بيانات حتى الآن.</p>}</div></CardContent></Card>; }

export function ComplaintsPanel() {
  const utils = trpc.useUtils();
  const complaints = trpc.admin.listComplaints.useQuery(undefined);
  const users = trpc.admin.userDirectory.useQuery({});
  const update = trpc.admin.updateComplaint.useMutation({ onSuccess: () => { void utils.admin.listComplaints.invalidate(); toast.success("تم تحديث الشكوى."); }, onError: (error) => toast.error(error.message) });
  return <section className="space-y-6"><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex items-center justify-between"><div><h2 className="font-bold text-white">الشكاوى</h2><p className="mt-1 text-sm text-slate-500">تعيين الموظف وتغيير الحالة وتسجيل الرد ضمن سجل مركزي.</p></div><Badge className="bg-rose-400/10 text-rose-300">{format((complaints.data ?? []).filter((item) => ["open", "assigned", "in_progress"].includes(item.status)).length)} مفتوحة</Badge></div><div className="mt-5 space-y-4">{(complaints.data ?? []).map((complaint) => <form key={complaint.id} onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); update.mutate({ id: complaint.id, status: String(form.get("status")) as "open", assignedUserId: form.get("assignedUserId") ? Number(form.get("assignedUserId")) : null, response: String(form.get("response") || "") || undefined }); }} className="rounded-2xl border border-white/8 bg-white/[.02] p-4"><div className="flex flex-col justify-between gap-3 md:flex-row"><div><p className="font-bold text-white">{complaint.title}</p><p className="mt-1 text-sm text-slate-400">{complaint.tenantName} · {complaint.siteName} · {complaint.subscriberName ?? "بدون مشترك"}</p><p className="mt-2 text-sm text-slate-500">{complaint.description}</p></div><Badge className="h-fit bg-white/5 text-slate-300">{complaintStatus[complaint.status]}</Badge></div><div className="mt-4 grid gap-3 md:grid-cols-3"><select name="assignedUserId" defaultValue={complaint.assignedUserId ?? ""} className={inputClass}><option value="">غير مسند</option>{(users.data ?? []).map((user) => <option key={user.id} value={user.id}>{user.name ?? user.email ?? `مستخدم #${user.id}`}</option>)}</select><select name="status" defaultValue={complaint.status} className={inputClass}><option value="open">مفتوحة</option><option value="assigned">مُسندة</option><option value="in_progress">قيد المعالجة</option><option value="resolved">محلولة</option><option value="closed">مغلقة</option></select><Button disabled={update.isPending} className="bg-[#F5B800] text-[#0D1117] hover:bg-[#ffd23f]">حفظ المعالجة</Button></div><textarea name="response" defaultValue={complaint.response ?? ""} placeholder="رد الآدمن أو الموظف" className="mt-3 min-h-20 w-full rounded-xl border border-white/10 bg-[#0D1117]/40 p-3 text-sm text-white outline-none" /></form>)}{!complaints.data?.length && <p className="py-12 text-center text-slate-500">لا توجد شكاوى مسجلة بعد.</p>}</div></CardContent></Card></section>;
}

export function PlatformControlPanel() {
  const utils = trpc.useUtils();
  const policies = trpc.admin.listTariffPolicies.useQuery();
  const config = trpc.admin.platformConfiguration.useQuery();
  const owners = trpc.admin.listOwners.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ إعداد المنصة."); }, onError: (error) => toast.error(error.message) });
  const tariff = trpc.admin.createTariffPolicy.useMutation({ onSuccess: () => { void utils.admin.listTariffPolicies.invalidate(); void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ التسعيرة الرسمية."); }, onError: (error) => toast.error(error.message) });
  const recoveryOperationIds = useRef(new Map<number, string>());
  const recovery = trpc.admin.requestOwnerAccessRecovery.useMutation({ onSuccess: (_data, variables) => { if (recoveryOperationIds.current.get(variables.tenantId) === variables.clientOperationId) recoveryOperationIds.current.delete(variables.tenantId); void utils.admin.platformConfiguration.invalidate(); toast.success("تم تسجيل طلب استرداد الوصول؛ التسليم الخارجي مؤجل."); }, onError: (error) => toast.error(error.message) });
  const maintenance = (config.data?.settings ?? []).find((setting) => setting.settingKey === "maintenance_mode");
  const contactSetting = (config.data?.settings ?? []).find((setting) => setting.settingKey === "platform_contact");
  return <section className="grid gap-6 xl:grid-cols-2"><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">التسعيرة الرسمية</h2><p className="mt-1 text-sm text-slate-500">نطاق سعري مرجعي للكيلوواط/ساعة؛ لا يعدّل تعرفات المستأجرين القائمة تلقائياً.</p><form className="mt-5 space-y-3" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); tariff.mutate({ minimumPricePerKwh: Number(form.get("min")), maximumPricePerKwh: Number(form.get("max")), effectiveFrom: new Date(`${String(form.get("effective"))}T00:00:00`), notificationRequested: form.get("notify") === "on", notes: String(form.get("notes") || "") || undefined }); }}><div className="grid grid-cols-2 gap-3"><Input required name="min" type="number" min="0" step="0.01" placeholder="الحد الأدنى" className={inputClass} /><Input required name="max" type="number" min="0" step="0.01" placeholder="الحد الأعلى" className={inputClass} /></div><Input required name="effective" type="date" className={inputClass} /><label className="flex items-center gap-2 text-sm text-slate-400"><input name="notify" type="checkbox" className="accent-[#F5B800]" />إنشاء طلب إشعار محلي (الإرسال مؤجل)</label><textarea name="notes" placeholder="ملاحظات" className="min-h-20 w-full rounded-xl border border-white/10 bg-[#0D1117]/40 p-3 text-sm text-white" /><Button disabled={tariff.isPending} className="w-full bg-[#F5B800] text-[#0D1117] hover:bg-[#ffd23f]">حفظ التسعيرة</Button></form><div className="mt-5 space-y-2">{(policies.data ?? []).map((policy) => <div className="rounded-xl border border-white/8 bg-white/[.02] p-3 text-sm" key={policy.id}><p className="font-bold text-white">{policy.minimumPricePerKwh} — {policy.maximumPricePerKwh} لكل kWh</p><p className="mt-1 text-xs text-slate-500">يسري {date(policy.effectiveFrom)} · {policy.notificationRequested ? "طلب إشعار مسجل" : "دون إشعار"}</p></div>)}</div></CardContent></Card><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">وضع صيانة المنصة</h2><p className="mt-1 text-sm text-slate-500">عند التفعيل، يمنع الخادم إجراءات المستأجرين مع بقاء آدمن PowerHub قادراً على الإدارة.</p><form className="mt-5 space-y-3" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); save.mutate({ settingKey: "maintenance_mode", isEnabled: form.get("enabled") === "on", message: String(form.get("message") || "") || undefined }); }}><label className="flex items-center gap-2 rounded-xl border border-white/8 bg-white/[.02] p-3 text-sm text-white"><input name="enabled" defaultChecked={maintenance?.isEnabled} type="checkbox" className="accent-[#F5B800]" />تفعيل وضع الصيانة</label><textarea name="message" defaultValue={maintenance?.message ?? "المنصة تحت الصيانة مؤقتاً. يرجى المحاولة لاحقاً."} className="min-h-24 w-full rounded-xl border border-white/10 bg-[#0D1117]/40 p-3 text-sm text-white" /><Button disabled={save.isPending} variant="outline" className="w-full border-[#F5B800]/40 text-[#F5B800] hover:bg-[#F5B800]/10 hover:text-[#F5B800]">حفظ حالة الصيانة</Button></form><div className="mt-6 border-t border-white/8 pt-5"><h3 className="font-bold text-white">إعدادات الصفحة العامة والميزات</h3><p className="mt-1 text-sm text-slate-500">يمكن لاحقاً حفظ مفاتيح مظهر الرابط والميزات في الإعدادات العامة دون تعديل القنوات الخارجية.</p></div></CardContent></Card><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">استرداد وصول صاحب المولد</h2><p className="mt-1 text-sm leading-7 text-slate-500">PowerHub يستخدم OAuth، لذلك لا يعرض أو يغير كلمات مرور. ينشئ هذا الإجراء طلب دعوة/استرداد موثقاً فقط؛ تنفيذ التسليم الخارجي مؤجل.</p><div className="mt-5 space-y-3">{(owners.data ?? []).map((owner) => <div className="flex items-center justify-between gap-3 rounded-xl border border-white/8 bg-white/[.02] p-3" key={owner.tenant.id}><div><p className="font-bold text-white">{owner.owner?.fullName ?? owner.tenant.name}</p><p className="mt-1 text-xs text-slate-500">{owner.tenant.name}</p></div><Button disabled={recovery.isPending} size="sm" variant="outline" onClick={() => { const tenantId = owner.tenant.id; let clientOperationId = recoveryOperationIds.current.get(tenantId); if (!clientOperationId) { clientOperationId = crypto.randomUUID(); recoveryOperationIds.current.set(tenantId, clientOperationId); } recovery.mutate({ tenantId, clientOperationId }); }} className="border-white/10 text-white hover:bg-white/5 hover:text-white">طلب استرداد</Button></div>)}</div><div className="mt-4 rounded-xl border border-dashed border-rose-400/30 bg-rose-400/5 p-3 text-xs leading-6 text-rose-200">انتحال جلسة صاحب المولد معطّل في هذه النسخة إلى حين اعتماد سياسة موافقة وتأكيد مستقل وسجل قانوني واضح.</div></CardContent></Card><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">طلبات الاسترداد الأخيرة</h2><div className="mt-4 space-y-3">{(config.data?.recoveries ?? []).map((item) => <div className="rounded-xl border border-white/8 bg-white/[.02] p-3" key={item.id}><p className="font-bold text-white">{item.ownerName ?? item.tenantName}</p><p className="mt-1 text-xs text-slate-500">{item.method} · {item.status} · {date(item.createdAt)}</p></div>)}{!config.data?.recoveries?.length && <p className="py-8 text-center text-sm text-slate-500">لا توجد طلبات استرداد بعد.</p>}</div><Card className="border-emerald-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">رقم التواصل عبر WhatsApp</h2><p className="mt-1 text-sm leading-7 text-slate-500">هذا الرقم هو وجهة أزرار الالتحاق بالمنصة في الصفحة العامة: «سجل متجرك»، «أنشئ مساحتك» و«تواصل مع المنصة» وجميع أزرار الباقات.</p><form className="mt-5 space-y-3" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form=new FormData(event.currentTarget); const number=String(form.get("whatsappNumber")||"").trim(); save.mutate({ settingKey:"platform_contact", isEnabled:Boolean(number), value:{ whatsappNumber:number }, message:"رقم التواصل الرسمي للالتحاق بالمنصة عبر WhatsApp." }); }}><Input name="whatsappNumber" defaultValue={String((contactSetting?.value as any)?.whatsappNumber ?? "")} placeholder="+970..." dir="ltr" className={inputClass} aria-label="رقم WhatsApp الرسمي" /><p className="text-xs text-slate-500">اكتب الرقم بالصيغة الدولية، وسيُحوّل تلقائياً إلى رابط WhatsApp آمن.</p><Button disabled={save.isPending} className="w-full bg-emerald-400 font-bold text-[#0D1117] hover:bg-emerald-300">حفظ رقم التواصل</Button></form></CardContent></Card></CardContent></Card></section>;
}

export function GeneratorInspector({ rows }: { rows: Array<{ id: number; name: string; code: string; tenantName: string }> }) {
  const [generatorId, setGeneratorId] = useState<number | undefined>(rows[0]?.id);
  const details = trpc.admin.generatorDetails.useQuery({ generatorId: generatorId ?? 0 }, { enabled: Boolean(generatorId) });
  const data = details.data;
  return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex flex-col gap-4 lg:flex-row lg:items-center lg:justify-between"><div><h2 className="font-bold text-white">تفاصيل مولد</h2><p className="mt-1 text-sm text-slate-500">الحالة الحية والمشتركون وآخر الفواتير وسجل النشاط.</p></div><select value={generatorId ?? ""} onChange={(event) => setGeneratorId(Number(event.target.value))} className={inputClass + " lg:max-w-sm"}>{rows.map((row) => <option key={row.id} value={row.id}>{row.name} · {row.code} · {row.tenantName}</option>)}</select></div>{data && <div className="mt-6 space-y-6"><div className="grid gap-4 sm:grid-cols-2 xl:grid-cols-5"><Metric label="القدرة kW" value={data.generator.ratedCapacityKw} icon={Building2} /><Metric label="ساعات التشغيل" value={data.generator.operatingHours} icon={Wrench} /><Metric label="مستوى الوقود" value={data.generator.fuelLevelLiters} icon={BarChart3} /><Metric label="إجمالي المشتركين" value={data.subscriberSummary.total} icon={UsersRound} /><Metric label="مشتركون نشطون" value={data.subscriberSummary.active} icon={UsersRound} tone="green" /></div><div className="rounded-xl border border-white/8 bg-white/[.02] p-4"><div className="flex flex-wrap items-center gap-3"><Badge className={data.generator.status === "active" ? "bg-emerald-400/10 text-emerald-300" : "bg-rose-400/10 text-rose-300"}>{data.generator.status}</Badge><span className="text-sm text-slate-400">{data.generator.tenantName} · {data.generator.siteName} · آخر صيانة: {date(data.generator.lastMaintenanceAt)}</span></div></div><div className="grid gap-6 xl:grid-cols-2"><DetailTable title="المشتركون المرتبطون" headers={["الاسم", "رقم الاشتراك", "النوع", "الحالة"]} rows={data.subscribers.map((row: (typeof data.subscribers)[number]) => [row.fullName, row.subscriberNo, row.subscriptionType === "commercial" ? "تجاري" : "سكني", row.serviceStatus])} empty="لا يوجد مشتركون مرتبطون بالمولد." /><DetailTable title="آخر الفواتير" headers={["الفاتورة", "المشترك", "الإجمالي", "الحالة"]} rows={data.invoices.map((row: (typeof data.invoices)[number]) => [row.invoiceNo, row.subscriberName, format(row.totalAmount), row.status])} empty="لا توجد فواتير مرتبطة بالمولد." /></div><DetailTable title="سجل النشاط" headers={["العملية", "الكيان", "المستخدم", "التاريخ"]} rows={data.activity.map((row: (typeof data.activity)[number]) => [row.action, row.entityType, row.userName ?? "النظام", date(row.createdAt)])} empty="لا يوجد نشاط مسجل بعد." /></div>}{!data && <p className="py-10 text-center text-sm text-slate-500">اختر مولداً لعرض تفاصيله.</p>}</CardContent></Card>;
}
function DetailTable({ title, headers, rows, empty }: { title: string; headers: string[]; rows: string[][]; empty: string }) { return <Card className="border-white/8 bg-[#0D1117]/35"><CardContent className="p-4"><h3 className="font-bold text-white">{title}</h3><div className="mt-4 max-h-64 overflow-auto"><table className="w-full min-w-[480px] text-right text-sm"><thead className="text-xs text-slate-500"><tr>{headers.map((header) => <th className="pb-3" key={header}>{header}</th>)}</tr></thead><tbody>{rows.map((row, index) => <tr className="border-t border-white/7" key={index}>{row.map((cell, cellIndex) => <td className="py-3 text-slate-300" key={cellIndex}>{cell}</td>)}</tr>)}{!rows.length && <tr><td colSpan={headers.length} className="py-8 text-center text-slate-500">{empty}</td></tr>}</tbody></table></div></CardContent></Card>; }

export function GeneratorDirectorySearch({ rows }: { rows: Array<{ id: number; name: string; code: string; status: string; ratedCapacityKw: string | null; tenantName: string; siteName: string }> }) {
  const [query, setQuery] = useState("");
  const [status, setStatus] = useState("all");
  const filtered = rows.filter((row) => (status === "all" || row.status === status) && `${row.name} ${row.code} ${row.tenantName} ${row.siteName}`.toLowerCase().includes(query.toLowerCase()));
  return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex flex-col justify-between gap-4 md:flex-row md:items-end"><div><h2 className="font-bold text-white">بحث وفلترة المولدات</h2><p className="mt-1 text-sm text-slate-500">اعثر على أي مولد بالاسم أو الرمز أو المحطة، ثم صفِّ النتائج بحالة التشغيل.</p></div><div className="grid w-full gap-3 sm:grid-cols-2 md:max-w-xl"><Input value={query} onChange={(event) => setQuery(event.target.value)} placeholder="اسم المولد أو الرمز أو المحطة" className={inputClass} /><select value={status} onChange={(event) => setStatus(event.target.value)} className={inputClass}><option value="all">كل الحالات</option><option value="active">نشط</option><option value="maintenance">قيد الصيانة</option><option value="stopped">موقوف</option><option value="offline">غير متصل</option><option value="blocked">محظور</option></select></div></div><div className="mt-5 overflow-x-auto"><table className="w-full min-w-[720px] text-right text-sm"><thead className="text-xs text-slate-500"><tr><th className="pb-3">المولد</th><th className="pb-3">المالك / المحطة</th><th className="pb-3">القدرة</th><th className="pb-3">الحالة</th></tr></thead><tbody>{filtered.map((row) => <tr className="border-t border-white/7" key={row.id}><td className="py-3 font-bold text-white">{row.name}<span className="mr-2 text-xs font-normal text-slate-500">{row.code}</span></td><td className="py-3 text-slate-300">{row.tenantName} · {row.siteName}</td><td className="py-3 text-slate-300">{row.ratedCapacityKw == null ? "غير محددة" : `${row.ratedCapacityKw} kW`}</td><td className="py-3"><Badge className="bg-white/5 text-slate-300">{row.status}</Badge></td></tr>)}{!filtered.length && <tr><td colSpan={4} className="py-8 text-center text-slate-500">لا توجد مولدات مطابقة.</td></tr>}</tbody></table></div></CardContent></Card>;
}

export function OwnerLifecyclePanel() {
  const utils = trpc.useUtils();
  const owners = trpc.admin.listOwners.useQuery();
  const setStatus = trpc.admin.setTenantStatus.useMutation({ onSuccess: () => { void utils.admin.listOwners.invalidate(); void utils.admin.overview.invalidate(); toast.success("تم تحديث حالة مساحة صاحب المولد."); }, onError: (error) => toast.error(error.message) });
  return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><div><h2 className="font-bold text-white">أصحاب المولدات وحالة الحساب</h2><p className="mt-1 text-sm text-slate-500">مراجعة التفعيل وآخر دخول وإيقاف المساحة أو إعادة تفعيلها مع حفظ سجل تدقيق.</p></div><div className="mt-5 overflow-x-auto"><table className="w-full min-w-[760px] text-right text-sm"><thead className="text-xs text-slate-500"><tr><th className="pb-3">صاحب المولد</th><th className="pb-3">المساحة</th><th className="pb-3">آخر دخول</th><th className="pb-3">الحالة</th><th className="pb-3">إجراء</th></tr></thead><tbody>{(owners.data ?? []).map((row) => <tr className="border-t border-white/7" key={row.tenant.id}><td className="py-4"><p className="font-bold text-white">{row.owner?.fullName ?? "غير مربوط"}</p><p className="mt-1 text-xs text-slate-500">{row.ownerAccount?.email ?? row.owner?.phone ?? "—"}</p></td><td className="py-4 text-slate-300">{row.tenant.name}</td><td className="py-4 text-slate-400">{date(row.ownerAccount?.lastSignedIn)}</td><td className="py-4"><Badge className={row.tenant.status === "active" ? "bg-emerald-400/10 text-emerald-300" : "bg-rose-400/10 text-rose-300"}>{row.tenant.status === "active" ? "فعّالة" : "موقوفة"}</Badge></td><td className="py-4"><Button disabled={setStatus.isPending} size="sm" variant="outline" onClick={() => setStatus.mutate({ tenantId: row.tenant.id, status: row.tenant.status === "active" ? "suspended" : "active" })} className={row.tenant.status === "active" ? "border-rose-400/30 text-rose-300 hover:bg-rose-400/10 hover:text-rose-200" : "border-emerald-400/30 text-emerald-300 hover:bg-emerald-400/10 hover:text-emerald-200"}>{row.tenant.status === "active" ? "إيقاف الحساب" : "إعادة التفعيل"}</Button></td></tr>)}{!owners.data?.length && <tr><td colSpan={5} className="py-8 text-center text-slate-500">لا يوجد أصحاب مولدات مسجلون.</td></tr>}</tbody></table></div></CardContent></Card>;
}

export function GeneralPlatformSettingsPanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ الإعدادات العامة."); }, onError: (error) => toast.error(error.message) });
  const publicOptions = configuration.data?.settings.find((setting) => setting.settingKey === "public_invoice_options");
  const featureFlags = configuration.data?.settings.find((setting) => setting.settingKey === "platform_feature_flags");
  const publicValue = (publicOptions?.value ?? {}) as Record<string, unknown>;
  const featuresValue = (featureFlags?.value ?? {}) as Record<string, unknown>;
  return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">إعدادات الصفحة العامة والميزات</h2><p className="mt-1 text-sm leading-7 text-slate-500">تتحكم هذه الخيارات بالعرض العام لروابط المشتركين وبالميزات المحلية المسموح بها، ولا تعدّل بيانات أي مستأجر.</p><form className="mt-5 grid gap-6 xl:grid-cols-2" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); save.mutate({ settingKey: "public_invoice_options", isEnabled: form.get("publicEnabled") === "on", message: String(form.get("publicMessage") || "") || undefined, value: { showPlatformBranding: form.get("showPlatformBranding") === "on", showSupportText: form.get("showSupportText") === "on" } }); save.mutate({ settingKey: "platform_feature_flags", isEnabled: true, value: { meterPhoto: form.get("meterPhoto") === "on", offlineReadings: form.get("offlineReadings") === "on", publicInvoices: form.get("publicInvoices") === "on" } }); }}><div className="rounded-2xl border border-white/8 bg-white/[.02] p-4"><h3 className="font-bold text-white">رابط الفاتورة العامة</h3><label className="mt-4 flex items-center gap-2 text-sm text-slate-300"><input defaultChecked={publicOptions?.isEnabled} name="publicEnabled" type="checkbox" className="accent-[#F5B800]" />إتاحة مظهر الرابط العام</label><label className="mt-3 flex items-center gap-2 text-sm text-slate-300"><input defaultChecked={Boolean(publicValue.showPlatformBranding)} name="showPlatformBranding" type="checkbox" className="accent-[#F5B800]" />إظهار هوية PowerHub</label><label className="mt-3 flex items-center gap-2 text-sm text-slate-300"><input defaultChecked={Boolean(publicValue.showSupportText)} name="showSupportText" type="checkbox" className="accent-[#F5B800]" />إظهار نص الدعم</label><Input name="publicMessage" defaultValue={publicOptions?.message ?? ""} placeholder="رسالة تظهر في الرابط العام" className={inputClass + " mt-4"} /></div><div className="rounded-2xl border border-white/8 bg-white/[.02] p-4"><h3 className="font-bold text-white">ميزات المنصة</h3><label className="mt-4 flex items-center gap-2 text-sm text-slate-300"><input defaultChecked={featuresValue.meterPhoto !== false} name="meterPhoto" type="checkbox" className="accent-[#F5B800]" />رفع صورة العداد</label><label className="mt-3 flex items-center gap-2 text-sm text-slate-300"><input defaultChecked={featuresValue.offlineReadings !== false} name="offlineReadings" type="checkbox" className="accent-[#F5B800]" />القراءات دون اتصال</label><label className="mt-3 flex items-center gap-2 text-sm text-slate-300"><input defaultChecked={featuresValue.publicInvoices !== false} name="publicInvoices" type="checkbox" className="accent-[#F5B800]" />روابط الفواتير العامة</label><Button disabled={save.isPending} className="mt-5 w-full bg-[#F5B800] text-[#0D1117] hover:bg-[#ffd23f]">حفظ الإعدادات العامة</Button></div></form></CardContent></Card>;
}

export function BranchFeaturePolicyPanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const tenantSettings = trpc.admin.listTenantBranchSettings.useQuery();
  const saveFeature = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); void utils.admin.listTenantBranchSettings.invalidate(); toast.success("تم حفظ سياسة الأفرع."); }, onError: (error) => toast.error(error.message) });
  const saveTenant = trpc.admin.saveTenantBranchSettings.useMutation({ onSuccess: () => { void utils.admin.listTenantBranchSettings.invalidate(); toast.success("تم تحديث إعدادات الأفرع لصاحب المولد."); }, onError: (error) => toast.error(error.message) });
  const feature = configuration.data?.settings.find((item) => item.settingKey === "branch_feature");
  const featureValue = feature?.value && typeof feature.value === "object" && !Array.isArray(feature.value) ? feature.value as Record<string, unknown> : {};
  const storedLimits = featureValue.defaultLimit && typeof featureValue.defaultLimit === "object" && !Array.isArray(featureValue.defaultLimit) ? featureValue.defaultLimit as Record<string, unknown> : {};
  const limit = (packageCode: "basic" | "advanced" | "professional" | "business" | "vip", fallback: number) => typeof storedLimits[packageCode] === "number" || typeof storedLimits[packageCode] === "string" ? Number(storedLimits[packageCode]) : fallback;
  const planLimits = { basic: limit("basic", 1), advanced: limit("advanced", 1), professional: limit("professional", 1), business: limit("business", 1), vip: limit("vip", 2) };
  return <section className="space-y-6"><Card className="border-[#F5B800]/25 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between"><div><h2 className="font-bold text-white">ميزة الأفرع متعددة المواقع</h2><p className="mt-1 max-w-3xl text-sm leading-7 text-slate-400">الأفرع نطاقات تشغيل مستقلة داخل حساب صاحب المولد. يُعزل المشتركون والعدادات والفواتير والموظفون بحسب الفرع، بينما يرى المالك الملخص المجمّع.</p></div><Badge className={feature?.isEnabled ? "w-fit bg-emerald-400/10 text-emerald-300" : "w-fit bg-amber-400/10 text-amber-300"}>{feature?.isEnabled ? "الميزة مفعلة على المنصة" : "الميزة متوقفة على المنصة"}</Badge></div><form className="mt-5 grid gap-4 md:grid-cols-3" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); saveFeature.mutate({ settingKey: "branch_feature", isEnabled: form.get("enabled") === "on", message: "إدارة الأفرع المتعددة لصاحب المولد", value: { defaultLimit: { basic: Number(form.get("basic")), advanced: Number(form.get("advanced")), professional: Number(form.get("professional")), business: Number(form.get("business")), vip: Number(form.get("vip")) } } }); }}><label className="md:col-span-3 flex items-center justify-between gap-4 rounded-2xl border border-[#F5B800]/25 bg-[#F5B800]/[.05] p-4 text-sm text-white"><span><strong className="block">تفعيل ميزة الأفرع</strong><span className="mt-1 block text-xs leading-6 text-slate-400">عند الإيقاف لا يمكن إنشاء أفرع جديدة، ويطبّق سلوك الحساب الذي تحدده لكل مستأجر على الأفرع القائمة.</span></span><input defaultChecked={feature?.isEnabled ?? false} name="enabled" type="checkbox" className="h-4 w-4 accent-[#F5B800]" /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الناشئة</span><Input required min="1" max="1000" name="basic" type="number" defaultValue={planLimits.basic} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">النمو</span><Input required min="1" max="1000" name="advanced" type="number" defaultValue={planLimits.advanced} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الاحتراف</span><Input required min="1" max="1000" name="professional" type="number" defaultValue={planLimits.professional} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الأعمال</span><Input required min="1" max="1000" name="business" type="number" defaultValue={planLimits.business} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الذهبية - VIP</span><Input required min="1" max="1000" name="vip" type="number" defaultValue={planLimits.vip} className={inputClass} /></label><Button disabled={saveFeature.isPending} className="md:col-span-3 bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">حفظ سياسة الأفرع وحدود الباقات</Button></form></CardContent></Card><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between"><div><h2 className="font-bold text-white">التفعيل والحد اليدوي لكل صاحب مولد</h2><p className="mt-1 text-sm leading-7 text-slate-500">يمكنك توريث سياسة الباقة أو تفعيل الميزة أو إيقافها يدوياً وتحديد حد مختلف للأفرع.</p></div><Badge className="w-fit bg-white/5 text-slate-300">{format(tenantSettings.data?.length)} حساباً</Badge></div><div className="mt-5 space-y-3">{(tenantSettings.data ?? []).map((tenant) => { const inheritedLimit = planLimits[tenant.packageCode as keyof typeof planLimits]; const effectiveLimit = tenant.maxBranchesOverride ?? inheritedLimit; const effectiveEnabled = tenant.isEnabledOverride ?? Boolean(feature?.isEnabled && inheritedLimit > 1); return <form key={tenant.tenantId} className="grid gap-3 rounded-2xl border border-white/8 bg-white/[.02] p-4 lg:grid-cols-[1.5fr_.9fr_.8fr_.8fr_auto] lg:items-end" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); const state = String(form.get("enabledState")); const max = String(form.get("maxBranches") || "").trim(); saveTenant.mutate({ tenantId: tenant.tenantId, isEnabledOverride: state === "inherit" ? null : state === "enabled", maxBranchesOverride: max ? Number(max) : null, disabledBehavior: String(form.get("disabledBehavior")) as "read_only" | "suspended" }); }}><div><p className="font-bold text-white">{tenant.ownerName ?? tenant.tenantName}</p><p className="mt-1 text-xs text-slate-500">{tenant.tenantName} · {tenant.packageCode} · {tenant.currentBranchCount} / {effectiveLimit} فرع</p></div><label><span className="mb-1 block text-xs text-slate-500">التفعيل</span><select name="enabledState" defaultValue={tenant.isEnabledOverride === null ? "inherit" : tenant.isEnabledOverride ? "enabled" : "disabled"} className={inputClass}><option value="inherit">توريث الباقة</option><option value="enabled">مفعّل يدوياً</option><option value="disabled">متوقف يدوياً</option></select></label><label><span className="mb-1 block text-xs text-slate-500">الحد اليدوي</span><Input name="maxBranches" type="number" min="1" max="1000" placeholder={`الباقة: ${inheritedLimit}`} defaultValue={tenant.maxBranchesOverride ?? ""} className={inputClass} /></label><label><span className="mb-1 block text-xs text-slate-500">عند الإيقاف</span><select name="disabledBehavior" defaultValue={tenant.disabledBehavior ?? "read_only"} className={inputClass}><option value="read_only">قراءة فقط</option><option value="suspended">تجميد</option></select></label><Button disabled={saveTenant.isPending} size="sm" className="bg-white/8 text-white hover:bg-white/12">حفظ</Button><p className="lg:col-span-5 text-xs text-slate-500">الحالة الفعلية: <span className={effectiveEnabled ? "font-bold text-emerald-300" : "font-bold text-amber-300"}>{effectiveEnabled ? "مفعّل" : "متوقف"}</span>{tenant.maxBranchesOverride ? " · حد يدوي مطبق" : " · حد الباقة مطبق"}</p></form>; })}{!tenantSettings.data?.length && <p className="py-10 text-center text-sm text-slate-500">لا توجد حسابات أصحاب مولدات بعد.</p>}</div></CardContent></Card></section>;
}

const ownerSubaccountRoleOptions: Array<{ id: Exclude<PowerRole, "owner">; label: string }> = [
  { id: "manager", label: "مدير" },
  { id: "accountant", label: "محاسب" },
  { id: "collector", label: "محصل" },
  { id: "technician", label: "فني" },
  { id: "viewer", label: "مشاهد" },
];

export function OwnerUsageReportPanel() {
  const report = trpc.admin.ownerQuotaUsageReport.useQuery(undefined, { staleTime: 15000 });
  const rows = report.data ?? [];
  const cell = (used:number, limit:number|null, subscriber = false) => { const pct=limit===null?0:limit>0?Math.min(100,Math.round(used/limit*100)):subscriber?100:0; return {used,limit,pct}; };
  return <Card className="border-sky-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5">
    <div><h2 className="font-bold text-white">تقرير استهلاك باقات أصحاب المولدات</h2><p className="mt-1 text-sm leading-7 text-slate-400">يعتمد على الحدود الفعلية الناتجة من الباقة والإضافات والاستثناءات، ويعرض المشتركين والأفرع والرسائل ومستخدمي المنصة والتطبيق الميداني.</p></div>
    <div className="mt-5 overflow-x-auto"><table className="w-full min-w-[1500px] text-right text-sm"><thead className="text-xs text-slate-500"><tr><th className="pb-3">صاحب المولد</th><th className="pb-3">الباقة</th><th className="pb-3">المشتركون</th><th className="pb-3">الأفرع</th><th className="pb-3">الرسائل</th><th className="pb-3">مستخدمو المنصة</th><th className="pb-3">التطبيق الميداني</th><th className="pb-3">المضافات</th><th className="pb-3">المتبقي</th></tr></thead>
    <tbody>{rows.map((row:any)=>{const s=cell(row.usage.subscribers,row.limits.subscribers,true),b=cell(row.usage.branches,row.limits.branches),m=cell(row.messages.used,row.limits.messages),p=cell(row.usage.platformUsers,row.limits.platformUsers),f=cell(row.usage.fieldUsers,row.limits.fieldUsers);const worst=Math.max(s.pct,b.pct,m.pct,p.pct,f.pct);const tone=worst>=100?"bg-rose-400/10 text-rose-300":worst>=80?"bg-amber-400/10 text-amber-200":"bg-emerald-400/10 text-emerald-300";const addonText=row.addons.length?row.addons.map((a:any)=>"+"+a.quantity+" "+a.code).join("، "):"لا توجد";return <tr key={row.tenant.id} className="border-t border-white/7"><td className="py-3"><p className="font-bold text-white">{row.owner?.fullName??row.tenant.name}</p><p className="mt-1 text-xs text-slate-500">{row.tenant.name}</p></td><td className="py-3 text-slate-300">{row.package?.name??row.subscription?.packageCode??"—"}</td>{[s,b,m,p,f].map((x:any,i:number)=><td key={i} className="py-3 text-slate-300">{x.used} / {x.limit===null?"غير محدودة":x.limit} {x.limit!==null&&<span className="text-xs text-slate-500">{x.pct}%</span>}</td>)}<td className="py-3 text-xs text-slate-400">{addonText}</td><td className="py-3"><Badge className={tone}>{worst>=100?"بلغ الحد":worst>=80?"قريب من الحد":"ضمن الحد"}</Badge><p className="mt-1 text-xs text-slate-500">{row.daysRemaining==null?"—":"متبقٍ "+row.daysRemaining+" يوم"}</p></td></tr>})}{!rows.length&&<tr><td colSpan={9} className="py-10 text-center text-slate-500">{report.isLoading?"جارٍ تحميل التقرير…":"لا توجد بيانات أصحاب مولدات لعرضها."}</td></tr>}</tbody></table></div>
  </CardContent></Card>;
}

export function OwnerUsagePriorityFiltersPanel() {
  const owners = trpc.admin.listOwners.useQuery();
  const branches = trpc.admin.listTenantBranchSettings.useQuery();
  const sms = trpc.admin.listTweetSmsAccounts.useQuery();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const [filter, setFilter] = useState<"all" | "near" | "reached" | "within">("all");
  const [sort, setSort] = useState<"priority" | "subscribers" | "branches" | "sms">("priority");
  const settingValue = (key: string) => { const setting = configuration.data?.settings.find((item) => item.settingKey === key); return setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {}; };
  const planSubscriberLimits = (settingValue("owner_subscriber_limits").limits ?? {}) as Record<string, unknown>;
  const planBranchLimits = (settingValue("branch_feature").defaultLimit ?? {}) as Record<string, unknown>;
  const overrides = (settingValue("owner_limit_overrides").overrides ?? {}) as Record<string, Record<string, unknown>>;
  const branchByTenant = new Map((branches.data ?? []).map((item: any) => [item.tenantId, item]));
  const smsByTenant = new Map((sms.data ?? []).map((item: any) => [item.tenantId, item]));
  const rows = (owners.data ?? []).map((owner: any) => { const plan = owner.subscription?.packageCode; const override = overrides[String(owner.tenant.id)] ?? {}; const branch = branchByTenant.get(owner.tenant.id); const smsAccount = smsByTenant.get(owner.tenant.id); const subscriberLimit = Number(typeof override.subscriberLimit === "number" ? override.subscriberLimit : planSubscriberLimits[plan] ?? ({ basic: 150, advanced: 300, professional: 500, business: 750, vip: 900 } as Record<string, number>)[plan] ?? 0); const branchLimit = Number(branch?.maxBranchesOverride ?? planBranchLimits[plan] ?? ({ basic: 1, advanced: 1, professional: 1, business: 1, vip: 2 } as Record<string, number>)[plan] ?? 0); const subscriber = subscriberLimit ? Math.min(100, Math.round(Number(owner.subscribers?.total ?? 0) / subscriberLimit * 100)) : 0; const branchPercent = branchLimit ? Math.min(100, Math.round(Number(branch?.currentBranchCount ?? 0) / branchLimit * 100)) : 0; const smsPercent = Number(smsAccount?.monthlyLimit ?? 0) ? Math.min(100, Math.round(Number(smsAccount?.usedThisMonth ?? 0) / Number(smsAccount.monthlyLimit) * 100)) : 0; return { id: owner.tenant.id, name: owner.owner?.fullName ?? owner.tenant.name, plan, subscriber, branch: branchPercent, sms: smsPercent, priority: Math.max(subscriber, branchPercent, smsPercent) }; });
  const visible = rows.filter((row) => filter === "all" || filter === "reached" ? filter !== "reached" || row.priority >= 100 : filter === "near" ? row.priority >= 80 && row.priority < 100 : row.priority < 80).sort((a, b) => sort === "subscribers" ? b.subscriber - a.subscriber : sort === "branches" ? b.branch - a.branch : sort === "sms" ? b.sms - a.sms : b.priority - a.priority);
  return <Card className="border-amber-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex flex-col gap-3 lg:flex-row lg:items-end lg:justify-between"><div><h2 className="font-bold text-white">تصفية أولويات استهلاك الباقات</h2><p className="mt-1 text-sm text-slate-400">يُرتّب المتجاوزون 80% أولاً افتراضياً، ويمكن عزلهم أو الفرز حسب كل حد.</p></div><div className="grid gap-2 sm:grid-cols-2"><select aria-label="تصفية حالة استهلاك الباقات" value={filter} onChange={(event) => setFilter(event.target.value as typeof filter)} className={inputClass}><option value="all">كل أصحاب المولدات</option><option value="near">قريب من الحد (80%–99%)</option><option value="reached">بلغ الحد (100%)</option><option value="within">ضمن الحد (أقل من 80%)</option></select><select aria-label="ترتيب تقرير استهلاك الباقات" value={sort} onChange={(event) => setSort(event.target.value as typeof sort)} className={inputClass}><option value="priority">الأولوية الأعلى أولاً</option><option value="subscribers">استهلاك المشتركين</option><option value="branches">استهلاك الأفرع</option><option value="sms">استهلاك SMS</option></select></div></div><div className="mt-5 grid gap-3 md:grid-cols-2 xl:grid-cols-3">{visible.map((row) => <div key={row.id} className={`rounded-2xl border p-4 ${row.priority >= 100 ? "border-rose-400/25 bg-rose-400/[.05]" : row.priority >= 80 ? "border-amber-400/25 bg-amber-400/[.05]" : "border-white/8 bg-white/[.02]"}`}><div className="flex items-start justify-between gap-3"><div><p className="font-bold text-white">{row.name}</p><p className="mt-1 text-xs text-slate-500">باقة {row.plan}</p></div><Badge className={row.priority >= 100 ? "bg-rose-400/10 text-rose-300" : row.priority >= 80 ? "bg-amber-400/10 text-amber-200" : "bg-emerald-400/10 text-emerald-300"}>{row.priority}%</Badge></div><div className="mt-4 space-y-2 text-xs"><p className="flex justify-between text-slate-400"><span>المشتركون</span><strong className="text-slate-200">{row.subscriber}%</strong></p><p className="flex justify-between text-slate-400"><span>الأفرع</span><strong className="text-slate-200">{row.branch}%</strong></p><p className="flex justify-between text-slate-400"><span>رسائل SMS</span><strong className="text-slate-200">{row.sms}%</strong></p></div></div>)}{!visible.length && <p className="md:col-span-2 xl:col-span-3 rounded-xl border border-dashed border-white/10 py-8 text-center text-sm text-slate-500">لا توجد نتائج مطابقة للفلتر المحدد.</p>}</div></CardContent></Card>;
}

const packageDefaults = [
  { code: "basic", name: "الناشئة", originalPrice: 123, price: 123, grossProfit: 72, platformUsers: 2, fieldUsers: 1, branches: 1, includedSubscribers: 150 },
  { code: "advanced", name: "النمو", originalPrice: 234, price: 234, grossProfit: 132, platformUsers: 2, fieldUsers: 2, branches: 1, includedSubscribers: 300 },
  { code: "professional", name: "الاحتراف", originalPrice: 345, price: 345, grossProfit: 192, platformUsers: 3, fieldUsers: 3, branches: 1, includedSubscribers: 500 },
  { code: "business", name: "الأعمال", originalPrice: 456, price: 456, grossProfit: 252, platformUsers: 3, fieldUsers: 4, branches: 1, includedSubscribers: 750 },
  { code: "vip", name: "الذهبية - VIP", originalPrice: 567, price: 567, grossProfit: 312, platformUsers: 4, fieldUsers: 4, branches: 2, includedSubscribers: 900 },
] as const;
const packageFields = [
  ["name", "اسم الباقة", "text"], ["originalPrice", "السعر الأصلي", "number"], ["price", "السعر الجديد", "number"],
  ["grossProfit", "صافي الربح", "number"],
  ["platformUsers", "مستخدمو المنصة", "number"], ["fieldUsers", "مستخدمو التطبيق الميداني", "number"], ["branches", "الفروع", "number"], ["includedSubscribers", "المشتركون المشمولون", "number"],
] as const;

export function SubscriptionPackageCatalogPanel() {
  const utils = trpc.useUtils();
  const [customPackages, setCustomPackages] = useState<Array<Record<string, any>>>([]);
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ جميع بنود نظام الباقات."); }, onError: (error) => toast.error(error.message) });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "subscription_package_catalog");
  const stored = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {};
  const packages = Array.isArray(stored.packages) ? stored.packages as Array<Record<string, unknown>> : [];
  const addons = stored.addons && typeof stored.addons === "object" && !Array.isArray(stored.addons) ? stored.addons as Record<string, Record<string, unknown>> : {};
  const packageValue = (code: string, key: string, fallback: unknown) => { const row = packages.find((item) => item.code === code); return row?.[key] ?? fallback; };
  const addonValue = (code: string, key: string, fallback: unknown) => addons[code]?.[key] ?? fallback;
  const storedPackageRows: Array<Record<string, any>> = packages.map((item) => ({ ...item }));
  const defaultCodes = new Set<string>(packageDefaults.map((item) => String(item.code)));
  const storedByCode = new Map(storedPackageRows.map((item) => [String(item.code), item]));
  const packageRows: Array<Record<string, any>> = [
    ...packageDefaults.map((item) => ({ ...item, ...(storedByCode.get(String(item.code)) ?? {}) })),
    ...storedPackageRows.filter((item) => !defaultCodes.has(String(item.code))),
    ...customPackages.filter((item) => !storedByCode.has(String(item.code))),
  ];
  const addPackage = () => setCustomPackages((rows) => [...rows, { code: `custom-${Date.now()}`, name: "باقة جديدة", originalPrice: 0, price: 0, grossProfit: 0, platformUsers: 1, fieldUsers: 1, branches: 1, includedSubscribers: 100, logoPolicy: "not_included", logoAddonPrice: 0, paymentDocumentationPolicy: "addon", paymentDocumentationAddonPrice: 0, active: true }]);
  return <Card className="border-[#F5B800]/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div><h2 className="font-bold text-white">نظام الباقات والأسعار</h2><p className="mt-1 max-w-4xl text-sm leading-7 text-slate-400">تدار هنا حدود الاشتراك مثل الأسعار والمستخدمين والفروع والمشتركين والميزات. رسائل SMS تُشترى برصيد مستقل من قسم المحافظ والحزم.</p></div><form className="mt-5 space-y-5" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); const packagesValue = packageRows.map((item) => ({ code: String(form.get(`${item.code}-code`) || item.code).trim(), name: String(form.get(`${item.code}-name`) || item.name).trim(),  originalPrice: Number(form.get(`${item.code}-originalPrice`)), price: Number(form.get(`${item.code}-price`)), grossProfit: Number(form.get(`${item.code}-grossProfit`)), platformUsers: Number(form.get(`${item.code}-platformUsers`)), fieldUsers: Number(form.get(`${item.code}-fieldUsers`)), branches: Number(form.get(`${item.code}-branches`)), includedSubscribers: Number(form.get(`${item.code}-includedSubscribers`)), logoPolicy: String(form.get(`${item.code}-logoPolicy`) || "not_included"), logoAddonPrice: Number(form.get(`${item.code}-logoAddonPrice`) || 0), paymentDocumentationPolicy: String(form.get(`${item.code}-paymentDocumentationPolicy`) || "addon"), paymentDocumentationAddonPrice: Number(form.get(`${item.code}-paymentDocumentationAddonPrice`) || 0), active: form.get(`${item.code}-active`) === "on" })); const addonsValue = Object.fromEntries([ ["fieldUser", "field"], ["platformUser", "platform"], ["branch", "branch"], ["subscribers50", "subscribers"]].map(([code, key]) => [code, { name: String(form.get(`addon-${key}-name`)), price: Number(form.get(`addon-${key}-price`)), unit: code === "subscribers50" ? "subscriber_bundle" : code === "branch" ? "branch" : "user", quantity: code === "subscribers50" ? Number(form.get("addon-subscribers-quantity")) : undefined, maxBundles: code === "subscribers50" ? Number(form.get("addon-subscribers-max")) : undefined, max: code !== "subscribers50" ? Number(form.get(`addon-${key}-max`)) : undefined }])); save.mutate({ settingKey: "subscription_package_catalog", isEnabled: true, message: String(form.get("catalog-message") || ""), value: { currency: String(form.get("currency") || "ILS"), version: Number(form.get("version") || 1), packages: packagesValue, addons: addonsValue } }); }}><div className="grid gap-3 md:grid-cols-2 xl:grid-cols-4">{packageRows.map((item) => <div key={item.code} className="rounded-2xl border border-white/8 bg-white/[.02] p-4"><div className="flex items-center justify-between gap-2"><Input name={`${item.code}-name`} defaultValue={String(packageValue(item.code, "name", item.name))} className="h-9 font-bold" /><label className="flex shrink-0 items-center gap-1 text-[11px] text-slate-400"><input name={`${item.code}-active`} type="checkbox" defaultChecked={packageValue(item.code, "active", true) !== false} className="accent-[#F5B800]" />فعّالة</label></div><div className="mt-2 grid grid-cols-2 gap-2"><label className="text-[11px] text-slate-500">الرمز الداخلي<Input name={`${item.code}-code`} defaultValue={String(packageValue(item.code, "code", item.code))} className="mt-1 h-9 text-xs" dir="ltr" /></label></div><div className="mt-3 grid grid-cols-2 gap-2">{packageFields.filter(([key]) => key !== "name").map(([key, label, type]) => <label key={key} className="text-[11px] text-slate-500">{label}<Input name={`${item.code}-${key}`} type={type} min="0" defaultValue={String(packageValue(item.code, key, item[key as keyof typeof item]))} className="mt-1 h-9 text-xs" /></label>)}<div className="mt-3 grid grid-cols-2 gap-2"><label className="text-[11px] text-slate-500">شعار بوابة الاستعلام<select name={`${item.code}-logoPolicy`} defaultValue={String(packageValue(item.code, "logoPolicy", "not_included"))} className="mt-1 h-9 w-full rounded-xl border border-white/10 bg-[#0d1117] px-2 text-xs text-white"><option value="not_included">مخفية</option><option value="addon">إضافة</option><option value="included">مشمولة</option></select></label><label className="text-[11px] text-slate-500">سعر الإضافة<Input name={`${item.code}-logoAddonPrice`} type="number" min="0" defaultValue={Number(packageValue(item.code, "logoAddonPrice", 0))} className="mt-1 h-9 text-xs" /></label></div><div className="mt-3 grid grid-cols-2 gap-2"><label className="text-[11px] text-slate-500">توثيق الدفع الإلكتروني<select name={`${item.code}-paymentDocumentationPolicy`} defaultValue={String(packageValue(item.code, "paymentDocumentationPolicy", "addon"))} className="mt-1 h-9 w-full rounded-xl border border-white/10 bg-[#0d1117] px-2 text-xs text-white"><option value="not_included">غير متاحة</option><option value="addon">إضافة</option><option value="included">مشمولة</option></select></label><label className="text-[11px] text-slate-500">سعر الإضافة<Input name={`${item.code}-paymentDocumentationAddonPrice`} type="number" min="0" defaultValue={Number(packageValue(item.code, "paymentDocumentationAddonPrice", 0))} className="mt-1 h-9 text-xs" /></label></div></div></div>)}</div><div className="grid gap-3 md:grid-cols-2 xl:grid-cols-4">{[["field", "مستخدم ميداني إضافي", 10], ["platform", "مستخدم منصة إضافي", 10], ["branch", "فرع إضافي", 20], ["subscribers", "حزمة مشتركين إضافية", 20]].map(([key, label, fallback]) => { const code = key === "field" ? "fieldUser" : key === "platform" ? "platformUser" : key === "branch" ? "branch" : "subscribers50"; return <div key={String(key)} className="rounded-xl border border-white/8 bg-white/[.02] p-3"><Input name={`addon-${key}-name`} defaultValue={String(addonValue(code, "name", label))} className="h-9 text-xs" /><label className="mt-2 block text-xs text-slate-400">السعر<Input name={`addon-${key}-price`} type="number" min="0" defaultValue={Number(addonValue(code, "price", fallback))} className="mt-1" /></label>{key === "subscribers" ? <div className="mt-2 grid grid-cols-2 gap-2"><label className="text-xs text-slate-400">الكمية<Input name="addon-subscribers-quantity" type="number" min="1" defaultValue={Number(addonValue(code, "quantity", 50))} className="mt-1" /></label><label className="text-xs text-slate-400">الحد الأقصى<Input name="addon-subscribers-max" type="number" min="0" defaultValue={Number(addonValue(code, "maxBundles", 2))} className="mt-1" /></label></div> : <label className="mt-2 block text-xs text-slate-400">الحد الأقصى<Input name={`addon-${key}-max`} type="number" min="0" defaultValue={Number(addonValue(code, "max", 0))} className="mt-1" /></label>}</div>; })}</div><div className="rounded-xl border border-white/8 bg-white/[.02] p-4"><p className="font-bold text-white">إعدادات كتالوج الاشتراك</p><div className="mt-3 grid gap-3 sm:grid-cols-2"><label className="text-xs text-slate-400">العملة الافتراضية للأسعار<Input name="currency" defaultValue={String(stored.currency ?? "ILS")} className="mt-1 w-32" dir="ltr" /></label><label className="text-xs text-slate-400">إصدار الكتالوج<Input name="version" type="number" min="1" defaultValue={Number(stored.version ?? 1)} className="mt-1 w-32" /></label></div></div><label className="block text-xs text-slate-400">ملاحظة الكتالوج<textarea name="catalog-message" defaultValue={setting?.message ?? "الأسعار والحدود قابلة للتعديل من لوحة آدمن المنصة."} className="mt-1 min-h-16 w-full rounded-xl border border-white/10 bg-white/[.025] p-3 text-sm text-white outline-none focus:border-[#F5B800]/70" /></label><div className="grid gap-2 sm:grid-cols-2"><Button type="button" variant="outline" onClick={addPackage} className="border-sky-400/30 text-sky-200 hover:bg-sky-400/10 hover:text-sky-100">+ إضافة باقة جديدة</Button><Button disabled={save.isPending} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{save.isPending ? "جارٍ الحفظ…" : "حفظ جميع بنود نظام الباقات"}</Button></div></form></CardContent></Card>;
}

export function SmsWalletAdministrationPanel() {
  const utils = trpc.useUtils();
  const plans = trpc.admin.listSmsPlans.useQuery(undefined,{refetchInterval:30000});
  const packageRequests = trpc.admin.listSmsPackageRequests.useQuery(undefined,{refetchInterval:20000});
  const wallets = trpc.admin.listSmsWalletSummaries.useQuery(undefined,{refetchInterval:30000});
  const ledger = trpc.admin.listSmsRechargeLedger.useQuery(undefined,{refetchInterval:20000});
  const [tenantId,setTenantId] = useState("");
  const [messages,setMessages] = useState("1000");
  const [note,setNote] = useState("");
  const [rechargeIdempotencyKey,setRechargeIdempotencyKey] = useState("");
  const [rechargeRequestFingerprint,setRechargeRequestFingerprint] = useState("");
  const [creditAmounts,setCreditAmounts] = useState<Record<number,string>>({});
  const [newPlan,setNewPlan] = useState({code:"sms-",name:"",description:"",messages:"1000",price:"",currency:"ILS",isActive:true});
  const fmt = (v:unknown) => new Intl.NumberFormat("ar",{maximumFractionDigits:2}).format(Number(v??0));
  const countText = (query:{isLoading:boolean;isError:boolean}, value:unknown) => query.isLoading ? "جارٍ التحميل…" : query.isError ? "—" : fmt(value);
  const stateLabel:Record<string,string>={pending:"بانتظار المراجعة",processing:"قيد المعالجة",provider_confirmed:"تم تأكيده من المزود",manual_confirmed:"تم شحن الرصيد",failed:"فشل / مرفوض",cancelled:"ملغي",approved:"تمت الموافقة",rejected:"مرفوض",reviewing:"قيد المراجعة"};
  const refresh = async () => { await Promise.all([utils.admin.listSmsPlans.invalidate(),utils.admin.listSmsPackageRequests.invalidate(),utils.admin.listSmsWalletSummaries.invalidate(),utils.admin.listSmsRechargeLedger.invalidate()]); };
  const createRecharge = trpc.admin.createSmsRechargeRequest.useMutation({onSuccess:async(data)=>{await refresh();setNote("");setRechargeIdempotencyKey("");setRechargeRequestFingerprint("");toast.success(data.status==="pending"?"تم إنشاء طلب شحن معلّق. لم يتغير الرصيد بعد.":"تم استرجاع طلب الشحن السابق؛ الحالة الحالية: "+data.status);},onError:e=>toast.error(e.message)});
  const confirmRecharge = trpc.admin.confirmSmsRecharge.useMutation({onSuccess:async(result)=>{await refresh();toast.success(result.replayed?"كان الشحن مؤكداً مسبقاً؛ لم تتم إضافة الرصيد مرة أخرى.":"تم تأكيد الشحن وتحديث المحفظة.");},onError:e=>toast.error(e.message)});
  const rejectRecharge = trpc.admin.rejectSmsRechargeRequest.useMutation({onSuccess:async()=>{await refresh();toast.success("تم رفض الطلب دون إضافة رصيد.");},onError:e=>toast.error(e.message)});
  const createPlan = trpc.admin.createSmsCreditPackage.useMutation({onSuccess:async()=>{await refresh();setNewPlan({code:"sms-",name:"",description:"",messages:"1000",price:"",currency:"ILS",isActive:true});toast.success("تم إنشاء حزمة SMS مستقلة.");},onError:e=>toast.error(e.message)});
  const updatePlan = trpc.admin.updateSmsCreditPackage.useMutation({onSuccess:async()=>{await refresh();toast.success("تم تحديث حزمة الرصيد.");},onError:e=>toast.error(e.message)});
  const reviewPackage = trpc.admin.reviewSmsPackageRequest.useMutation({onSuccess:async()=>{await refresh();toast.success("تمت معالجة طلب الحزمة وتحديث الرصيد.");},onError:e=>toast.error(e.message)});
  const pendingPackageCount=(packageRequests.data??[]).filter((x:any)=>x.request?.status==="pending").length;
  const priceLabel=(row:any)=>Number(row.priceAmount??0)>0?`${fmt(row.priceAmount)} ${row.currency==="ILS"?"₪":row.currency}`:"السعر غير مضبوط";
  return <section className="space-y-6">
    <Card className="border-[#F5B800]/25 bg-[#111823] shadow-panel"><CardContent className="p-5">
      <h2 className="text-lg font-extrabold text-white">محافظ رسائل SMS وحزم الرصيد</h2>
      <p className="mt-2 text-sm leading-7 text-slate-400">رصيد مدفوع دائم ومستقل عن الاشتراك. إنشاء الطلب لا يزيد الرصيد؛ الإضافة لا تتم إلا بتأكيد قاعدة البيانات.</p>
      <div className="mt-4 grid gap-3 sm:grid-cols-3"><div className="rounded-xl border border-white/8 p-3"><p className="text-xs text-slate-500">عدد محافظ أصحاب المولدات</p><p className="mt-1 text-xl font-extrabold text-white">{countText(wallets,wallets.data?.length)}</p></div><div className="rounded-xl border border-white/8 p-3"><p className="text-xs text-slate-500">حزم الرصيد المعرفة</p><p className="mt-1 text-xl font-extrabold text-white">{countText(plans,plans.data?.length)}</p></div><div className="rounded-xl border border-white/8 p-3"><p className="text-xs text-slate-500">طلبات الشراء المعلقة</p><p className="mt-1 text-xl font-extrabold text-amber-200">{countText(packageRequests,pendingPackageCount)}</p></div></div>
      <Button type="button" variant="outline" className="mt-4 border-white/15 text-white" onClick={()=>void refresh()}>تحديث بيانات المحفظة والطلبات</Button>
      {(wallets.isError||plans.isError||ledger.isError||packageRequests.isError)?<p role="alert" className="mt-3 text-sm text-rose-300">تعذر تحميل جزء من البيانات. تحقق من اتصال الإدارة ثم أعد التحديث.</p>:null}
    </CardContent></Card>
    <Card className="border-white/10 bg-[#111823] shadow-panel"><CardContent className="p-5">
      <h3 className="font-bold text-white">إنشاء طلب شحن يدوي</h3><p className="mt-1 text-xs leading-6 text-slate-400">هذه الخطوة تنشئ طلبًا معلقًا فقط ولا تمنح رصيدًا. التأكيد النهائي موجود أسفل هذه الصفحة.</p>
      <form className="mt-4 grid gap-3 md:grid-cols-2 xl:grid-cols-4" onSubmit={(event:FormEvent<HTMLFormElement>)=>{event.preventDefault();const form=new FormData(event.currentTarget);const owner=Number(form.get("tenantId"));const amount=Number(form.get("messages"));const reason=String(form.get("note")??"").trim();if(!owner||!Number.isInteger(amount)||amount<1||reason.length<3){toast.error("اختر صاحب المولد وأدخل كمية وملاحظة صحيحتين.");return;}const fingerprint=JSON.stringify({tenantId:owner,messages:amount,note:reason});const idempotencyKey=rechargeRequestFingerprint===fingerprint&&rechargeIdempotencyKey?rechargeIdempotencyKey:crypto.randomUUID();setRechargeIdempotencyKey(idempotencyKey);setRechargeRequestFingerprint(fingerprint);createRecharge.mutate({tenantId:owner,messages:amount,note:reason,idempotencyKey});}}>
        <label className="text-xs text-slate-400">صاحب المولد<select required name="tenantId" value={tenantId} onChange={e=>setTenantId(e.target.value)} className="mt-1 h-10 w-full rounded-xl border border-white/10 bg-[#0D1117] px-3 text-sm text-white"><option value="">اختر مساحة صاحب المولد</option>{(wallets.data??[]).map((row:any)=><option key={row.tenantId} value={row.tenantId}>{row.companyName||row.tenantName} — {row.ownerName||"مالك غير محدد"} · #{row.tenantId}</option>)}</select></label>
        <label className="text-xs text-slate-400">كمية الرصيد<Input required name="messages" type="number" min="1" max="100000000" value={messages} onChange={e=>setMessages(e.target.value)} className="mt-1"/></label>
        <label className="text-xs text-slate-400 md:col-span-2">الملاحظة / سبب الشحن<Input required name="note" minLength={3} maxLength={1000} value={note} onChange={e=>setNote(e.target.value)} placeholder="مثال: شحن بعد مراجعة إثبات الدفع" className="mt-1"/></label>
        <div className="md:col-span-2 xl:col-span-4"><Button disabled={createRecharge.isPending||!wallets.data?.length} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{createRecharge.isPending?"جارٍ إنشاء الطلب…":"إنشاء طلب شحن معلّق"}</Button></div>
      </form>
    </CardContent></Card>
    <Card className="border-white/10 bg-[#111823] shadow-panel"><CardContent className="p-5">
      <h3 className="font-bold text-white">كتالوج حزم الرصيد المستقلة</h3><p className="mt-1 text-xs leading-6 text-slate-400">السعر مطلوب عند الإنشاء. إذا كان سعر حزمة قديمة صفرًا فلا نعرضه باعتباره سعرًا مؤكدًا.</p>
      <form className="mt-4 grid gap-3 md:grid-cols-2 xl:grid-cols-4" onSubmit={(event:FormEvent<HTMLFormElement>)=>{event.preventDefault();const form=new FormData(event.currentTarget);const code=String(form.get("code")??"").trim(),name=String(form.get("name")??"").trim(),qty=Number(form.get("messages")),rawPrice=String(form.get("price")??"").trim(),currency=String(form.get("currency")??"").trim().toUpperCase();if(code.length<2||name.length<2||!Number.isInteger(qty)||qty<1||rawPrice===""||!Number.isFinite(Number(rawPrice))||Number(rawPrice)<0||currency.length!==3){toast.error("أكمل رمز الحزمة واسمها والكمية والسعر والعملة.");return;}createPlan.mutate({code,name,description:String(form.get("description")??""),messages:qty,price:Number(rawPrice),currency,isActive:form.get("isActive")==="on"});}}>
        <label className="text-xs text-slate-400">الرمز الداخلي<Input required name="code" minLength={2} maxLength={80} value={newPlan.code} onChange={e=>setNewPlan(v=>({...v,code:e.target.value}))} className="mt-1" dir="ltr"/></label>
        <label className="text-xs text-slate-400">اسم الحزمة<Input required name="name" minLength={2} maxLength={160} value={newPlan.name} onChange={e=>setNewPlan(v=>({...v,name:e.target.value}))} className="mt-1"/></label>
        <label className="text-xs text-slate-400">عدد الرسائل<Input required name="messages" type="number" min="1" max="100000000" value={newPlan.messages} onChange={e=>setNewPlan(v=>({...v,messages:e.target.value}))} className="mt-1"/></label>
        <label className="text-xs text-slate-400">السعر<Input required name="price" type="number" min="0" step="0.01" value={newPlan.price} onChange={e=>setNewPlan(v=>({...v,price:e.target.value}))} placeholder="أدخل السعر المعتمد" className="mt-1"/></label>
        <label className="text-xs text-slate-400">العملة<Input required name="currency" minLength={3} maxLength={3} value={newPlan.currency} onChange={e=>setNewPlan(v=>({...v,currency:e.target.value.toUpperCase()}))} className="mt-1" dir="ltr"/></label>
        <label className="text-xs text-slate-400 md:col-span-2">الوصف<Input name="description" maxLength={1000} value={newPlan.description} onChange={e=>setNewPlan(v=>({...v,description:e.target.value}))} className="mt-1"/></label>
        <label className="flex items-center gap-2 text-xs text-slate-400"><input name="isActive" type="checkbox" checked={newPlan.isActive} onChange={e=>setNewPlan(v=>({...v,isActive:e.target.checked}))} className="accent-[#F5B800]"/>تفعيل الحزمة للبيع</label>
        <div className="md:col-span-2 xl:col-span-4"><Button disabled={createPlan.isPending} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{createPlan.isPending?"جارٍ الإنشاء…":"إنشاء حزمة رصيد"}</Button></div>
      </form>
      <div className="mt-5 space-y-3">{(plans.data??[]).map((plan:any)=><form key={plan.id} className="grid gap-3 rounded-xl border border-white/8 bg-white/[.02] p-3 md:grid-cols-2 xl:grid-cols-7" onSubmit={(event:FormEvent<HTMLFormElement>)=>{event.preventDefault();const form=new FormData(event.currentTarget);const rawPrice=String(form.get("price")??"").trim();const currency=String(form.get("currency")??"").trim().toUpperCase();const qty=Number(form.get("messages"));if(!String(form.get("name")??"").trim()||!Number.isInteger(qty)||qty<1||(rawPrice!==""&&(!Number.isFinite(Number(rawPrice))||Number(rawPrice)<0))||currency.length!==3){toast.error("تحقق من اسم الحزمة والكمية والسعر والعملة.");return;}updatePlan.mutate({id:plan.id,name:String(form.get("name")).trim(),description:String(form.get("description")??""),messages:qty,...(rawPrice===""?{}:{price:Number(rawPrice)}),currency,isActive:form.get("isActive")==="on"});}}>
        <div className="text-xs text-slate-400"><p className="mb-1">الرمز</p><strong className="text-white">{plan.code}</strong><p className="mt-1">{fmt(plan.includedMessages)} رسالة</p></div>
        <label className="text-xs text-slate-400">الاسم<Input required name="name" defaultValue={plan.name} className="mt-1"/></label>
        <label className="text-xs text-slate-400">الكمية<Input required name="messages" type="number" min="1" defaultValue={plan.includedMessages} className="mt-1"/></label>
        <label className="text-xs text-slate-400">السعر (اتركه فارغاً للإبقاء على السعر الحالي)<Input name="price" type="number" min="0" step="0.01" defaultValue={Number(plan.priceAmount)>0?String(plan.priceAmount):""} placeholder="السعر غير مضبوط" className="mt-1"/></label>
        <label className="text-xs text-slate-400">العملة<Input required name="currency" minLength={3} maxLength={3} defaultValue={plan.currency||"ILS"} className="mt-1" dir="ltr"/></label>
        <label className="text-xs text-slate-400">الوصف<Input name="description" defaultValue={plan.description??""} className="mt-1"/></label>
        <div className="flex items-center justify-between gap-2"><label className="flex items-center gap-2 text-xs text-slate-400"><input name="isActive" type="checkbox" defaultChecked={Boolean(plan.isActive)} className="accent-[#F5B800]"/>مفعلة</label><Button type="submit" size="sm" disabled={updatePlan.isPending}>حفظ</Button></div>
        <p className="xl:col-span-7 text-xs text-slate-500">السعر: {priceLabel(plan)} · {plan.isActive?"الحزمة مفعلة":"الحزمة معطلة"}</p>
      </form>)}</div>
    </CardContent></Card>
    <Card className="border-white/10 bg-[#111823] shadow-panel"><CardContent className="p-5">
      <h3 className="font-bold text-white">طلبات شراء الحزم</h3><div className="mt-4 space-y-3">{(packageRequests.data??[]).map((item:any)=>{const r=item.request;return <div key={r.id} className="rounded-xl border border-white/8 p-4"><div className="flex flex-wrap items-start justify-between gap-3"><div><p className="font-bold text-white">{item.companyName||item.tenantName||"صاحب مولد"} · {r.packageName||"حزمة SMS"}</p><p className="mt-1 text-xs text-slate-400">{fmt(r.requestedMessages)} رسالة · {Number(r.requestedPrice)>0?`${fmt(r.requestedPrice)} ${r.currency}`:"السعر غير مضبوط"} · {new Date(r.createdAt).toLocaleString("ar")}</p><p className="mt-1 text-xs text-slate-400">الحالة: {stateLabel[r.status]??r.status} · المعتمد: {fmt(r.approvedMessages)} رسالة · مقدم الطلب: {item.ownerName}</p>{r.note?<p className="mt-1 text-xs text-slate-500">ملاحظة: {r.note}</p>:null}</div>
      {r.status==="pending"?<div className="flex gap-2"><Button type="button" size="sm" disabled={reviewPackage.isPending} onClick={()=>{const qty=Number(r.requestedMessages);if(window.confirm(`تأكيد الموافقة وشحن ${qty} رسالة إلى محفظة هذا المولد؟`))reviewPackage.mutate({id:r.id,status:"approved",approvedMessages:qty,note:"تمت الموافقة والشحن من لوحة الإدارة."});}}>موافقة وشحن</Button><Button type="button" size="sm" variant="outline" disabled={reviewPackage.isPending} onClick={()=>{if(window.confirm("رفض الطلب؟ لن يضاف أي رصيد."))reviewPackage.mutate({id:r.id,status:"rejected",approvedMessages:0,note:"تم رفض الطلب من إدارة المنصة."});}}>رفض</Button></div>:null}</div></div>})}{!packageRequests.data?.length?<p className="py-6 text-center text-sm text-slate-500">لا توجد طلبات شراء حتى الآن.</p>:null}</div>
    </CardContent></Card>
    <Card className="border-white/10 bg-[#111823] shadow-panel"><CardContent className="p-5">
      <h3 className="font-bold text-white">سجل الشحن والتأكيد الإداري</h3><p className="mt-1 text-xs leading-6 text-slate-400">كل سجل معلّق يتطلب قراراً ثانياً صريحاً. إعادة محاولة سجل نهائي لا يجب أن تضاعف الرصيد.</p><div className="mt-4 space-y-3">{(ledger.data??[]).map((row:any)=><div key={row.id} className="rounded-xl border border-white/8 p-4"><div className="flex flex-wrap items-start justify-between gap-3"><div><p className="font-bold text-white">{row.companyName||row.tenantName} · #{row.tenantId}</p><p className="mt-1 text-xs text-slate-400">المطلوب: {fmt(row.requestedMessages)} · المضاف فعلياً: {fmt(row.creditedMessages)} · {stateLabel[row.status]??row.status}</p><p className="mt-1 text-xs text-slate-500">الإنشاء: {new Date(row.createdAt).toLocaleString("ar")} · التأكيد: {row.confirmedAt?new Date(row.confirmedAt).toLocaleString("ar"):"—"}</p><p className="mt-1 text-xs text-slate-500">مرجع المزود: {row.providerReference||"—"} · ملاحظة: {row.note||row.failureReason||"—"}</p></div>
      {row.status==="pending"?<div className="flex min-w-[250px] flex-col gap-2 sm:flex-row"><Input aria-label="كمية الرسائل التي ستشحن" type="number" min="1" max={Number(row.requestedMessages)} value={creditAmounts[row.id]??String(row.requestedMessages)} onChange={e=>setCreditAmounts(v=>({...v,[row.id]:e.target.value}))} className="w-32"/><Button type="button" size="sm" disabled={confirmRecharge.isPending} onClick={()=>{const qty=Number(creditAmounts[row.id]??row.requestedMessages);if(!Number.isInteger(qty)||qty<1||qty>Number(row.requestedMessages)){toast.error(`كمية الشحن يجب أن تكون بين 1 و${fmt(row.requestedMessages)} رسالة.`);return;}if(window.confirm(`هذه الخطوة ستضيف ${qty} رسالة فعلياً إلى المحفظة. هل تؤكد الشحن؟`))confirmRecharge.mutate({ledgerId:row.id,creditedMessages:qty});}}>تأكيد الشحن</Button><Button type="button" size="sm" variant="outline" disabled={rejectRecharge.isPending} onClick={()=>{const reason=window.prompt("أدخل سبب رفض طلب الشحن");if(reason&&reason.trim().length>=3&&window.confirm("تأكيد رفض الشحن دون إضافة رصيد؟"))rejectRecharge.mutate({ledgerId:row.id,reason:reason.trim()});}}>رفض الطلب</Button></div>:null}</div></div>)}</div>
    </CardContent></Card>
    <Card className="border-white/10 bg-[#111823] shadow-panel"><CardContent className="p-5"><h3 className="font-bold text-white">ملخص المحافظ</h3><div className="mt-4 overflow-x-auto"><table className="w-full min-w-[760px] text-right text-sm"><thead><tr className="border-b border-white/10 text-xs text-slate-500"><th className="p-3">صاحب المولد</th><th className="p-3">الرصيد المشحون</th><th className="p-3">الاستهلاك</th><th className="p-3">المتبقي</th><th className="p-3">حد المزود شهرياً</th><th className="p-3">استهلاك المزود</th></tr></thead><tbody>{(wallets.data??[]).map((row:any)=><tr key={row.tenantId} className="border-b border-white/5"><td className="p-3"><strong className="text-white">{row.companyName||row.tenantName}</strong><p className="text-xs text-slate-500">{row.ownerName} · #{row.tenantId}</p></td><td className="p-3">{fmt(row.totalCredited)}</td><td className="p-3">{fmt(row.usedSegments)}</td><td className="p-3 font-bold text-emerald-300">{fmt(row.remainingMessages)}</td><td className="p-3">{Number(row.providerMonthlyLimit)>0?fmt(row.providerMonthlyLimit):"غير مضبوط"}</td><td className="p-3">{fmt(row.providerMonthlyUsed)}</td></tr>)}</tbody></table></div></CardContent></Card>
  </section>;
}

export function PublicPlanVisibilityPanel() {
  const utils=trpc.useUtils();
  const config=trpc.admin.platformConfiguration.useQuery();
  const save=trpc.admin.savePlatformSetting.useMutation({onSuccess:async()=>{await utils.admin.platformConfiguration.invalidate();await utils.powerhub.publicPackageCatalog.invalidate();toast.success("تم تحديث ظهور الباقات العامة.");},onError:e=>toast.error(e.message)});
  const setting=config.data?.settings.find((row:any)=>row.settingKey==="public_plan_visibility");
  const value=setting?.value&&typeof setting.value==="object"&&!Array.isArray(setting.value)?setting.value as Record<string,unknown>:{};
  const show=typeof value.showPlans==="boolean"?value.showPlans:true;
  const loaded=!config.isLoading&&!config.isError;
  return <Card className="border-white/10 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">ظهور باقات الاشتراك للزوار</h2><p className="mt-1 text-sm leading-6 text-slate-400">يتحكم الإعداد في رابط الباقات وقسمها للزوار جميعاً، ولا يخفي ميزات المنصة أو التواصل أو تسجيل الدخول.</p><div className="mt-4 flex flex-wrap items-center justify-between gap-3 rounded-xl border border-white/8 p-4"><div><Badge className={show?"bg-emerald-400/10 text-emerald-300":"bg-amber-300/10 text-amber-200"}>{show?"الباقات ظاهرة":"الباقات مخفية"}</Badge><p className="mt-2 text-xs text-slate-500">{config.isError?"تعذر تحميل الحالة؛ تم إيقاف التغيير احترازياً.":show?"يمكن للزوار مشاهدة الباقات.":"بقية أقسام الصفحة العامة تبقى ظاهرة."}</p></div><Button type="button" disabled={!loaded||save.isPending} onClick={()=>{const next=!show;if(window.confirm(next?"تأكيد إظهار الباقات لجميع الزوار؟":"تأكيد إخفاء الباقات عن جميع الزوار؟"))save.mutate({settingKey:"public_plan_visibility",isEnabled:true,message:"إعداد التحكم في عرض باقات الاشتراك للزوار.",value:{showPlans:next}});}} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{save.isPending?"جارٍ الحفظ…":show?"إخفاء الباقات عن الزوار":"إظهار الباقات للزوار"}</Button></div></CardContent></Card>;
}

export function OwnerUsageQuickActionsPanel() {
  const utils = trpc.useUtils(); const owners = trpc.admin.listOwners.useQuery(); const branches = trpc.admin.listTenantBranchSettings.useQuery(); const sms = trpc.admin.listTweetSmsAccounts.useQuery(); const configuration = trpc.admin.platformConfiguration.useQuery();
  const [expanded, setExpanded] = useState<number | null>(null); const [message, setMessage] = useState("");
  const upgrade = trpc.admin.quickUpgradeOwnerPlan.useMutation({ onSuccess: () => { void utils.admin.listOwners.invalidate(); void utils.admin.advancedDashboard.invalidate(); void utils.admin.operationalMonitoring.invalidate(); toast.success("تمت ترقية باقة صاحب المولد وتسجيل العملية."); }, onError: (error) => toast.error(error.message) });
  const alert = trpc.admin.sendOwnerUsageAlert.useMutation({ onSuccess: () => { setExpanded(null); setMessage(""); toast.success("تم إرسال تنبيه استخدام صاحب المولد."); }, onError: (error) => toast.error(error.message) });
  const saveLimit = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); void utils.admin.listOwners.invalidate(); toast.success("تم حفظ حد المشتركين الفردي."); }, onError: (error) => toast.error(error.message) });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "owner_limit_overrides"); const currentValue = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {}; const overrides = (currentValue.overrides && typeof currentValue.overrides === "object" && !Array.isArray(currentValue.overrides) ? currentValue.overrides : {}) as Record<string, Record<string, unknown>>;
  const branchByTenant = new Map((branches.data ?? []).map((item: any) => [item.tenantId, item])); const smsByTenant = new Map((sms.data ?? []).map((item: any) => [item.tenantId, item]));
  const catalogSetting = configuration.data?.settings.find((item) => item.settingKey === "subscription_package_catalog"); const catalogValue = catalogSetting?.value && typeof catalogSetting.value === "object" && !Array.isArray(catalogSetting.value) ? catalogSetting.value as Record<string, unknown> : {}; const catalogPackages = Array.isArray(catalogValue.packages) ? catalogValue.packages.filter((pkg): pkg is Record<string, unknown> => Boolean(pkg && typeof pkg === "object" && !Array.isArray(pkg) && typeof pkg.code === "string" && pkg.active !== false)) : []; const packageByCode = new Map(catalogPackages.map((pkg) => [String(pkg.code), pkg]));
  const rows = (owners.data ?? []).map((owner: any) => { const branch = branchByTenant.get(owner.tenant.id); const smsAccount = smsByTenant.get(owner.tenant.id); const packageConfig = packageByCode.get(String(owner.subscription?.packageCode)); const limit = Number(overrides[String(owner.tenant.id)]?.subscriberLimit ?? packageConfig?.includedSubscribers ?? 0); const subscriber = limit ? Math.min(100, Math.round(Number(owner.subscribers?.total ?? 0) / limit * 100)) : 0; const branchLimit = Number(branch?.maxBranchesOverride ?? packageConfig?.branches ?? 0); const branchPercent = branchLimit ? Math.min(100, Math.round(Number(branch?.currentBranchCount ?? 0) / branchLimit * 100)) : 0; const smsPercent = Number(smsAccount?.monthlyLimit ?? 0) ? Math.min(100, Math.round(Number(smsAccount?.usedThisMonth ?? 0) / Number(smsAccount.monthlyLimit) * 100)) : 0; return { owner, limit, priority: Math.max(subscriber, branchPercent, smsPercent) }; }).filter((row) => row.priority >= 80).sort((a, b) => b.priority - a.priority);
  return <Card className="border-rose-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div><h2 className="font-bold text-white">إجراءات سريعة للحدود والباقات</h2><p className="mt-1 text-sm leading-6 text-slate-400">تظهر للمالكين المتجاوزين 80%. يمكنك ترقية الباقة أو تعديل حد المشتركين وإرسال تنبيه مخصص فوراً.</p></div><div className="mt-5 space-y-3">{rows.map(({ owner, limit, priority }) => { const tenantId = owner.tenant.id; const plan = String(owner.subscription?.packageCode ?? ""); const currentIndex = catalogPackages.findIndex((pkg) => String(pkg.code) === plan); const nextPlan = currentIndex >= 0 ? String(catalogPackages[currentIndex + 1]?.code ?? "") : ""; const currentOverride = overrides[String(tenantId)] ?? {}; return <div key={tenantId} className="rounded-2xl border border-white/8 bg-white/[.02] p-4"><div className="flex flex-col gap-3 xl:flex-row xl:items-center xl:justify-between"><div><p className="font-bold text-white">{owner.owner?.fullName ?? owner.tenant.name}</p><p className="mt-1 text-xs text-slate-500">{owner.tenant.name} · استهلاك أعلى {priority}% · باقة {plan}</p></div><div className="flex flex-wrap gap-2">{nextPlan ? <Button size="sm" disabled={upgrade.isPending} onClick={() => upgrade.mutate({ tenantId, packageCode: nextPlan, note: `ترقية سريعة من تقرير الاستهلاك (${priority}%).` })} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">ترقية إلى {nextPlan}</Button> : <Badge className="bg-sky-400/10 text-sky-300">أعلى باقة</Badge>}<Button size="sm" variant="outline" onClick={() => { setExpanded(expanded === tenantId ? null : tenantId); setMessage(`تنبيه: وصلت نسبة استهلاكك إلى ${priority}%. يرجى مراجعة حدود الباقة أو طلب ترقية.`); }} className="border-rose-400/30 text-rose-200 hover:bg-rose-400/10 hover:text-rose-100">إرسال تنبيه</Button></div></div><form className="mt-3 flex flex-wrap items-end gap-2 rounded-xl border border-white/8 bg-black/10 p-3" onSubmit={(event) => { event.preventDefault(); const value = Number(new FormData(event.currentTarget).get("limit")); const nextOverrides = { ...overrides, [String(tenantId)]: { ...currentOverride, subscriberLimit: value } }; saveLimit.mutate({ settingKey: "owner_limit_overrides", isEnabled: true, value: { overrides: nextOverrides } }); }}><label className="text-xs text-slate-400">حد المشتركين الفردي<Input name="limit" type="number" min="0" max="100000" defaultValue={limit} className={`${inputClass} mt-1 w-40`} /></label><Button size="sm" type="submit" disabled={saveLimit.isPending} className="bg-sky-500 text-white hover:bg-sky-400">زيادة/حفظ الحد</Button></form>{expanded === tenantId && <form className="mt-3 flex flex-col gap-2 rounded-xl border border-rose-400/20 bg-rose-400/[.04] p-3" onSubmit={(event) => { event.preventDefault(); alert.mutate({ tenantId, usagePercent: priority, message }); }}><textarea required minLength={5} maxLength={1200} value={message} onChange={(event) => setMessage(event.target.value)} className="min-h-20 rounded-xl border border-white/10 bg-black/20 p-3 text-sm text-white outline-none focus:border-rose-300" /><div className="flex gap-2"><Button size="sm" disabled={alert.isPending} className="bg-rose-300 font-bold text-[#0D1117] hover:bg-rose-200">{alert.isPending ? "جارٍ الإرسال…" : "تأكيد إرسال التنبيه"}</Button><Button size="sm" type="button" variant="outline" onClick={() => setExpanded(null)} className="border-white/10 text-white hover:bg-white/5 hover:text-white">إلغاء</Button></div></form>}</div>; })}{!rows.length && <p className="rounded-xl border border-dashed border-white/10 py-8 text-center text-sm text-slate-500">لا يوجد مالكون تجاوزوا 80% حالياً.</p>}</div></CardContent></Card>;
}

export function OwnerManualLimitOverridesPanel() {
  const utils = trpc.useUtils();
  const owners = trpc.admin.listOwners.useQuery();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ حدود صاحب المولد."); }, onError: (error) => toast.error(error.message) });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "owner_limit_overrides");
  const value = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {};
  const overrides = value.overrides && typeof value.overrides === "object" && !Array.isArray(value.overrides) ? value.overrides as Record<string, Record<string, unknown>> : {};
  return <Card className="border-sky-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div><h2 className="font-bold text-white">استثناءات الحدود لكل صاحب مولد</h2><p className="mt-1 max-w-3xl text-sm leading-7 text-slate-400">اترك حقول العدد فارغة لتطبيق حد الباقة. يمكنك كذلك قصر أنواع الحسابات الفرعية لكل مالك دون تجاوز السياسة العامة للمنصة.</p></div><div className="mt-5 space-y-3">{(owners.data ?? []).map((owner) => { const current = overrides[String(owner.tenant.id)] ?? {}; const allowedRoles = Array.isArray(current.allowedRoles) ? current.allowedRoles.filter((role): role is string => typeof role === "string") : []; return <form key={owner.tenant.id} className="grid gap-3 rounded-2xl border border-white/8 bg-white/[.02] p-4 lg:grid-cols-[1.2fr_.7fr_.7fr_.7fr_.7fr_1.1fr_auto] lg:items-end" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); const subaccount = String(form.get("subaccountLimit") || "").trim(); const subscriber = String(form.get("subscriberLimit") || "").trim(); const useCustomRoles = form.get("useCustomRoles") === "on"; const nextOverrides = { ...overrides }; const fieldUser = String(form.get("fieldUserLimit") || "").trim(); const branchLimit = String(form.get("branchLimit") || "").trim(); const next = { ...(subaccount ? { subaccountLimit: Number(subaccount) } : {}), ...(fieldUser ? { fieldUserLimit: Number(fieldUser) } : {}), ...(subscriber ? { subscriberLimit: Number(subscriber) } : {}), ...(branchLimit ? { branchLimit: Number(branchLimit) } : {}), ...(useCustomRoles ? { allowedRoles: form.getAll("role").map(String) } : {}) }; if (Object.keys(next).length) nextOverrides[String(owner.tenant.id)] = next; else delete nextOverrides[String(owner.tenant.id)]; save.mutate({ settingKey: "owner_limit_overrides", isEnabled: true, value: { overrides: nextOverrides } }); }}><div><p className="font-bold text-white">{owner.owner?.fullName ?? owner.tenant.name}</p><p className="mt-1 text-xs text-slate-500">{owner.tenant.name} · باقة {owner.subscription?.packageCode}</p></div><label><span className="mb-1 block text-xs text-slate-500">حد الحسابات الفرعية</span><Input name="subaccountLimit" type="number" min="0" max="999" placeholder="حد الباقة" defaultValue={typeof current.subaccountLimit === "number" ? current.subaccountLimit : ""} className={inputClass} /></label><label><span className="mb-1 block text-xs text-slate-500">حد مستخدمي التطبيق الميداني</span><Input name="fieldUserLimit" type="number" min="0" max="999" placeholder="حد الباقة" defaultValue={typeof current.fieldUserLimit === "number" ? current.fieldUserLimit : ""} className={inputClass} /></label><label><span className="mb-1 block text-xs text-slate-500">حد الأفرع</span><Input name="branchLimit" type="number" min="0" max="999" placeholder="حد الباقة" defaultValue={typeof current.branchLimit === "number" ? current.branchLimit : ""} className={inputClass} /></label><label><span className="mb-1 block text-xs text-slate-500">حد المشتركين</span><Input name="subscriberLimit" type="number" min="0" max="100000" placeholder="حد الباقة" defaultValue={typeof current.subscriberLimit === "number" ? current.subscriberLimit : ""} className={inputClass} /></label><div><label className="flex items-center gap-2 text-xs text-slate-300"><input name="useCustomRoles" type="checkbox" defaultChecked={allowedRoles.length > 0} className="accent-[#F5B800]" />تخصيص أنواع الحسابات</label><select name="role" multiple defaultValue={allowedRoles} className={inputClass + " mt-2 h-24"}>{ownerSubaccountRoleOptions.map((role) => <option key={role.id} value={role.id}>{role.label}</option>)}</select></div><Button disabled={save.isPending} size="sm" className="bg-sky-500 font-bold text-white hover:bg-sky-400">حفظ الاستثناء</Button></form>; })}{!(owners.data ?? []).length && <p className="py-10 text-center text-sm text-slate-500">لا يوجد أصحاب مولدات بعد.</p>}</div></CardContent></Card>;
}

export function SubscriberPortalLogoFeaturePanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const saveFeature = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم تحديث الإتاحة العامة لشعار بوابة الاستعلام."); }, onError: (error) => toast.error(error.message) });
  const owners = trpc.admin.listOwners.useQuery();
  const entitlements = (trpc.admin as any).listTenantFeatureEntitlements.useQuery();
  const setEntitlement = (trpc.admin as any).setTenantFeatureEntitlement.useMutation({
    onSuccess: () => { void (utils.admin as any).listTenantFeatureEntitlements.invalidate(); toast.success("تم تحديث إتاحة شعار بوابة الاستعلام."); },
    onError: (error: any) => toast.error(error.message),
  });
  const feature = configuration.data?.settings.find((item) => item.settingKey === "subscriber_portal_logo");
  const catalog = configuration.data?.settings.find((item) => item.settingKey === "subscription_package_catalog");
  const packages = Array.isArray((catalog?.value as any)?.packages) ? (catalog?.value as any).packages as Array<Record<string, unknown>> : [];
  const policyFor = (code: string | null | undefined) => {
    const row = packages.find((item) => item.code === code);
    return String(row?.logoPolicy ?? "not_included");
  };
  return <Card className="border-[#F5B800]/25 bg-[#111823] shadow-panel">
    <CardContent className="p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div><h2 className="font-bold text-white">شعار بوابة الاستعلام — التحكم الإداري</h2><p className="mt-1 max-w-4xl text-sm leading-7 text-slate-400">يمكن لآدمن المنصة إيقاف الميزة بالكامل، وتحديد سياسة الشعار لكل باقة من نظام الباقات، ثم تفعيل الإضافة أو إخفائها لحساب صاحب مولد محدد.</p></div>
        <Badge className={feature?.isEnabled ? "w-fit bg-emerald-400/10 text-emerald-300" : "w-fit bg-amber-400/10 text-amber-300"}>{feature?.isEnabled ? "الميزة متاحة على المنصة" : "الميزة مخفية على المنصة"}</Badge>
      </div>
      <form className="mt-5 rounded-2xl border border-[#F5B800]/20 bg-[#F5B800]/[.04] p-4" onSubmit={(event) => { event.preventDefault(); const form = new FormData(event.currentTarget); saveFeature.mutate({ settingKey: "subscriber_portal_logo", isEnabled: form.get("enabled") === "on", message: "إتاحة شعار صاحب المولد في صفحة الاستعلامات العامة.", value: { feature: "subscriber_portal_logo" } }); }}>
        <div className="flex items-center justify-between gap-4"><div><p className="font-bold text-white">الإتاحة العامة للميزة</p><p className="mt-1 text-xs leading-5 text-slate-400">عند الإيقاف تختفي الميزة عن جميع الباقات والحسابات حتى لو كانت سياسة الباقة تسمح بها.</p></div><input defaultChecked={feature?.isEnabled ?? false} name="enabled" type="checkbox" className="h-5 w-5 accent-[#F5B800]" /></div>
        <Button disabled={saveFeature.isPending} className="mt-4 bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{saveFeature.isPending ? "جارٍ الحفظ…" : "حفظ الإتاحة العامة"}</Button>
      </form>
      <div className="mt-5 rounded-2xl border border-white/8 bg-white/[.02] p-4 text-sm text-slate-300">
        <p className="font-bold text-white">سياسة الباقات الحالية</p>
        <div className="mt-3 grid gap-2 sm:grid-cols-3">{packages.map((item) => <div key={String(item.code)} className="rounded-xl border border-white/8 p-3"><p className="font-bold text-white">{String(item.name ?? item.code)}</p><p className="mt-1 text-xs text-slate-500">{String(item.code)} · {item.logoPolicy === "included" ? "مشمولة" : item.logoPolicy === "addon" ? "إضافة" : "مخفية"}</p></div>)}</div>
      </div>
      <div className="mt-5 space-y-3">{(owners.data ?? []).map((row: any) => {
        const plan = row.subscription?.packageCode ?? row.subscription?.packageCode ?? row.tenant?.packageCode;
        const policy = policyFor(plan);
        const currentlyEnabled = Boolean((entitlements.data ?? []).find((item: any) => item.tenantId === row.tenant.id && item.featureKey === "subscriber_portal_logo")?.isEnabled);
        const usable = feature?.isEnabled && policy !== "not_included";
        return <div key={row.tenant.id} className="grid gap-3 rounded-2xl border border-white/8 bg-white/[.02] p-4 lg:grid-cols-[1.4fr_.7fr_.7fr_auto] lg:items-center">
          <div><p className="font-bold text-white">{row.owner?.fullName ?? row.tenant.name}</p><p className="mt-1 text-xs text-slate-500">{row.tenant.name} · {plan ?? "—"} · سياسة الشعار: {policy === "included" ? "مشمولة" : policy === "addon" ? "إضافة" : "مخفية"}</p></div>
          <Badge className={usable ? "bg-emerald-400/10 text-emerald-300" : "bg-white/5 text-slate-500"}>{usable ? (policy === "addon" ? "إضافة متاحة" : "مشمولة") : "غير متاحة"}</Badge>
          <Badge className={currentlyEnabled ? "bg-sky-400/10 text-sky-300" : "bg-white/5 text-slate-500"}>{currentlyEnabled ? "مفعلة للحساب" : "غير مفعلة للحساب"}</Badge>
          <Button size="sm" disabled={!usable || setEntitlement.isPending} onClick={() => setEntitlement.mutate({ tenantId: row.tenant.id, featureKey: "subscriber_portal_logo", isEnabled: !currentlyEnabled })} className="bg-white/8 text-white hover:bg-white/12">{currentlyEnabled ? "إخفاء الشعار" : "تفعيل الشعار"}</Button>
        </div>;
      })}</div>
    </CardContent>
  </Card>;
}
export function PaymentDocumentationFeaturePanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const owners = trpc.admin.listOwners.useQuery();
  const entitlements = (trpc.admin as any).listTenantFeatureEntitlements.useQuery();
  const saveFeature = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم تحديث الإتاحة العامة لتوثيق الدفع."); }, onError: (error) => toast.error(error.message) });
  const setEntitlement = (trpc.admin as any).setTenantFeatureEntitlement.useMutation({
    onSuccess: () => { void (utils.admin as any).listTenantFeatureEntitlements.invalidate(); toast.success("تم تحديث إتاحة توثيق الدفع لصاحب المولد."); },
    onError: (error: any) => toast.error(error.message),
  });
  const feature = configuration.data?.settings.find((item) => item.settingKey === "payment_documentation");
  const catalog = configuration.data?.settings.find((item) => item.settingKey === "subscription_package_catalog");
  const packages = Array.isArray((catalog?.value as any)?.packages) ? (catalog?.value as any).packages as Array<Record<string, unknown>> : [];
  const policyFor = (code: string | null | undefined) => String(packages.find((item) => item.code === code)?.paymentDocumentationPolicy ?? "not_included");
  return <Card className="border-[#F5B800]/25 bg-[#111823] shadow-panel">
    <CardContent className="p-5">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div><h2 className="font-bold text-white">توثيق الدفع الإلكتروني — التحكم الإداري</h2><p className="mt-1 max-w-4xl text-sm leading-7 text-slate-400">تحكم مركزي بالميزة، سياسة توفرها في الباقات، ثم تفعيلها أو إيقافها لكل صاحب مولد بشكل مستقل.</p></div>
        <Badge className={feature?.isEnabled ? "w-fit bg-emerald-400/10 text-emerald-300" : "w-fit bg-amber-400/10 text-amber-300"}>{feature?.isEnabled ? "الميزة متاحة على المنصة" : "الميزة متوقفة على المنصة"}</Badge>
      </div>
      <form className="mt-5 rounded-2xl border border-[#F5B800]/20 bg-[#F5B800]/[.04] p-4" onSubmit={(event) => { event.preventDefault(); const form = new FormData(event.currentTarget); saveFeature.mutate({ settingKey: "payment_documentation", isEnabled: form.get("enabled") === "on", message: "إتاحة توثيق الدفع الإلكتروني لأصحاب المولدات.", value: { feature: "payment_documentation" } }); }}>
        <div className="flex items-center justify-between gap-4"><div><p className="font-bold text-white">الإتاحة العامة للميزة</p><p className="mt-1 text-xs leading-5 text-slate-400">عند الإيقاف تُحجب الميزة عن جميع أصحاب المولدات، حتى لو كانت مشمولة في الباقة.</p></div><input defaultChecked={feature?.isEnabled ?? false} name="enabled" type="checkbox" className="h-5 w-5 accent-[#F5B800]" /></div>
        <Button disabled={saveFeature.isPending} className="mt-4 bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{saveFeature.isPending ? "جارٍ الحفظ…" : "حفظ الإتاحة العامة"}</Button>
      </form>
      <div className="mt-5 rounded-2xl border border-white/8 bg-white/[.02] p-4 text-sm text-slate-300">
        <p className="font-bold text-white">سياسة الباقات الحالية</p>
        <div className="mt-3 grid gap-2 sm:grid-cols-3">{packages.map((item) => { const policy=String(item.paymentDocumentationPolicy ?? "not_included"); return <div key={String(item.code)} className="rounded-xl border border-white/8 p-3"><p className="font-bold text-white">{String(item.name ?? item.code)}</p><p className="mt-1 text-xs text-slate-500">{String(item.code)} · {policy === "included" ? "مشمولة" : policy === "addon" ? "إضافة" : "غير متاحة"}</p></div>; })}</div>
      </div>
      <div className="mt-5 space-y-3">{(owners.data ?? []).map((row: any) => {
        const plan = row.subscription?.packageCode ?? row.tenant?.packageCode;
        const policy = policyFor(plan);
        const currentlyEnabled = Boolean((entitlements.data ?? []).find((item: any) => item.tenantId === row.tenant.id && item.featureKey === "payment_documentation")?.isEnabled);
        const usable = Boolean(feature?.isEnabled) && policy !== "not_included";
        return <div key={row.tenant.id} className="grid gap-3 rounded-2xl border border-white/8 bg-white/[.02] p-4 lg:grid-cols-[1.4fr_.7fr_.7fr_auto] lg:items-center">
          <div><p className="font-bold text-white">{row.owner?.fullName ?? row.tenant.name}</p><p className="mt-1 text-xs text-slate-500">{row.tenant.name} · {plan ?? "—"} · سياسة توثيق الدفع: {policy === "included" ? "مشمولة" : policy === "addon" ? "إضافة" : "غير متاحة"}</p></div>
          <Badge className={usable ? "bg-emerald-400/10 text-emerald-300" : "bg-white/5 text-slate-500"}>{usable ? (policy === "addon" ? "إضافة متاحة" : "مشمولة") : "غير متاحة"}</Badge>
          <Badge className={currentlyEnabled ? "bg-sky-400/10 text-sky-300" : "bg-white/5 text-slate-500"}>{currentlyEnabled ? "مفعلة للحساب" : "غير مفعلة للحساب"}</Badge>
          <Button size="sm" disabled={!usable || setEntitlement.isPending} onClick={() => setEntitlement.mutate({ tenantId: row.tenant.id, featureKey: "payment_documentation", isEnabled: !currentlyEnabled })} className="bg-white/8 text-white hover:bg-white/12">{currentlyEnabled ? "إيقاف التوثيق" : "تفعيل التوثيق"}</Button>
        </div>;
      })}</div>
    </CardContent>
  </Card>;
}


export function OwnerSubaccountPolicyPanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ سياسة الحسابات الفرعية."); }, onError: (error) => toast.error(error.message) });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "owner_subaccount_roles");
  const value = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {};
  const storedRoles = Array.isArray(value.allowedRoles) ? value.allowedRoles.filter((role): role is Exclude<PowerRole, "owner"> => typeof role === "string" && ownerSubaccountRoleOptions.some((option) => option.id === role)) : ownerSubaccountRoleOptions.map((role) => role.id);
  return <Card className="border-[#F5B800]/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">الحسابات الفرعية لمالك المولد</h2><p className="mt-1 max-w-3xl text-sm leading-7 text-slate-400">حدد الأدوار التي يحق لمالك المولد إنشاؤها أو تعيينها ضمن محطته. لا يمكن إنشاء حساب مالك إضافي من هذه السياسة، ويُفرض الاختيار من الخادم حتى عند تجاوز الواجهة.</p><form className="mt-5" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); save.mutate({ settingKey: "owner_subaccount_roles", isEnabled: form.get("enabled") === "on", value: { allowedRoles: form.getAll("role").map(String) } }); }}><label className="flex items-center justify-between gap-4 rounded-2xl border border-[#F5B800]/25 bg-[#F5B800]/[.05] p-4 text-sm text-white"><span><strong className="block">السماح بالحسابات الفرعية</strong><span className="mt-1 block text-xs leading-6 text-slate-400">عند الإيقاف، لا يستطيع أي مالك مولد تعيين حساب فرعي حتى تعيد تفعيل السياسة.</span></span><input name="enabled" defaultChecked={setting?.isEnabled ?? true} type="checkbox" className="h-4 w-4 accent-[#F5B800]" /></label><div className="mt-4 grid gap-3 sm:grid-cols-2 xl:grid-cols-3">{ownerSubaccountRoleOptions.map((role) => <label key={role.id} className="flex items-center justify-between rounded-xl border border-white/8 bg-white/[.02] p-3 text-sm text-slate-200"><span>{role.label}</span><input name="role" value={role.id} defaultChecked={storedRoles.includes(role.id)} type="checkbox" className="h-4 w-4 accent-[#F5B800]" /></label>)}</div><Button disabled={save.isPending} className="mt-5 w-full bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">حفظ سياسة الحسابات الفرعية</Button></form></CardContent></Card>;
}

export function OwnerSubaccountLimitPolicyPanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ حدود الحسابات الفرعية حسب الاشتراك."); }, onError: (error) => toast.error(error.message) });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "owner_subaccount_limits");
  const value = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {};
  const limits = value.limits && typeof value.limits === "object" && !Array.isArray(value.limits) ? value.limits as Record<string, unknown> : {};
  const numberValue = (plan: "basic" | "advanced" | "professional" | "business" | "vip", fallback: number) => typeof limits[plan] === "number" || typeof limits[plan] === "string" ? Number(limits[plan]) : fallback;
  return <Card className="border-[#F5B800]/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">حد الحسابات الفرعية حسب الاشتراك</h2><p className="mt-1 max-w-3xl text-sm leading-7 text-slate-400">حدد عدد الحسابات الفرعية النشطة المسموح بها لكل صاحب مولد وفق باقته. يُحسب العدد على مستوى مساحة صاحب المولد، لا على مستوى مولد واحد.</p><form className="mt-5 grid gap-4 md:grid-cols-3" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); save.mutate({ settingKey: "owner_subaccount_limits", isEnabled: true, value: { limits: { basic: Number(form.get("basic")), advanced: Number(form.get("advanced")), professional: Number(form.get("professional")), business: Number(form.get("business")), vip: Number(form.get("vip")) } } }); }}><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الناشئة</span><Input required min="0" max="999" name="basic" type="number" defaultValue={numberValue("basic", 2)} className={inputClass} /></label><label className="block"></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">Enterprise</span><Input required min="0" max="999" name="vip" type="number" defaultValue={numberValue("vip", 4)} className={inputClass} /></label><Button disabled={save.isPending} className="md:col-span-3 bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">حفظ الحدود حسب الاشتراك</Button></form></CardContent></Card>;
}

export function OwnerSubscriberLimitPolicyPanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({ onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ حدود المشتركين حسب الاشتراك."); }, onError: (error) => toast.error(error.message) });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "owner_subscriber_limits");
  const value = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {};
  const limits = value.limits && typeof value.limits === "object" && !Array.isArray(value.limits) ? value.limits as Record<string, unknown> : {};
  const numberValue = (plan: "basic" | "advanced" | "professional" | "business" | "vip", fallback: number) => typeof limits[plan] === "number" || typeof limits[plan] === "string" ? Number(limits[plan]) : fallback;
  return <Card className="border-[#F5B800]/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">حد المشتركين حسب الاشتراك</h2><p className="mt-1 max-w-3xl text-sm leading-7 text-slate-400">حدد العدد الإجمالي للمشتركين الذي يستطيع كل صاحب مولد إضافته عبر خدماته. يطبّق الحد على مستوى مساحة صاحب المولد كاملة، لا على مولد واحد.</p><form className="mt-5 grid gap-4 md:grid-cols-3" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); save.mutate({ settingKey: "owner_subscriber_limits", isEnabled: true, value: { limits: { basic: Number(form.get("basic")), advanced: Number(form.get("advanced")), professional: Number(form.get("professional")), business: Number(form.get("business")), vip: Number(form.get("vip")) } } }); }}><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الناشئة</span><Input required min="0" max="100000" name="basic" type="number" defaultValue={numberValue("basic", 150)} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">النمو</span><Input required min="0" max="100000" name="advanced" type="number" defaultValue={numberValue("advanced", 300)} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الاحتراف</span><Input required min="0" max="100000" name="professional" type="number" defaultValue={numberValue("professional", 500)} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الأعمال</span><Input required min="0" max="100000" name="business" type="number" defaultValue={numberValue("business", 750)} className={inputClass} /></label><label className="block"><span className="mb-2 block text-xs font-bold text-slate-400">الذهبية - VIP</span><Input required min="0" max="100000" name="vip" type="number" defaultValue={numberValue("vip", 900)} className={inputClass} /></label><Button disabled={save.isPending} className="md:col-span-3 bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">حفظ حدود المشتركين</Button></form></CardContent></Card>;
}

export function SubscriptionUpgradeRequestsPanel() {
  const utils = trpc.useUtils();
  const requests = trpc.admin.listSubscriptionUpgradeRequests.useQuery();
  const review = trpc.admin.reviewSubscriptionUpgradeRequest.useMutation({ onSuccess: () => { void utils.admin.listSubscriptionUpgradeRequests.invalidate(); toast.success("تم تحديث طلب الترقية."); }, onError: e => toast.error(e.message) });
  const statusLabel: Record<string,string>={pending:"قيد المراجعة",reviewing:"قيد المعالجة",approved:"تمت الموافقة",rejected:"مرفوض",cancelled:"ملغى"};
  const addonRequests = trpc.admin.listTenantAddonRequests.useQuery();
  const addonReview = trpc.admin.reviewTenantAddonRequest.useMutation({ onSuccess:()=>{void utils.admin.listTenantAddonRequests.invalidate();void utils.admin.listActiveTenantAddons.invalidate();toast.success("تم تحديث طلب الإضافة.");},onError:e=>toast.error(e.message)});
  const [addonDurationDays, setAddonDurationDays] = useState<Record<number, number>>({});
  const addonLabel: Record<string,string>={fieldUser:"مستخدم ميداني إضافي",platformUser:"مستخدم منصة إضافي",subscribers50:"50 مشترك إضافي",branch:"فرع إضافي",sms:"حزمة SMS إضافية"};
  return <div className="space-y-5">
    <Card className="border-[#F5B800]/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex items-start justify-between gap-4"><div><h2 className="font-bold text-white">طلبات ترقية الباقات</h2><p className="mt-1 text-sm text-slate-400">طلبات أصحاب المولدات تظهر هنا للمراجعة والموافقة أو الرفض.</p></div><Badge className="bg-[#F5B800]/10 text-[#F5B800]">{requests.data?.filter((r:any)=>["pending","reviewing"].includes(r.status)).length??0} قيد الانتظار</Badge></div><div className="mt-4 space-y-3">{requests.data?.map((r:any)=><div key={r.id} className="rounded-xl border border-white/8 p-4"><div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between"><div><p className="font-bold text-white">{r.tenantName}</p><p className="text-xs text-slate-400">{r.ownerName} · من {r.currentPackageCode} إلى {r.requestedPackageCode}</p><p className="mt-1 text-xs text-slate-500">{r.note??"طلب ناتج عن بلوغ حد مورد في الباقة."}</p></div>{["pending","reviewing"].includes(r.status)&&<div className="flex gap-2"><Button size="sm" onClick={()=>review.mutate({id:r.id,decision:"approved"})}>موافقة</Button><Button size="sm" variant="outline" onClick={()=>review.mutate({id:r.id,decision:"rejected"})}>رفض</Button></div>}</div></div>)}</div></CardContent></Card>
    <Card className="border-sky-400/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><div className="flex items-start justify-between gap-4"><div><h2 className="font-bold text-white">طلبات الإضافات المخصصة</h2><p className="mt-1 text-sm text-slate-400">مثل مستخدم ميداني إضافي، مستخدم منصة إضافي، 50 مشترك إضافي، أو فرع إضافي.</p></div><Badge className="bg-sky-400/10 text-sky-300">{addonRequests.data?.filter((r:any)=>["pending","reviewing"].includes(r.status)).length??0} قيد الانتظار</Badge></div><div className="mt-4 space-y-3">{addonRequests.data?.map((r:any)=><div key={r.id} className="rounded-xl border border-white/8 p-4"><div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between"><div><p className="font-bold text-white">{r.tenantName}</p><p className="text-xs text-slate-400">{r.ownerName} · {addonLabel[r.addonCode]??r.addonCode} × {r.quantity}</p><div className="mt-1 flex flex-wrap gap-x-4 gap-y-1 text-xs text-slate-500"><span>الحالة: {statusLabel[r.status]??r.status}</span>{r.startsAt&&<span>بدأ: {new Intl.DateTimeFormat("ar-EG",{dateStyle:"medium",timeStyle:"short"}).format(new Date(r.startsAt))}</span>}{r.endsAt&&<span>ينتهي: {new Intl.DateTimeFormat("ar-EG",{dateStyle:"medium",timeStyle:"short"}).format(new Date(r.endsAt))}</span>}</div><p className="mt-1 text-xs text-slate-500">{r.note??"طلب إضافة مخصصة."}</p></div>{["pending","reviewing"].includes(r.status)&&<div className="flex flex-wrap items-center gap-2"><label className="text-xs text-slate-400">المدة <Input type="number" min={1} max={3650} value={addonDurationDays[r.id] ?? 30} onChange={e=>setAddonDurationDays(prev=>({...prev,[r.id]:Math.max(1,Math.min(3650,Number(e.target.value)||30))}))} className="mt-1 h-8 w-24" /></label><Button size="sm" disabled={addonReview.isPending} onClick={()=>addonReview.mutate({id:r.id,decision:"approved",durationDays:addonDurationDays[r.id] ?? 30})}>موافقة</Button><Button size="sm" variant="outline" disabled={addonReview.isPending} onClick={()=>addonReview.mutate({id:r.id,decision:"rejected"})}>رفض</Button></div>}</div></div>)}</div></CardContent></Card>
  </div>;
}

export function InvoiceDeliverySettingsPanel() {
  const utils = trpc.useUtils();
  const configuration = trpc.admin.platformConfiguration.useQuery();
  const save = trpc.admin.savePlatformSetting.useMutation({
    onSuccess: () => { void utils.admin.platformConfiguration.invalidate(); toast.success("تم حفظ سياسة إرسال الفواتير."); },
    onError: (error) => toast.error(error.message),
  });
  const setting = configuration.data?.settings.find((item) => item.settingKey === "invoice_delivery_channels");
  const value = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value) ? setting.value as Record<string, unknown> : {};
  const globalEnabled = setting?.isEnabled ?? true;
  const whatsappEnabled = value.whatsappEnabled !== false;
  const smsEnabled = value.smsEnabled !== false;
  return <section className="space-y-6"><Card className="border-[#F5B800]/20 bg-[#111823] shadow-panel"><CardContent className="p-5"><h2 className="font-bold text-white">إرسال فواتير المشتركين</h2><p className="mt-2 max-w-3xl text-sm leading-7 text-slate-400">يتحكم هذا التبويب مركزياً في إنشاء وإرسال إشعارات الفواتير عبر WhatsApp وSMS. حسابات SMS الفرعية تُدار حصراً من تبويب TweetSMS في لوحة آدمن المنصة، ولا تظهر بيانات API لصاحب المولد.</p><form className="mt-6 grid gap-5 xl:grid-cols-[1.2fr_.8fr]" onSubmit={(event: FormEvent<HTMLFormElement>) => { event.preventDefault(); const form = new FormData(event.currentTarget); save.mutate({ settingKey: "invoice_delivery_channels", isEnabled: form.get("deliveryEnabled") === "on", message: String(form.get("note") || "") || undefined, value: { whatsappEnabled: form.get("whatsappEnabled") === "on", smsEnabled: form.get("smsEnabled") === "on" } }); }}><div className="space-y-3"><label className="flex items-center justify-between gap-4 rounded-2xl border border-[#F5B800]/25 bg-[#F5B800]/[.05] p-4 text-sm text-white"><span><strong className="block">تفعيل إشعارات الفواتير في المنصة</strong><span className="mt-1 block text-xs leading-6 text-slate-400">عند الإيقاف، لا تُنشأ رسائل فاتورة جديدة ولا يُرسل أي عنصر معلّق من الطابور.</span></span><input defaultChecked={globalEnabled} name="deliveryEnabled" type="checkbox" className="h-4 w-4 accent-[#F5B800]" /></label><label className="flex items-center justify-between gap-4 rounded-2xl border border-white/8 bg-white/[.02] p-4 text-sm text-white"><span><strong className="block">WhatsApp</strong><span className="mt-1 block text-xs leading-6 text-slate-500">جاهز للربط عبر WhatsApp Cloud API لكل صاحب مولد.</span></span><input defaultChecked={whatsappEnabled} name="whatsappEnabled" type="checkbox" className="h-4 w-4 accent-[#F5B800]" /></label><label className="flex items-center justify-between gap-4 rounded-2xl border border-white/8 bg-white/[.02] p-4 text-sm text-white"><span><strong className="block">الرسائل النصية عبر TweetSMS</strong><span className="mt-1 block text-xs leading-6 text-slate-500">يُفتح الإرسال فقط للحسابات الفرعية المربوطة والنشطة من آدمن PowerHub.</span></span><input defaultChecked={smsEnabled} name="smsEnabled" type="checkbox" className="h-4 w-4 accent-[#F5B800]" /></label><textarea name="note" defaultValue={setting?.message ?? ""} placeholder="ملاحظة تشغيلية لسياسة إرسال الفواتير" className="min-h-20 w-full rounded-xl border border-white/10 bg-white/[.025] p-3 text-sm text-white outline-none focus:border-[#F5B800]/70" /><Button disabled={save.isPending} className="w-full bg-[#F5B800] text-[#0D1117] hover:bg-[#ffd23f]">حفظ سياسة الإرسال</Button></div><div className="rounded-2xl border border-dashed border-white/15 bg-white/[.02] p-5"><h3 className="font-bold text-white">حالة الجاهزية</h3><div className="mt-4 space-y-3 text-sm"><div className="flex items-center justify-between"><span className="text-slate-400">ربط WhatsApp</span><Badge className="bg-amber-400/10 text-amber-300">بانتظار بيانات المزود</Badge></div><div className="flex items-center justify-between"><span className="text-slate-400">حسابات TweetSMS</span><Badge className="bg-[#F5B800]/10 text-[#F5B800]">تُدار من تبويب الحسابات</Badge></div><div className="flex items-center justify-between"><span className="text-slate-400">الإرسال الخارجي</span><Badge className={globalEnabled ? "bg-emerald-400/10 text-emerald-300" : "bg-rose-400/10 text-rose-300"}>{globalEnabled ? "مسموح بعد الربط" : "معطل مركزياً"}</Badge></div></div><p className="mt-5 text-xs leading-6 text-slate-500">لا تعرض هذه الإعدادات مفاتيح TweetSMS. تحفظ بيانات API مشفرة ولا يمكن الوصول إليها إلا من إجراء آدمن المنصة.</p></div></form></CardContent></Card></section>;
}

const policyCapabilities: Array<{ id: PowerCapability; label: string }> = [
  { id: "manageSubscribers", label: "إدارة المشتركين" },
  { id: "manageGenerators", label: "إدارة المولدات" },
  { id: "recordReadings", label: "تسجيل القراءات" },
  { id: "accessFieldApp", label: "الدخول للتطبيق الميداني" },
  { id: "approveReadings", label: "اعتماد القراءات" },
  { id: "manageTariffs", label: "إدارة التعرفات" },
  { id: "issueInvoices", label: "إصدار الفواتير" },
  { id: "collectPayments", label: "التحصيل والدفعات" },
  { id: "approvePaymentDocumentation", label: "اعتماد توثيق الدفع الإلكتروني" },
  { id: "manageExpenses", label: "المصروفات" },
  { id: "viewFinancialReports", label: "عرض التقارير والبيانات المالية" },
  { id: "managePayroll", label: "اعتماد وصرف الرواتب" },
  { id: "manageTeam", label: "إدارة الفريق" },
  { id: "manageMessaging", label: "المراسلات" },
  { id: "viewAudit", label: "سجل التدقيق" },
  { id: "viewInventory", label: "عرض المخزون" },
  { id: "viewSuppliers", label: "عرض دليل الموردين" },
  { id: "viewPurchases", label: "عرض المشتريات" },
  { id: "manageInventoryItems", label: "إدارة الأصناف والمستودعات (صلاحية توافقية)" },
  { id: "manageSuppliers", label: "إدارة الموردين (صلاحية توافقية)" },
  { id: "createInventoryItems", label: "إنشاء الأصناف ووحدات الشراء" },
  { id: "editInventoryItems", label: "تعديل بيانات الأصناف" },
  { id: "deactivateInventoryItems", label: "إيقاف وإعادة تفعيل الأصناف ووحدات الشراء" },
  { id: "createSuppliers", label: "إنشاء الموردين" },
  { id: "editSuppliers", label: "تعديل بيانات الموردين" },
  { id: "deactivateSuppliers", label: "إيقاف وإعادة تفعيل الموردين" },
  { id: "createWarehouses", label: "إنشاء مواقع التخزين" },
  { id: "editWarehouses", label: "تعديل مواقع التخزين" },
  { id: "deactivateWarehouses", label: "إيقاف وإعادة تفعيل مواقع التخزين" },
  { id: "createPurchases", label: "إنشاء فواتير المشتريات" },
  { id: "approvePurchases", label: "اعتماد المشتريات" },
  { id: "receiveInventory", label: "تأكيد استلام الأصناف" },
  { id: "manageSupplierPayments", label: "تسجيل دفعات الموردين" },
  { id: "reverseSupplierPayments", label: "عكس دفعات الموردين بسبب موثق" },
  { id: "viewSupplierLedger", label: "عرض ذمم وكشوف الموردين" },
  { id: "issueInventory", label: "صرف الأصناف للمولدات" },
  { id: "adjustInventory", label: "الجرد والتسويات المخزنية" },
  { id: "manageFuelAndConsumption", label: "إدارة الوقود والاستهلاك" },
  { id: "manageMaintenance", label: "إدارة أوامر الصيانة" },
  { id: "viewInventoryReports", label: "تقارير المخزون" },
  { id: "viewStocktakes", label: "عرض سجل جلسات الجرد ونتائج العد" },
  { id: "manageStocktakes", label: "إنشاء جلسات الجرد وإدخال نتائج العد" },
  { id: "approveStocktakes", label: "اعتماد وترحيل الجرد المخزني" },
];

export function PlatformRolePoliciesPanel() {
  const utils = trpc.useUtils();
  const policies = trpc.admin.rolePolicies.useQuery();
  const targets = trpc.admin.staffPermissionTargets.useQuery();
  const save = trpc.admin.saveRolePolicy.useMutation({ onSuccess: () => { void utils.admin.rolePolicies.invalidate(); toast.success("تم حفظ سياسة الدور."); }, onError: (error) => toast.error(error.message) });
  const saveUserOverride = trpc.admin.setStaffCapabilityOverride.useMutation({
    onSuccess: async () => { await utils.admin.staffPermissionTargets.invalidate(); toast.success("تم حفظ صلاحية المستخدم وتسجيل التغيير."); },
    onError: (error) => toast.error(error.message),
  });
  const saveOwnerOverride = trpc.admin.setOwnerCapabilityOverride.useMutation({
    onSuccess: async () => { await utils.admin.staffPermissionTargets.invalidate(); toast.success("تم حفظ استثناء صاحب المولد وتسجيل التغيير."); },
    onError: (error) => toast.error(error.message),
  });
  const [scope, setScope] = useState<"role" | "user">("role");
  const [role, setRole] = useState<PowerRole>("manager");
  const [targetKey, setTargetKey] = useState<string | null>(null);
  const lookup = new Map((policies.data ?? []).map((policy) => [`${policy.role}:${policy.capability}`, policy.isAllowed]));
  const selectedTarget = (targets.data ?? []).find((target) => target.targetKey === targetKey);
  const userOverrides = new Map((selectedTarget?.overrides ?? []).map((item) => [item.capability, item.isAllowed]));
  const effectiveBase = new Set<PowerCapability>((selectedTarget?.baseCapabilities ?? []) as PowerCapability[]);
  return <Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5">
    <h2 className="font-bold text-white">سياسات الصلاحيات الدقيقة</h2>
    <p className="mt-1 max-w-3xl text-sm leading-7 text-slate-500">تحكم مركزي بصلاحيات الأدوار أو بمستخدم محدد. استثناءات المستخدم مستقلة عن الدور المحفوظ، ويُسجل كل تغيير في سجل تدقيق.</p>
    <div className="mt-5 flex flex-wrap gap-2">
      <Button type="button" variant={scope === "role" ? "default" : "outline"} onClick={() => setScope("role")} className={scope === "role" ? "bg-[#F5B800] text-[#0D1117] hover:bg-[#ffd23f]" : "border-white/10 text-slate-200"}>سياسات الأدوار</Button>
      <Button type="button" variant={scope === "user" ? "default" : "outline"} onClick={() => setScope("user")} className={scope === "user" ? "bg-[#F5B800] text-[#0D1117] hover:bg-[#ffd23f]" : "border-white/10 text-slate-200"}>صلاحيات كل مستخدم</Button>
    </div>
    {scope === "role" ? <>
      <p className="mt-3 text-xs leading-6 text-slate-500">سياسة الدور هنا تسمح بتقييد الصلاحيات الافتراضية فقط. استخدم «صلاحيات كل مستخدم» لمنح أو منع قدرة لحساب بعينه.</p>
      <div className="mt-4 max-w-sm"><select value={role} onChange={(event) => setRole(event.target.value as PowerRole)} className={inputClass}>{(Object.keys(powerRoleLabels) as PowerRole[]).map((item) => <option key={item} value={item}>{powerRoleLabels[item]}</option>)}</select></div>
      <div className="mt-5 grid gap-3 sm:grid-cols-2 xl:grid-cols-3">{policyCapabilities.map((capability) => { const baseAllowed = can(role, capability.id); const allowed = lookup.get(`${role}:${capability.id}`) ?? baseAllowed; return <label key={capability.id} className={`flex items-center justify-between gap-3 rounded-xl border p-3 text-sm ${baseAllowed ? "border-white/8 bg-white/[.02] text-slate-200" : "border-white/5 bg-white/[.01] text-slate-600"}`}><span>{capability.label}</span><input disabled={!baseAllowed || save.isPending} checked={Boolean(allowed)} onChange={(event) => save.mutate({ role, capability: capability.id, isAllowed: event.target.checked })} type="checkbox" className="h-4 w-4 accent-[#F5B800] disabled:opacity-40" /></label>; })}</div>
    </> : <>
      <p className="mt-3 text-xs leading-6 text-slate-500">اختر حساب مستخدم من أي مساحة، بما في ذلك صاحب المولد، ثم عدّل صلاحياته واحدةً واحدة. استثناء صاحب المولد يسري على مساحة المستأجر بجميع فروعها؛ أما استثناء الموظف فيبقى ضمن تعيينه.</p>
      <div className="mt-4 grid gap-3 md:grid-cols-[minmax(0,1fr)_auto] md:items-end">
        <label className="text-xs text-slate-400">المستخدم ونطاق الصلاحية
          <select value={targetKey ?? ""} onChange={(event) => setTargetKey(event.target.value || null)} className={inputClass + " mt-1"} aria-label="اختيار مستخدم لتخصيص صلاحياته">
            <option value="">اختر مستخدماً</option>
            {(targets.data ?? []).map((target) => <option key={target.targetKey} value={target.targetKey}>{target.userName || target.email || `مستخدم #${target.userId}`} — {target.tenantName} — {target.siteName} ({powerRoleLabels[target.role as PowerRole] ?? target.role}{target.isActive ? "" : "، غير فعال"})</option>)}
          </select>
        </label>
        <Badge className="w-fit bg-sky-400/10 text-sky-200">{targets.isLoading ? "جارٍ تحميل المستخدمين" : `${targets.data?.length ?? 0} حساب متاح`}</Badge>
      </div>
      {selectedTarget ? <>
        <div className="mt-3 rounded-xl border border-white/8 bg-white/[.02] p-3 text-sm">
          <p className="font-bold text-white">{selectedTarget.userName || selectedTarget.email || `مستخدم #${selectedTarget.userId}`}</p>
          <p className="mt-1 text-xs text-slate-400">{selectedTarget.tenantName} · {selectedTarget.siteName} · {powerRoleLabels[selectedTarget.role as PowerRole] ?? selectedTarget.role}</p>
        </div>
        <div className="mt-4 grid gap-3 sm:grid-cols-2 xl:grid-cols-3">{policyCapabilities.map((capability) => {
          const explicit = userOverrides.has(capability.id);
          const policyAllows = lookup.get(`${selectedTarget.role}:${capability.id}`) ?? true;
          const configured = explicit ? Boolean(userOverrides.get(capability.id)) : effectiveBase.has(capability.id);
          const checked = policyAllows && configured;
          const permissionStatus = !policyAllows
            ? "ممنوعة بسياسة المنصة"
            : explicit
              ? checked ? "استثناء فردي — مسموحة" : "استثناء فردي — ممنوعة"
              : checked ? "مسموحة فعليًا — موروثة من الدور" : "ممنوعة فعليًا — موروثة من الدور";
          return <label key={capability.id} className={`flex items-center justify-between gap-3 rounded-xl border p-3 text-sm ${checked ? "border-emerald-400/20 bg-emerald-400/[.04] text-slate-100" : "border-white/8 bg-white/[.015] text-slate-400"}`}>
            <span className="min-w-0"><span className="block">{capability.label}</span><span className="mt-1 block text-[10px] text-slate-500">{permissionStatus}</span></span>
            <input type="checkbox" checked={configured} disabled={saveUserOverride.isPending || saveOwnerOverride.isPending} onChange={(event) => {
              const value = { capability: capability.id, isAllowed: event.target.checked };
              if (selectedTarget.targetType === "owner") saveOwnerOverride.mutate({ tenantId: selectedTarget.tenantId, userId: selectedTarget.userId, ...value });
              else if (selectedTarget.profileId !== null) saveUserOverride.mutate({ profileId: selectedTarget.profileId, ...value });
            }} className="h-4 w-4 shrink-0 accent-[#F5B800] disabled:opacity-40" />
          </label>;
        })}</div>
        <p className="mt-3 text-xs leading-6 text-slate-500">تُطبق الاستثناءات على هذا المستخدم فقط ولا تعدّل الدور المشترك. أي صلاحية ممنوعة بسياسة منصة صريحة تظل ممنوعة؛ والتحقق النهائي دائمًا في الخادم وقاعدة البيانات.</p>
      </> : <p className="mt-6 rounded-xl border border-dashed border-white/10 py-8 text-center text-sm text-slate-500">اختر مستخدماً لعرض صلاحياته وتخصيصها.</p>}
    </>}
  </CardContent></Card>;
}


export function PlatformPerformancePanel() {
  const metrics = trpc.admin.performanceMetrics.useQuery(undefined, {
    refetchInterval: 30_000,
    refetchIntervalInBackground: false,
    staleTime: 15_000,
  });

  const data = metrics.data;
  const bytes = (value: number) => {
    if (value >= 1024 ** 3) return `${(value / 1024 ** 3).toFixed(2)} GiB`;
    if (value >= 1024 ** 2) return `${(value / 1024 ** 2).toFixed(2)} MiB`;
    if (value >= 1024) return `${(value / 1024).toFixed(2)} KiB`;
    return `${format(value)} B`;
  };

  return <section className="space-y-5" aria-label="قياسات أداء المنصة">
    <Card className="border-white/8 bg-[#111823] shadow-panel">
      <CardContent className="flex flex-col justify-between gap-3 p-5 sm:flex-row sm:items-center">
        <div>
          <h2 className="text-lg font-extrabold text-white">الأداء والبنية التحتية</h2>
          <p className="mt-1 text-sm leading-6 text-slate-400">قراءات مباشرة من إحصاءات PostgreSQL، تتحدث كل 30 ثانية أثناء فتح هذا التبويب.</p>
          {data?.generatedAt && <p className="mt-1 text-xs text-slate-500">آخر قياس: {new Date(data.generatedAt).toLocaleString("ar-PS")}</p>}
        </div>
        <Button type="button" variant="outline" className="border-white/10 text-white" onClick={() => void metrics.refetch()} disabled={metrics.isFetching}>
          {metrics.isFetching ? "جارٍ التحديث…" : "تحديث القياسات"}
        </Button>
      </CardContent>
    </Card>

    {metrics.isError && <Card role="alert" className="border-rose-400/30 bg-rose-400/[.05]"><CardContent className="p-4">
      <p className="font-bold text-rose-200">تعذر تحميل قياسات الأداء</p>
      <p className="mt-1 text-sm text-slate-400">{metrics.error.message}</p>
    </CardContent></Card>}
    {metrics.isLoading && <Card className="border-white/8 bg-[#111823]"><CardContent className="p-6 text-sm text-slate-400">جارٍ قراءة مؤشرات قاعدة البيانات…</CardContent></Card>}

    {data && <>
      <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-4">
        <Metric label="حجم قاعدة البيانات" value={data.database.sizeMiB.toFixed(2)} suffix=" MiB" icon={Database} />
        <Metric label="الاتصالات النشطة" value={data.connections.active} suffix={` / ${format(data.connections.maxConnections)}`} icon={Radio} />
        <Metric label="Cache Hit" value={data.cacheHitRatioPercent === null ? "—" : data.cacheHitRatioPercent.toFixed(2)} suffix={data.cacheHitRatioPercent === null ? "" : "%"} icon={BarChart3} />
        <Metric label="Deadlocks" value={data.transactions.deadlocks} icon={AlertTriangle} tone={data.transactions.deadlocks ? "red" : "green"} />
      </div>

      <div className="grid gap-3 lg:grid-cols-2">
        <Card className="border-white/8 bg-[#111823]"><CardContent className="p-5">
          <h3 className="font-bold text-white">اتصالات قاعدة البيانات</h3>
          <div className="mt-4 grid grid-cols-2 gap-3 text-sm">
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">كل اتصالات العملاء</p><p className="mt-1 text-xl font-bold text-white">{format(data.connections.clientBackends)}</p></div>
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">نشطة</p><p className="mt-1 text-xl font-bold text-white">{format(data.connections.active)}</p></div>
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">Idle in transaction</p><p className="mt-1 text-xl font-bold text-white">{format(data.connections.idleInTransaction)}</p></div>
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">الحد الأقصى للإعداد</p><p className="mt-1 text-xl font-bold text-white">{format(data.connections.maxConnections)}</p></div>
          </div>
        </CardContent></Card>
        <Card className="border-white/8 bg-[#111823]"><CardContent className="p-5">
          <h3 className="font-bold text-white">عدادات PostgreSQL التراكمية</h3>
          <div className="mt-4 grid grid-cols-2 gap-3 text-sm">
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">Commits</p><p className="mt-1 text-xl font-bold text-white">{format(data.transactions.commits)}</p></div>
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">Rollbacks</p><p className="mt-1 text-xl font-bold text-white">{format(data.transactions.rollbacks)}</p></div>
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">Temporary files</p><p className="mt-1 text-xl font-bold text-white">{format(data.transactions.tempFiles)}</p></div>
            <div className="rounded-xl bg-white/[.03] p-3"><p className="text-slate-500">Temporary bytes (تراكمي)</p><p className="mt-1 text-xl font-bold text-white">{bytes(data.transactions.tempBytes)}</p></div>
          </div>
          <p className="mt-3 text-xs text-slate-500">هذه العدادات منذ آخر إعادة ضبط لإحصاءات PostgreSQL وليست قياسات لحظية لاستهلاك القرص المؤقت.</p>
          <p className="mt-1 text-xs text-slate-500">بداية الإحصاءات: {data.transactions.statsResetAt ? new Date(data.transactions.statsResetAt).toLocaleString("ar-PS") : "غير متاحة"}</p>
        </CardContent></Card>
      </div>

      <Card className="border-white/8 bg-[#111823]"><CardContent className="p-5">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h3 className="font-bold text-white">أكبر 10 جداول حسب الحجم</h3>
          <span className="text-xs text-slate-500">الحجم يشمل البيانات والفهارس وTOAST</span>
        </div>
        <div className="mt-4 overflow-x-auto">
          <table className="w-full min-w-[620px] text-right text-sm">
            <thead><tr className="border-b border-white/10 text-xs text-slate-500"><th className="p-3">الجدول</th><th className="p-3">الحجم الكلي</th><th className="p-3">الفهارس</th><th className="p-3">صفوف حية (تقديري)</th><th className="p-3">صفوف ميتة (تقديري)</th></tr></thead>
            <tbody>{data.topTables.map((table) => <tr key={`${table.schemaName}.${table.tableName}`} className="border-b border-white/5 last:border-0">
              <td className="p-3 font-medium text-white" dir="ltr">{table.schemaName}.{table.tableName}</td>
              <td className="p-3 text-slate-300">{bytes(table.totalBytes)}</td>
              <td className="p-3 text-slate-300">{bytes(table.indexBytes)}</td>
              <td className="p-3 text-slate-300">{format(table.liveRowsEstimate)}</td>
              <td className="p-3 text-slate-300">{format(table.deadRowsEstimate)}</td>
            </tr>)}</tbody>
          </table>
        </div>
      </CardContent></Card>
    </>}

    <Card className="border-amber-300/20 bg-amber-300/[.035]"><CardContent className="p-5">
      <h3 className="font-bold text-amber-100">قياسات الاستضافة</h3>
      <p className="mt-2 text-sm leading-6 text-slate-400">CPU والذاكرة ومدة تنفيذ Serverless Functions وطلبات Vercel لا تُعرض هنا بعد؛ تكامل Vercel الحالي لا يوفّر مصدرًا موثوقًا لهذه القيم ضمن الخطة والإعدادات المتاحة. لن نعرض أرقامًا تقديرية على أنها قياسات فعلية.</p>
      <p className="mt-2 text-xs text-slate-500">يمكن إضافة هذه المؤشرات عند تفعيل مصدر Observability/API مناسب والتحقق من نطاق بياناته.</p>
    </CardContent></Card>
  </section>;
}
