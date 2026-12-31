import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall=(route:string,bearer:string,input?:object,mutation?:boolean)=>
  Promise<{status:number;data?:any;error?:unknown}>;

// Ordinary HR preparation through the existing disposable owner harness.
// No real employee identity or payment, no additional account or privilege.
export async function verifyFirstCompanyHrFlow(
  ownerCall:OwnerCall,bearer:string,siteId:number,tenantId:number,
  cloneSql:(query:string)=>Promise<string>,
) {
  const positiveId=(value:unknown)=>{
    const id=Number(value);
    assert.ok(Number.isSafeInteger(id)&&id>0);
    return id;
  };
  [siteId,tenantId].forEach(positiveId);
  const request=async(procedure:string,input:object,mutation=false)=>{
    const result=await ownerCall("powerhub.hr."+procedure,bearer,input,mutation);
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

  // A single owner legitimately prepares or cancels, but cannot approve
  // their own draft. Do not attempt approval or simulate a second approver.
  assert.equal((await request("cancelPayrollDraft",{siteId,payrollRunId},true)).success,true);
  const cancelled=await readRun();
  assert.deepEqual([cancelled.status,cancelled.paidAt,cancelled.paidFromAccountId],["cancelled",null,null]);
  assert.equal(await cashBoundary(),before,"cancelled unpaid payroll must not move cash or enqueue messages");
  console.log("PR359_CBA_FIRST_COMPANY_HR_FLOW_PASS mounted_owner=true synthetic_employee=true attendance_upsert_single=true payroll_draft_gross=22 deductions=1 net=21 overview=true cancelled_unpaid=true cash_unchanged=true approval_not_exercised=true hosted=false release_authorized=false");
}
