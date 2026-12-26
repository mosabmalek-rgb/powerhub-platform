import { QuickSecurityDepositDialog } from "@/components/QuickSecurityDepositDialog";
import DashboardLayout from "@/components/DashboardLayout";
import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Card, CardContent } from "@/components/ui/card";
import { useAuth } from "@/_core/hooks/useAuth";
import { useBranchFilter } from "@/hooks/useBranchFilter";
import { trpc } from "@/lib/trpc";
import { ArrowDown, ArrowLeft, ArrowUp, BellRing, BookOpenCheck, Check, CircleDollarSign, ClipboardCheck, FileText, Gauge, ReceiptText, Settings2, TrendingUp, UserPlus, UsersRound, WalletCards, Zap } from "lucide-react";
import { useState } from "react";
import { useLocation } from "wouter";
import { toast } from "sonner";
import { usePowerHubConnectivity } from "@/lib/offline-connectivity";
import { isExplicitAuthorizationDenial } from "@/lib/offline-query-errors";

type Capability = "manageSubscribers" | "recordReadings" | "approveReadings" | "issueInvoices" | "collectPayments" | "manageExpenses" | "manageMessaging" | "approvePaymentDocumentation" | "manageTeam";
type QuickActionId = "add_subscriber" | "record_reading" | "create_invoice" | "collect_payment" | "record_expense" | "send_notification" | "unassigned_field_subscribers" | "move_field_subscriber";
type PrimaryAction = { id: QuickActionId; label: string; description: string; path: string; capability: Capability; icon: typeof UserPlus; tone: string; group: string };

const primaryActions: PrimaryAction[] = [
  { id: "add_subscriber", label: "إضافة مشترك", description: "فتح نموذج الإضافة مباشرة، ثم إدارة الملف والبحث عن بياناته من السجل.", path: "/subscribers?add=1", capability: "manageSubscribers", icon: UserPlus, tone: "gold", group: "إدارة الخدمة" },
  { id: "record_reading", label: "تسجيل قراءة", description: "إدخال قراءة عداد والتحقق قبل الفوترة.", path: "/readings", capability: "recordReadings", icon: Gauge, tone: "sky", group: "دورة الفوترة" },
  { id: "create_invoice", label: "إنشاء فاتورة", description: "إصدار فاتورة من قراءة معتمدة أو مراجعة مسودة.", path: "/invoices", capability: "issueInvoices", icon: ReceiptText, tone: "violet", group: "دورة الفوترة" },
  { id: "collect_payment", label: "تحصيل دين", description: "تسجيل دفعة كاملة أو جزئية وإصدار إيصال.", path: "/collections", capability: "collectPayments", icon: WalletCards, tone: "emerald", group: "التحصيل" },
  { id: "record_expense", label: "تسجيل مصروف", description: "إضافة وقود أو صيانة أو مصروف تشغيلي للفرع.", path: "/expenses", capability: "manageExpenses", icon: CircleDollarSign, tone: "rose", group: "المالية" },
  { id: "send_notification", label: "مركز الرسائل", description: "متابعة رسائل SMS والتذكيرات وحالات الإرسال، وإرسال الرسائل المتاحة حسب صلاحيتك.", path: "/notifications", capability: "manageMessaging", icon: BellRing, tone: "amber", group: "التواصل" },
  { id: "unassigned_field_subscribers", label: "المشتركون غير المفرزين", description: "عرض المشتركين الجدد والقدامى الذين لا يملكون مدخل قراءة صالحًا وإسنادهم.", path: "/field-distribution?view=unassigned", capability: "manageTeam", icon: UsersRound, tone: "sky", group: "الميدان" },
  { id: "move_field_subscriber", label: "نقل مشترك بين المدخلين", description: "ابحث عن أي مشترك وانقله إلى مدخل قراءة آخر مشارك في التقسيم.", path: "/field-distribution?view=all", capability: "manageTeam", icon: UserPlus, tone: "violet", group: "الميدان" },
];

const subscriberReadRoles = ["owner", "manager", "accountant", "collector", "viewer"];
const supportActions = [
  { id: "subscriber_search", label: "البحث وتعديل بيانات المشترك", description: "افتح سجل المشتركين مع تركيز مباشر على البحث بالاسم أو الرقم المرجعي أو الهاتف.", path: "/subscribers?subscriberFocus=1", icon: UsersRound, roles: subscriberReadRoles, capability: "manageSubscribers" as Capability },
  { id: "overdue_followup", label: "متابعة المتأخرات", description: "افتح المتأخرات المستحقة مباشرة، مع البحث والفلترة والتصدير.", path: "/subscribers?debtorFocus=1&debtorStatus=overdue", icon: FileText, roles: subscriberReadRoles },
  { id: "overdue_payment_reminder", label: "إرسال تذكير بالسداد", description: "انتقل إلى الفواتير المتأخرة وأرسل تذكيرًا من صف الفاتورة عند توفر صلاحية الرسائل.", path: "/subscribers?debtorFocus=1&debtorStatus=overdue", icon: BellRing, roles: subscriberReadRoles, capability: "manageMessaging" as Capability },
  { id: "invoice_register", label: "الفواتير", description: "مراجعة الفواتير الصادرة والذمم وحالة السداد.", path: "/invoices", icon: FileText, roles: ["owner", "manager", "accountant", "collector", "viewer"] },
  { id: "field_reading_history", label: "مراجعة قراءات الميدان", description: "متابعة القراءات المستلمة وأخطاء المزامنة حسب الفرع والفترة.", path: "/mobile-sync", icon: Gauge, roles: ["owner", "manager", "accountant", "viewer"] },
  { id: "pending_field_readings", label: "اعتماد القراءات الميدانية المعلقة", description: "افتح تفاصيل القراءات الميدانية مباشرة للوصول إلى الاعتماد الجماعي وإصدار الفواتير.", path: "/mobile-sync?focus=pending", icon: Check, roles: ["owner", "manager", "accountant"], capability: "approveReadings" as Capability },
  { id: "payment_documentation", label: "توثيق الدفع", description: "إرسال طلب توثيق دفع ومتابعة بيانات الفاتورة.", path: "/payment-documentation", icon: WalletCards, roles: ["owner", "manager", "accountant", "collector", "technician", "viewer"] },
  { id: "payment_documentation_review", label: "مراجعة توثيق الدفع", description: "مراجعة طلبات التوثيق واتخاذ قرار الاعتماد.", path: "/payment-documentation/review", icon: ClipboardCheck, capability: "approvePaymentDocumentation" as Capability },
  { id: "notifications_center", label: "مركز الرسائل", description: "متابعة رسائل SMS والتذكيرات وحالات الإرسال.", path: "/notifications", icon: BellRing, capability: "manageMessaging" as Capability },
  { id: "company_accounts", label: "حسابات الشركة", description: "مراجعة الأرصدة والحركات والتحويلات.", path: "/company-accounts", icon: BookOpenCheck, roles: ["owner", "manager", "accountant"] },
  { id: "financial_report", label: "التقرير المالي", description: "تحليل التحصيل والمصروفات والتصدير.", path: "/reports", icon: TrendingUp, roles: ["owner", "manager", "accountant", "viewer"] },
  { id: "staff_accounts", label: "الحسابات الفرعية", description: "إدارة الموظفين وصلاحياتهم.", path: "/staff", icon: UsersRound, capability: "manageTeam" as Capability },
];

const toneClasses: Record<string, { icon: string; border: string; hover: string; label: string }> = {
  gold: { icon: "bg-[#F5B800]/15 text-[#F5B800]", border: "border-[#F5B800]/25", hover: "hover:border-[#F5B800]/70 hover:bg-[#F5B800]/[.055]", label: "text-[#F5B800]" },
  sky: { icon: "bg-sky-400/10 text-sky-300", border: "border-sky-400/20", hover: "hover:border-sky-400/60 hover:bg-sky-400/[.05]", label: "text-sky-300" },
  violet: { icon: "bg-violet-400/10 text-violet-300", border: "border-violet-400/20", hover: "hover:border-violet-400/60 hover:bg-violet-400/[.05]", label: "text-violet-300" },
  emerald: { icon: "bg-emerald-400/10 text-emerald-300", border: "border-emerald-400/20", hover: "hover:border-emerald-400/60 hover:bg-emerald-400/[.05]", label: "text-emerald-300" },
  rose: { icon: "bg-rose-400/10 text-rose-300", border: "border-rose-400/20", hover: "hover:border-rose-400/60 hover:bg-rose-400/[.05]", label: "text-rose-300" },
  amber: { icon: "bg-amber-300/10 text-amber-200", border: "border-amber-300/20", hover: "hover:border-amber-300/60 hover:bg-amber-300/[.05]", label: "text-amber-200" },
};

function roleLabel(role?: string) { return ({ owner: "مالك المولد", manager: "مدير تشغيل", accountant: "محاسب", collector: "محصل", technician: "فني" } as Record<string, string>)[role ?? ""] ?? "حسب الصلاحية"; }

export default function QuickActionsPage() {
  const [, setLocation] = useLocation();
  const { user } = useAuth();
  const { isOnline, isChecking } = usePowerHubConnectivity();
  const [depositScope, setDepositScope] = useState<{siteId:number; authUserId:string} | null>(null);
  const [isEditing, setIsEditing] = useState(false);
  const [draftActionIds, setDraftActionIds] = useState<QuickActionId[]>([]);
  const sitesQuery = trpc.powerhub.sites.list.useQuery(undefined, { enabled: Boolean(user && user.role !== "admin" && isOnline && !isChecking), refetchOnReconnect: true });
  const { branchId: siteId, setBranchId: setSiteId } = useBranchFilter(sitesQuery.data);
  const multiBranchAccess=trpc.powerhub.sites.multiBranchAccess.useQuery({siteId:siteId??0},{
    enabled:Boolean(siteId && user && user.role!=="admin" && isOnline && !isChecking),
    staleTime:60_000,refetchOnReconnect:true,refetchOnWindowFocus:false,
  });
  const multiBranchEnabled=multiBranchAccess.isSuccess &&
    multiBranchAccess.data?.enabled===true &&
    multiBranchAccess.data?.siteId===siteId &&
    (multiBranchAccess.data?.activeSiteCount??0)>1;

  const accessQuery = trpc.powerhub.staff.myAccess.useQuery({ siteId: siteId ?? 0 }, { enabled: Boolean(siteId && user && user.role !== "admin" && isOnline && !isChecking), refetchOnReconnect: true });
  const preferencesQuery = trpc.powerhub.quickActions.preferences.useQuery({ siteId: siteId ?? 0 }, { enabled: Boolean(siteId && user && user.role !== "admin" && isOnline && !isChecking), refetchOnReconnect: true });
  const savePreferences = trpc.powerhub.quickActions.savePreferences.useMutation({ onSuccess: async () => { await preferencesQuery.refetch(); setIsEditing(false); toast.success("تم حفظ اختصاراتك المفضلة لهذا الفرع."); }, onError: (error) => toast.error(error.message) });
  const permissions = new Set(accessQuery.data?.permissions ?? []);
  const canUse = (capability: Capability) => capability === "manageTeam"
    ? accessQuery.data?.role === "owner"
    : accessQuery.data?.role === "owner" || permissions.has(capability);
  const allowedActions = primaryActions.filter((action) => canUse(action.capability));
  const allowedIds = allowedActions.map((action) => action.id);
  const savedIds = (preferencesQuery.data?.actionIds ?? []).filter((actionId): actionId is QuickActionId => allowedIds.includes(actionId as QuickActionId));
  const selectedIds = savedIds.length ? savedIds : allowedIds;
  const selectedPrimaryActions = selectedIds.map((id) => allowedActions.find((action) => action.id === id)).filter((action): action is PrimaryAction => Boolean(action));
  const selectedPrimaryPaths = new Set(selectedPrimaryActions.map((action) => action.path));
  const selectedSite = sitesQuery.data?.find((site) => site.id === siteId);
  const authorizationDenied = [sitesQuery.error, accessQuery.error, preferencesQuery.error].some(isExplicitAuthorizationDenial);
  const hasUsableSnapshot = Boolean(siteId && sitesQuery.data?.some((site) => site.id === siteId) &&
    accessQuery.data && preferencesQuery.data && !authorizationDenied);
  const hasLoadError = sitesQuery.isError || Boolean(siteId && (accessQuery.isError || preferencesQuery.isError));
  const showOfflineRecovery = !isOnline && !isChecking && !authorizationDenied && !hasUsableSnapshot;
  const preferencesLoadError = authorizationDenied || (hasLoadError && !hasUsableSnapshot && !showOfflineRecovery);
  const visibleSupportActions = supportActions.filter((action) => {
    const role = accessQuery.data?.role;
    if (action.roles && (!role || !action.roles.includes(role))) return false;
    if (action.capability && !canUse(action.capability)) return false;
    // The primary action and support shortcut are two labels for the same destination.
    if (selectedPrimaryPaths.has(action.path)) return false;
    return true;
  });
  const openEditor = () => { setDraftActionIds(selectedIds); setIsEditing(true); };
  const toggleAction = (id: QuickActionId) => setDraftActionIds((current) => current.includes(id) ? current.length === 1 ? (toast.error("اختر اختصاراً واحداً على الأقل."), current) : current.filter((value) => value !== id) : [...current, id]);
  const moveAction = (id: QuickActionId, direction: -1 | 1) => setDraftActionIds((current) => { const index = current.indexOf(id); const target = index + direction; if (index < 0 || target < 0 || target >= current.length) return current; const next = [...current]; [next[index], next[target]] = [next[target], next[index]]; return next; });

  const mayReceiveDeposit = ["owner", "manager", "accountant"].includes(accessQuery.data?.role ?? "") &&
    canUse("collectPayments") && !accessQuery.isError && !authorizationDenied;

  return <DashboardLayout><main className="space-y-6 pb-12" dir="rtl"><header className="overflow-hidden rounded-[26px] border border-[#F5B800]/20 bg-[#111823] shadow-panel"><div className="relative p-6 sm:p-7"><div className="absolute -left-16 -top-20 h-52 w-52 rounded-full bg-[#F5B800]/[.08] blur-3xl" /><div className="relative flex flex-col gap-5 lg:flex-row lg:items-end lg:justify-between"><div><div className="flex items-center gap-2 text-sm font-bold text-[#F5B800]"><Zap className="h-4 w-4 fill-current" />مساحة عمل يومية</div><h1 className="mt-2 text-2xl font-extrabold tracking-tight text-white sm:text-3xl">الإجراءات السريعة</h1><p className="mt-2 max-w-2xl text-sm leading-7 text-slate-400">اختر الاختصارات المناسبة لك ورتّبها. لا تظهر إلا الإجراءات المتاحة ضمن صلاحياتك.</p></div><div className="flex flex-wrap items-center gap-2"><Badge className="border-[#F5B800]/20 bg-[#F5B800]/10 text-[#F5B800]">{roleLabel(accessQuery.data?.role)}</Badge>{multiBranchEnabled && (sitesQuery.data?.length ?? 0)>1 ? <select aria-label="اختيار الفرع للإجراءات السريعة" value={String(siteId ?? "")} onChange={(event) => { setSiteId(Number(event.target.value)); setIsEditing(false); }} className="h-10 max-w-56 rounded-xl border border-white/10 bg-[#0D1117]/80 px-3 text-sm font-bold text-slate-200 outline-none focus:border-[#F5B800]/70">{(sitesQuery.data ?? []).map((site) => <option className="bg-[#111823]" value={site.id} key={site.id}>{site.name}</option>)}</select> : null}<Button type="button" onClick={openEditor} disabled={!siteId || accessQuery.isLoading || preferencesQuery.isLoading || preferencesLoadError || savePreferences.isPending || !isOnline || isChecking} variant="outline" className="border-[#F5B800]/35 text-[#F5B800] hover:bg-[#F5B800]/10 hover:text-[#ffd23f]"><Settings2 className="ml-2 h-4 w-4" />تخصيص اختصاراتي</Button></div></div></div>{multiBranchEnabled ? <div className="relative border-t border-white/8 bg-black/10 px-6 py-3 text-xs text-slate-500">النطاق الحالي: <strong className="font-bold text-slate-300">{selectedSite?.name ?? "جارٍ تحديد الفرع"}</strong> — تُحفظ اختصاراتك بشكل مستقل لكل فرع.</div> : null}</header>

    {siteId && user?.openId && mayReceiveDeposit && isOnline && !isChecking && !depositScope ? (
      <Button type="button" className="bg-[#F5B800] text-[#0D1117]" onClick={() => setDepositScope({siteId, authUserId:user.openId})}>
        <WalletCards className="ml-2 h-4 w-4" />تسجيل تأمين
      </Button>
    ) : null}
    {depositScope ? <QuickSecurityDepositDialog siteId={depositScope.siteId} authUserId={depositScope.authUserId}
      scopeActive={siteId === depositScope.siteId && user?.openId === depositScope.authUserId}
      online={isOnline && !isChecking && mayReceiveDeposit} onClose={() => setDepositScope(null)} /> : null}

    {!isOnline && hasUsableSnapshot ? <Card role="status" className="border-amber-300/25 bg-amber-300/[.04] shadow-panel"><CardContent className="p-4 text-sm leading-6 text-amber-100">الاتصال متوقف؛ نعرض صلاحيات واختصارات سبق تحميلها في هذه الجلسة فقط. حفظ التفضيلات متوقف حتى عودة الاتصال، وأي رفض صريح من الخادم يخفي هذه اللقطة.</CardContent></Card> : null}

    {isEditing && !preferencesLoadError && isOnline && !isChecking ? <Card className="border-[#F5B800]/25 bg-[#111823] shadow-panel"><CardContent className="p-5 sm:p-6"><div className="flex flex-col gap-3 border-b border-white/8 pb-4 sm:flex-row sm:items-start sm:justify-between"><div><h2 className="font-bold text-white">تخصيص اختصاراتي</h2><p className="mt-1 text-sm leading-6 text-slate-400">اختر ما تريد ظهوره ورتبه بسهمي الأعلى والأسفل. يتم الحفظ لهذا الفرع وهذا المستخدم فقط.</p></div><Badge className="w-fit bg-[#F5B800]/10 text-[#F5B800]">{draftActionIds.length} مختصرات</Badge></div><div className="mt-5 grid gap-3 lg:grid-cols-2">{allowedActions.map((action) => { const Icon = action.icon; const selected = draftActionIds.includes(action.id); const position = draftActionIds.indexOf(action.id); return <div key={action.id} className={`flex items-center gap-3 rounded-xl border p-3 transition ${selected ? "border-[#F5B800]/45 bg-[#F5B800]/[.055]" : "border-white/8 bg-white/[.018]"}`}><button type="button" aria-label={`${selected ? "إزالة" : "إضافة"} ${action.label}`} onClick={() => toggleAction(action.id)} className={`grid h-9 w-9 shrink-0 place-items-center rounded-lg border transition ${selected ? "border-[#F5B800]/60 bg-[#F5B800] text-[#0D1117]" : "border-white/10 bg-white/[.04] text-slate-400 hover:border-[#F5B800]/50 hover:text-[#F5B800]"}`}>{selected ? <Check className="h-4 w-4" /> : <Icon className="h-4 w-4" />}</button><button type="button" onClick={() => toggleAction(action.id)} className="min-w-0 flex-1 text-right"><span className="block font-bold text-white">{action.label}</span><span className="mt-0.5 block truncate text-xs text-slate-500">{action.description}</span></button>{selected ? <div className="flex shrink-0 flex-col gap-1"><button type="button" aria-label={`رفع ${action.label}`} disabled={position === 0} onClick={() => moveAction(action.id, -1)} className="rounded p-1 text-slate-400 transition hover:bg-white/8 hover:text-[#F5B800] disabled:cursor-not-allowed disabled:opacity-30"><ArrowUp className="h-4 w-4" /></button><button type="button" aria-label={`خفض ${action.label}`} disabled={position === draftActionIds.length - 1} onClick={() => moveAction(action.id, 1)} className="rounded p-1 text-slate-400 transition hover:bg-white/8 hover:text-[#F5B800] disabled:cursor-not-allowed disabled:opacity-30"><ArrowDown className="h-4 w-4" /></button></div> : null}</div>; })}</div><div className="mt-5 flex flex-col-reverse gap-2 border-t border-white/8 pt-4 sm:flex-row sm:items-center sm:justify-between"><button type="button" onClick={() => setDraftActionIds(allowedIds)} className="text-sm font-bold text-slate-400 transition hover:text-white">استعادة الاختصارات الافتراضية</button><div className="flex gap-2"><Button type="button" variant="outline" onClick={() => setIsEditing(false)} className="border-white/10 text-slate-300 hover:bg-white/5 hover:text-white">إلغاء</Button><Button type="button" disabled={savePreferences.isPending || !draftActionIds.length || !isOnline || isChecking} onClick={() => savePreferences.mutate({ siteId: siteId!, actionIds: draftActionIds })} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">{savePreferences.isPending ? "جارٍ الحفظ…" : "حفظ اختصاراتي"}</Button></div></div></CardContent></Card> : null}

    {isChecking ? <Card role="status" className="border-sky-400/25 bg-[#111823] shadow-panel"><CardContent className="p-6"><h2 className="font-bold text-white">نتحقق من اتصال خادم PowerHub</h2><p className="mt-2 text-sm leading-7 text-slate-400">لن نعتبر الفرع غير موجود أثناء الفحص، ولن نعرض إجراءات تشغيلية قبل إتاحة بيانات الصلاحيات.</p></CardContent></Card> : showOfflineRecovery ? <Card role="status" className="border-amber-300/25 bg-[#111823] shadow-panel"><CardContent className="p-6"><h2 className="font-bold text-white">مسارات آمنة أثناء انقطاع الاتصال</h2><p className="mt-2 text-sm leading-7 text-slate-400">لم تتوفر صلاحيات وتفضيلات قابلة للتحقق في هذه الجلسة، لذلك لم نعرض إجراءات تشغيلية افتراضية. يمكنك الوصول إلى المسودات المحلية؛ أي اعتماد أو ترحيل نهائي يبقى خاضعًا للخادم.</p><div className="mt-4 flex flex-wrap gap-2"><Button type="button" onClick={() => setLocation("/offline-sync")} className="bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]">مركز المسودات دون اتصال</Button><Button type="button" variant="outline" onClick={() => setLocation("/workspace")} className="border-white/10 text-slate-200 hover:bg-white/5">العودة إلى لوحة التحكم</Button></div></CardContent></Card> : preferencesLoadError ? <Card role="alert" className="border-rose-400/25 bg-rose-400/[.05] shadow-panel"><CardContent className="p-6"><h2 className="font-bold text-rose-100">{authorizationDenied ? "رفض الخادم الوصول إلى هذا الفرع" : "تعذر تحميل الإجراءات أو صلاحيات الفرع"}</h2><p className="mt-2 text-sm leading-6 text-slate-400">{authorizationDenied ? "أخفينا الاختصارات السابقة لأن الخادم رفض الوصول؛ لا نستخدم صلاحيات أو بيانات محفوظة لتجاوز هذا القرار." : "لم نعرض اختصارات افتراضية لأن بيانات الوصول والتفضيلات لم تُحمّل بنجاح. أعد المحاولة قبل استخدام الإجراءات."}</p><Button type="button" variant="outline" onClick={() => { void sitesQuery.refetch(); if (siteId) { void accessQuery.refetch(); void preferencesQuery.refetch(); } }} className="mt-4 border-rose-300/30 text-rose-100 hover:bg-rose-300/10">إعادة المحاولة</Button></CardContent></Card> : accessQuery.isLoading || sitesQuery.isLoading || preferencesQuery.isLoading ? <section className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">{Array.from({ length: 6 }, (_, index) => <Card key={index} className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="h-44 animate-pulse p-5"><div className="h-11 w-11 rounded-xl bg-white/10" /><div className="mt-5 h-4 w-32 rounded bg-white/10" /><div className="mt-3 h-3 w-full rounded bg-white/5" /></CardContent></Card>)}</section> : !siteId ? <Card className="border-amber-300/25 bg-amber-300/[.05] shadow-panel"><CardContent className="p-6 text-center"><h2 className="font-bold text-amber-100">لا يوجد فرع تشغيلي محدد</h2><p className="mt-2 text-sm text-slate-400">أضف فرعاً أو اطلب الوصول إلى فرع قبل بدء العمليات اليومية.</p>{multiBranchEnabled ? <Button className="mt-5 bg-[#F5B800] font-bold text-[#0D1117] hover:bg-[#ffd23f]" onClick={() => setLocation("/branches")}>إدارة الأفرع</Button> : null}</CardContent></Card> : <><section aria-label="الإجراءات الأساسية" className="grid gap-4 sm:grid-cols-2 xl:grid-cols-3">{selectedPrimaryActions.map((action) => { const Icon = action.icon; const tone = toneClasses[action.tone]; return <button key={action.id} type="button" onClick={() => setLocation(action.path)} className={`group min-h-44 rounded-2xl border ${tone.border} bg-[#111823] p-5 text-right shadow-panel transition duration-200 ${tone.hover} active:scale-[.985] focus:outline-none focus-visible:ring-2 focus-visible:ring-[#F5B800]`}><div className="flex items-start justify-between gap-4"><span className={`grid h-11 w-11 place-items-center rounded-xl ${tone.icon}`}><Icon className="h-5 w-5" /></span><span className={`text-[11px] font-bold ${tone.label}`}>{action.group}</span></div><h2 className="mt-5 text-lg font-extrabold text-white">{action.label}</h2><p className="mt-2 text-sm leading-6 text-slate-400">{action.description}</p><span className={`mt-4 flex items-center gap-1 text-sm font-bold ${tone.label}`}>فتح الإجراء <ArrowLeft className="h-4 w-4 transition-transform group-hover:-translate-x-1" /></span></button>; })}</section>{!selectedPrimaryActions.length ? <Card className="border-white/8 bg-[#111823]"><CardContent className="p-8 text-center"><h2 className="font-bold text-white">لا توجد اختصارات مفضلة ظاهرة</h2><p className="mt-2 text-sm text-slate-400">افتح تخصيص اختصاراتي لاختيار إجراء واحد على الأقل.</p></CardContent></Card> : null}
      <section><Card className="border-white/8 bg-[#111823] shadow-panel"><CardContent className="p-5 sm:p-6"><div className="flex items-center justify-between"><div><h2 className="font-bold text-white">اختصارات المراجعة والمتابعة</h2><p className="mt-1 text-sm text-slate-400">انتقل إلى السجلات والبيانات المساندة دون العودة إلى القائمة الجانبية.</p></div><FileText className="h-5 w-5 text-[#F5B800]" /></div><div className="mt-5 grid gap-3 sm:grid-cols-2 lg:grid-cols-4">{visibleSupportActions.map((action) => { const Icon = action.icon ?? FileText; return <button key={action.id} type="button" onClick={() => setLocation(action.path)} className="group flex items-start gap-3 rounded-xl border border-white/8 bg-white/[.018] p-4 text-right transition hover:border-[#F5B800]/35 hover:bg-[#F5B800]/[.045] active:scale-[.985]"><span className="grid h-9 w-9 shrink-0 place-items-center rounded-lg bg-[#F5B800]/10 text-[#F5B800]"><Icon className="h-4 w-4" /></span><span><span className="block font-bold text-white">{action.label}</span><span className="mt-1 block text-xs leading-5 text-slate-500">{action.description}</span></span></button>; })}</div></CardContent></Card></section></>}</main></DashboardLayout>;
}
