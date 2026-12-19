// Read-only evidence from the existing correction-readiness RPC.
 // The candidate contracts do not authorize posting through HTTP.
import {decimalAmountToMinorUnits} from "./decimal-money";
type Money=number|string;
type Base={requiresOperationalCorrection:true;executionAuthorized:false;sourceAmount:Money|null};
export type DepositCorrectionEvidence=Base&(
 {kind:"RECEIPT";dependentAllocationCount:number;dependentAllocationAmount:Money}|
 {kind:"REFUND";allocationCount:number}|
 {kind:"APPLICATION";invoiceId:number|null}
);
const object=(x:unknown):x is Record<string,unknown>=>!!x&&typeof x==="object"&&!Array.isArray(x);
const id=(x:unknown)=>typeof x==="number"&&Number.isSafeInteger(x)&&x>0;
const count=(x:unknown)=>typeof x==="number"&&Number.isSafeInteger(x)&&x>=0;
function money(x:unknown,allowZero:boolean):x is Money{
 if((typeof x!=="number"&&typeof x!=="string")||!/^\d+(?:\.\d{1,2})?$/.test(String(x)))return false;
 try {
  const n=decimalAmountToMinorUnits(x);
  return n<=BigInt(Number.MAX_SAFE_INTEGER)&&(allowZero?n>=0n:n>0n);
 } catch{return false;}
}
function exactKeys(x:Record<string,unknown>,keys:string[]){
 return Object.keys(x).every(k=>keys.includes(k))&&keys.every(k=>Object.hasOwn(x,k));
}
export function validDepositCorrectionEvidence(row:Record<string,unknown>):boolean{
 const x=row.depositCorrection;
 // Backward-compatible with pre-candidate readiness reports. Absence is
 // never evidence that a correction is ready or authorized.
 if(x===undefined||x===null)return true;
 if(!object(x)||x.requiresOperationalCorrection!==true||x.executionAuthorized!==false
 ||(x.sourceAmount!==null&&!money(x.sourceAmount,false))
 ||row.canReverseGLDirectly!==false||row.accountingCertification!=="NOT_CERTIFIED"
 ||typeof row.sourceId!=="string"||!id(Number(row.sourceId))||!/^[1-9]\d*$/.test(row.sourceId))return false;
 const base=["kind","requiresOperationalCorrection","executionAuthorized","sourceAmount"];
 switch(x.kind){
  case "RECEIPT":
   return row.sourceType==="payment"&&exactKeys(x,[...base,"dependentAllocationCount","dependentAllocationAmount"])
    &&count(x.dependentAllocationCount)&&money(x.dependentAllocationAmount,true)
    &&((x.dependentAllocationCount===0)===(decimalAmountToMinorUnits(x.dependentAllocationAmount)===0n));
  case "REFUND":
   return row.sourceType==="payment"&&exactKeys(x,[...base,"allocationCount"])&&count(x.allocationCount);
  case "APPLICATION":
   return row.sourceType==="deposit_application"&&exactKeys(x,[...base,"invoiceId"])
    &&(x.invoiceId===null||id(x.invoiceId))
    &&((x.invoiceId===null)===(x.sourceAmount===null));
  default:return false;
 }
}
