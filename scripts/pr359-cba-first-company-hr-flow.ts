import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall=(route:string,bearer:string,input?:object,mutation?:boolean)=>
  Promise<{status:number;data?:any;error?:unknown;code?:string}>;

// Ordinary HR preparation through the existing disposable owner harness.
// No real employee identity or payment, no additional account or privilege.
export async function verifyFirstCompanyHrFlow(
  ownerCall:OwnerCall,bearer:string,siteId:number,tenantId:number,
  cloneSql:(query:string)=>Promise<string>,
  nativeReportContext?:{ownerId:number;setStage:(stage:string)=>void;approver?:{userId:number;approve:(payrollRunId:number)=>Promise<{status:number;data?:any;code?:string}>}},
) {
  const positiveId=(value:unknown)=>{
    const id=Number(value);
    assert.ok(Number.isSafeInteger(id)&&id>0);
    return id;
  };
  [siteId,tenantId].forEach(positiveId);
  const request=async(procedure:string,input:object,mutation=false)=>{
    nativeReportContext?.setStage("ordinary-hr-"+procedure);
    const result=await ownerCall("powerhub.hr."+procedure,bearer,input,mutation);
    if(nativeReportContext)console.log("PR359_CBA_NATIVE_HR_ROUTE route="+procedure+" http="+result.status);
    assert.equal(result.status,200,"first-company HR workflow: "+procedure);
    assert.ok(result.data!==null&&result.data!==undefined);
    return result.data;
  };
  const cashBoundary=()=>cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT coalesce(sum(amount),0) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.expenses WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`);
  const before=await cashBoundary();
  const date=new Date().toISOString().slice(0,10),period=date.slice(0,7);
  const name="CB-A Fixture Worker "+randomUUID().slice(0,8);
  const created=await request("createEmployee",{
    siteId,fullName:name,jobTitle:"worker",employmentStatus:"active",contractType:"monthly",
    baseWage:20,hireDate:date,notes:"Synthetic HR test employee",
  },true);
  const employeeId=positiveId(created.id);
  const employeeRows=async()=>request("listEmployees",{siteId,search:name,employmentStatus:"active",jobTitle:"worker"});
  const employee=(await employeeRows()).filter((row:{id:number})=>row.id===employeeId);
  assert.equal(employee.length,1);
  assert.deepEqual([employee[0].fullName,employee[0].tenantId,employee[0].siteId,employee[0].linkedUserId,
    employee[0].contractType,Number(employee[0].baseWage)],[name,tenantId,siteId,null,"monthly",20]);

  const attendance={siteId,employeeId,workDate:date,regularHours:8,overtimeHours:0,absentDays:0,notes:"Synthetic day"};
  assert.equal((await request("upsertAttendance",attendance,true)).success,true);
  // Ordinary attendance upsert for the same date updates one record.
  assert.equal((await request("upsertAttendance",{...attendance,overtimeHours:1},true)).success,true);
  const rows=await request("listAttendance",{siteId,employeeId,fromDate:date,toDate:date});
  assert.equal(rows.length,1);
  const row=rows[0];
  assert.deepEqual([row.attendance.employeeId,row.attendance.tenantId,row.attendance.siteId,
    Number(row.attendance.regularHours),Number(row.attendance.overtimeHours),Number(row.attendance.absentDays),
    row.employee.fullName],[employeeId,tenantId,siteId,8,1,0,name]);

  const previous=await request("listPayrollRuns",{siteId,period});
  assert.equal(previous.length,0,"disposable first-company month must start without payroll");
  const draft=await request("createPayrollDraft",{siteId,period,items:[{
    employeeId,extraAmount:2,advanceDeduction:0,otherDeduction:1,notes:"Synthetic payroll draft",
  }]},true);
  const payrollRunId=positiveId(draft.id);
  assert.equal(Number(draft.totalNet),21);
  const readRun=async()=>{
    const runs=await request("listPayrollRuns",{siteId,period});
    assert.equal(runs.length,1);
    assert.equal(runs[0].id,payrollRunId);
    return runs[0];
  };
  const run=await readRun();
  assert.deepEqual([run.tenantId,run.siteId,run.status,Number(run.totalGross),Number(run.totalDeductions),
    Number(run.totalNet),run.paidAt,run.paidFromAccountId],[tenantId,siteId,"draft",22,1,21,null,null]);
  const details=await request("getPayrollDetails",{siteId,payrollRunId});
  assert.equal(details.length,1);
  const detail=details[0];
  assert.deepEqual([detail.item.payrollRunId,detail.item.employeeId,detail.employee.fullName,
    Number(detail.item.baseAmount),Number(detail.item.extraAmount),Number(detail.item.advanceDeduction),
    Number(detail.item.otherDeduction),Number(detail.item.netAmount)],[payrollRunId,employeeId,name,20,2,0,1,21]);
  const overview=await request("overview",{siteId,period});
  assert.deepEqual([overview.payroll.count,overview.payroll.totalGross,overview.payroll.totalDeductions,overview.payroll.totalNet],[1,22,1,21]);
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.employees WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${employeeId} AND linked_user_id IS NULL),
    (SELECT count(*) FROM public.employee_attendance WHERE tenant_id=${tenantId} AND site_id=${siteId} AND employee_id=${employeeId} AND regular_hours=8 AND overtime_hours=1),
    (SELECT count(*) FROM public.employee_attendance WHERE tenant_id=${tenantId} AND site_id=${siteId} AND employee_id=${employeeId}),
    (SELECT count(*) FROM public.payroll_runs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${payrollRunId} AND status='draft' AND total_net=21),
    (SELECT count(*) FROM public.payroll_items WHERE payroll_run_id=${payrollRunId} AND employee_id=${employeeId} AND net_amount=21)
  )`),"1|1|1|1|1");
  assert.equal(await cashBoundary(),before,"creating an unpaid payroll draft must not move cash");


  const nativeReport=async(expected:"draft"|"cancelled"|"approved")=>{
    if(!nativeReportContext)return;
    nativeReportContext.setStage("ordinary-hr-financial-review-"+expected);
    const report=await ownerCall("powerhub.reports.payrollAccrualReview",bearer,{siteId,period});
    assert.equal(report.status,200,"ordinary scoped payroll financial review");
    assert.equal(report.data.scopeSiteId,siteId);
    assert.equal(report.data.period,period);
    assert.deepEqual(report.data.counts,expected==="draft"?{draft:1,approved:0,paid:0,cancelled:0}:expected==="approved"?{draft:0,approved:1,paid:0,cancelled:0}:{draft:0,approved:0,paid:0,cancelled:1});
    assert.deepEqual([report.data.draftGross,report.data.approvedGross,report.data.approvedNet,report.data.paidGross,report.data.paidNet,report.data.paidDeductions,report.data.approvedAndPaidGross,report.data.matchedNetExpense],
      [expected==="draft"?22:0,expected==="approved"?22:0,expected==="approved"?21:0,0,0,0,expected==="approved"?22:0,0]);
    assert.deepEqual(report.data.reconciliationIssues,[]);
    assert.equal(report.data.readyForProfitStatement,false);
    if(expected!=="approved"){
      const position=await ownerCall("powerhub.reports.currentPosition",bearer,{siteId});
      assert.equal(position.status,200);
      assert.equal(position.data.approvedPayrollPayable,0,"draft or cancelled payroll is not an approved liability");
    }
    assert.equal(await cashBoundary(),before);
  };
  await nativeReport("draft");
  if(nativeReportContext){
    const ownerId=positiveId(nativeReportContext.ownerId);
    nativeReportContext.setStage("ordinary-hr-owner-approval-denial-before");
    const draftBoundary=()=>cloneSql(`SELECT concat_ws('|',
      (SELECT count(*) FROM public.payroll_runs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${payrollRunId} AND status='draft' AND created_by_user_id=${ownerId} AND approved_by_user_id IS NULL AND paid_at IS NULL),
      (SELECT count(*) FROM public.payroll_items WHERE payroll_run_id=${payrollRunId} AND employee_id=${employeeId} AND net_amount=21),
      (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND entity_type='payroll_run' AND entity_id='${payrollRunId}' AND action='approve')
    )`);
    assert.equal(await draftBoundary(),"1|1|0");
    nativeReportContext.setStage("ordinary-hr-owner-approval-denial");
    // This is the ordinary creator's action only; it must be refused.
    // Do not invoke a new actor, second approval, payout or permanent lane.
    const denied=await ownerCall("powerhub.hr.approvePayroll",bearer,{siteId,payrollRunId},true);
    console.log("PR359_CBA_NATIVE_HR_CREATOR_APPROVAL http="+denied.status);
    assert.equal(denied.status,403);
    assert.equal(denied.code,"FORBIDDEN");
    assert.equal(await draftBoundary(),"1|1|0");
    assert.equal(await cashBoundary(),before);
  }

  if(nativeReportContext?.approver){
    const approver=nativeReportContext.approver;
    const approverId=positiveId(approver.userId),ownerId=positiveId(nativeReportContext.ownerId);
    assert.notEqual(approverId,ownerId);
    nativeReportContext.setStage("ordinary-hr-independent-approval");
    const approved=await approver.approve(payrollRunId);
    console.log("PR359_CBA_NATIVE_HR_INDEPENDENT_APPROVAL http="+approved.status);
    assert.equal(approved.status,200);
    assert.deepEqual(approved.data,{success:true});
    const row=await readRun();
    assert.deepEqual([row.status,row.createdByUserId,row.approvedByUserId,Number(row.totalGross),Number(row.totalNet),row.paidAt,row.paidFromAccountId],
      ["approved",ownerId,approverId,22,21,null,null]);
    nativeReportContext.setStage("ordinary-hr-independent-approval-custody");
    assert.equal(await cloneSql(`SELECT concat_ws('|',
      (SELECT count(*) FROM public.payroll_runs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${payrollRunId} AND status='approved' AND created_by_user_id=${ownerId} AND approved_by_user_id=${approverId} AND paid_at IS NULL AND paid_from_account_id IS NULL AND total_net=21),
      (SELECT count(*) FROM public.payroll_items WHERE payroll_run_id=${payrollRunId} AND employee_id=${employeeId} AND net_amount=21),
      (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND user_id=${approverId} AND entity_type='payroll_run' AND entity_id='${payrollRunId}' AND action='approve')
    )`),"1|1|1");
    await nativeReport("approved");
    assert.equal(await cashBoundary(),before);
    console.log("PR359_CBA_NATIVE_LOCAL_HR_INDEPENDENT_APPROVAL_PASS creator_denied=true separate_accountant=true approved_unpaid=true gross_22=true net_21=true audit_once=true report_verified=true cash_unchanged=true payroll_payment_tested=false hosted=false release_authorized=false");
    return;
  }
  // A single owner legitimately prepares or cancels, but cannot approve
  // their own draft. No additional actor or positive approval is attempted.
  assert.equal((await request("cancelPayrollDraft",{siteId,payrollRunId},true)).success,true);
  const cancelled=await readRun();
  assert.deepEqual([cancelled.status,cancelled.paidAt,cancelled.paidFromAccountId],["cancelled",null,null]);
  assert.equal(await cashBoundary(),before,"cancelled unpaid payroll must not move cash or enqueue messages");
  await nativeReport("cancelled");
  if(nativeReportContext)console.log("PR359_CBA_NATIVE_LOCAL_HR_DRAFT_REPORT_PASS ordinary_employee=true attendance_upsert_single=true draft_gross=22 net=21 draft_liability_zero=true creator_approval_denied=true cancelled_report=true cash_unchanged=true positive_approval_tested=false payroll_payment_tested=false hosted=false release_authorized=false");
  console.log("PR359_CBA_FIRST_COMPANY_HR_FLOW_PASS mounted_owner=true synthetic_employee=true attendance_upsert_single=true payroll_draft_gross=22 deductions=1 net=21 overview=true cancelled_unpaid=true cash_unchanged=true "+(nativeReportContext?"positive_approval_not_exercised=true creator_denial_exercised=true":"approval_not_exercised=true")+" hosted=false release_authorized=false");
}
