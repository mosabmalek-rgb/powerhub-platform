import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
import {inspectHostedImport} from "./pr359-cba-audit-hosted-import.mjs";

const digest = value => createHash("sha256").update(value).digest("hex");
const support = "chat_create_inbox_notification_for_message";
const provisioning = "powerhub_admin_complete_generator_owner_provisioning";
const oldSupport = "FROM private.chat_support_user_ids() AS support_user";
const oldProvisioning = `insert into public.tenants(name,slug,status)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end)`;
const newProvisioning = `insert into public.tenants(name,slug,status,package_code)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end,v_package_code)`;
const repairs = [
 ["public","powerhub_save_tenant_tweetsms_account",8,"e78cfe644bc00d8bb85f2b09ff9765da1bb6a4be9b4d84329e13b25bdcf98747","18900b2ee4314268a3957e95ad74622de1458f389ca4cbb3e61341653693097f","  v_exists := found;\n  if v_exists then\n","  v_exists := found;\n  if v_exists then\n  if v_account.sms_dispatch_lease_until > now() then\n    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';\n  end if;\n"],
 ["public","powerhub_record_tenant_tweetsms_test",6,"88b9c2292fa66bd7e996ad19bd4138f7c0ec0537dba68996a67cbc4e9bd25bf1","c9de9e4e8f6b9d15f214a43544056e0336a8fba9a4e0a20aa8111da51cfaee01","  if not found then raise exception 'TWEETSMS_ACCOUNT_NOT_FOUND' using errcode = 'P0001'; end if;\n","  if not found then raise exception 'TWEETSMS_ACCOUNT_NOT_FOUND' using errcode = 'P0001'; end if;\n  if v_account.sms_dispatch_lease_until > now() then\n    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';\n  end if;\n"],
 ["private","chat_broadcast_message_event",0,"7a9a2182b1b222930e5411cbcbf9243eeb0ca15282fd448c78ec6b8d2bf3b3d5","1cb4879834aad01e86abc4a7908782af88990527fe1d8fcf647f6f2dd3e8ad93",`
begin
  perform realtime.broadcast_changes(
    'chat:conversation:' || new.conversation_id::text,
    'chat_message',
    'INSERT',
    'chat_messages',
    'public',
    new,
    old,
    'ROW'
  );
  return new;
end;
`,`
declare v_topic text;
begin
  if new.visibility = 'public' then
    v_topic := 'chat:conversation:' || new.conversation_id::text;
  elsif new.visibility = 'internal' and exists (
    select 1 from public.chat_conversations c
    where c.id=new.conversation_id and c.tenant_id=new.tenant_id and c.conversation_type='support'
  ) then
    v_topic := 'chat:support:queue';
  else
    return new;
  end if;
  -- Broadcast only an invalidation; the browser reads the actual row under RLS.
  perform realtime.send(jsonb_build_object(
    'message_id',new.id,'conversation_id',new.conversation_id,'created_at',new.created_at
  ),'chat_message',v_topic,true);
  return new;
end;
`],
 ["private","chat_broadcast_receipt_event",0,"ac85678593afec36e5edaf09f6fb502380228903f001b46e2a55c55d2bf4b758","b6966acd16d47244a6bf3aeac737c87ade2053a6578b0adf9e444c17ec600a04",`
begin
  perform realtime.broadcast_changes(
    'chat:conversation:' || new.conversation_id::text,
    'chat_receipt',
    'UPDATE',
    'chat_message_receipts',
    'public',
    new,
    old,
    'ROW'
  );
  return new;
end;
`,`
declare v_topic text; v_visibility text; v_conversation_type text;
begin
  if tg_op='UPDATE' then
    if new.delivered_at is not distinct from old.delivered_at
      and new.read_at is not distinct from old.read_at then return new; end if;
  end if;
  select m.visibility,c.conversation_type into v_visibility,v_conversation_type
    from public.chat_messages m
    join public.chat_conversations c on c.id=m.conversation_id and c.tenant_id=m.tenant_id
    where m.id=new.message_id and m.conversation_id=new.conversation_id and m.tenant_id=new.tenant_id;
  if v_visibility='public' then
    v_topic := 'chat:conversation:' || new.conversation_id::text;
  elsif v_visibility='internal' and v_conversation_type='support' then
    v_topic := 'chat:support:queue';
  else
    return new;
  end if;
  -- Only a conversation refresh, never message/recipient IDs or receipt times.
  -- Actual receipt data is read using the caller's existing row authorization.
  perform realtime.send(jsonb_build_object('conversation_id',new.conversation_id),
    'chat_receipt_refresh',v_topic,true);
  return new;
end;
`],
 ["private",support,0,"a983fbae21a5238bf6e75cbe26dc270679c3716ada07ed60b53fc7eddb96dc04","545d8cc8cc8989bc1f60339136b08799aa3784b00bd9db27ea9e4c849b11e7d0",oldSupport,oldSupport+"(id)"],
 ["public",provisioning,20,"f322b06a33c39361810522145735fa4347aa2c41c675b479507daece30365c4e","5e5ca0485fc6ba812c3b836a86152f36e2a3c9a99afa2107ae2ac87f2ed5a117",oldProvisioning,newProvisioning],
 ["public",provisioning,21,"521975a67f051c088bdc4633619274fbcce1d44f3040e8ee0682d3e8d545f812","bd30e4baede462f45c190671b85353d1428fe4511b7de1e0c3cf34ef53504f36",oldProvisioning,newProvisioning],
];
const sections = /^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner: (.+)$/gm;

// Source transformation only. The reviewed archive is not replaced, and this
// returns an inert JSON envelope, not a psql installer or target authorization.
export function composePackageRepairs(input,expectedInputSha256){
 assert.ok(Buffer.isBuffer(input),"verified import bytes required");
 assert.match(expectedInputSha256??"",/^[a-f0-9]{64}$/,"independently supplied import checksum required");
 assert.equal(digest(input),expectedInputSha256,"verified import checksum mismatch");
 const sql = input.toString("utf8");
 assert.deepEqual(Buffer.from(sql),input,"verified import must be valid UTF-8");
 const headers=[...sql.matchAll(sections)];
 const targets=headers.map((m,i)=>({m,end:headers[i+1]?.index??sql.length})).filter(({m})=>
  m[2]==="FUNCTION" && repairs.some(([schema,name])=>m[3]===schema&&m[1].startsWith(name+"(")));
 assert.equal(targets.length,repairs.length,"missing or duplicate verified repair targets");
 const oldAudit=inspectHostedImport(sql);
 assert.equal(oldAudit.supportInbox.result,"SUPPORT_INBOX_REPAIR_REQUIRED");
 assert.ok(oldAudit.isolatedRoutineCount>0,"expected fixture-only protections absent");
 const changes=[];
 for(const {m,end} of targets){
  const [identity,,schema,owner]=m.slice(1);
  assert.equal(owner,"postgres","unreviewed repair target owner");
  const section=sql.slice(m.index+m[0].length,end);
  const expected=repairs.find(([s,name,arity])=>s===schema && identity.startsWith(name+"(") &&
   (identity.endsWith("()")?0:identity.split(",").length)===arity);
  assert.ok(expected,"unexpected repair signature");
  const [,name,arity,before,after,from,to]=expected;
  assert.ok(!changes.some(x=>x.schema===schema&&x.identity===identity),"duplicate repair signature");
  const create=section.indexOf("\nCREATE FUNCTION "+schema+"."+name+"(");
  assert.ok(create>=0,"missing exact CREATE FUNCTION");
  const body=/\bAS (\$[a-zA-Z0-9_]*\$)([\s\S]*?)\1;/.exec(section.slice(create));
  assert.ok(body,"missing exact function body");
  const [bodyDeclaration,delimiter,original]=body;
  assert.equal(digest(original),before,"archived repair target body drift");
  assert.equal(original.split(from).length,2,"repair fragment missing or ambiguous");
  const repaired=original.replace(from,to);
  assert.equal(digest(repaired),after,"composed repair body digest mismatch");
  const offset=m.index+m[0].length+create+body.index+bodyDeclaration.indexOf(delimiter)+delimiter.length;
  assert.equal(sql.slice(offset,offset+original.length),original);
  changes.push({schema,identity,arity,before,after,offset,original,repaired});
 }
 let draft=sql;
 for(const x of changes.slice().sort((a,b)=>b.offset-a.offset)){
  draft=draft.slice(0,x.offset)+x.repaired+draft.slice(x.offset+x.original.length);
 }
 const draftAudit=inspectHostedImport(draft);
 assert.deepEqual({...draftAudit,supportInbox:oldAudit.supportInbox},oldAudit,"unrelated hosted import audit changed");
 assert.equal(draftAudit.supportInbox.result,"SUPPORT_INBOX_CORRECTED_IN_IMPORT");
 assert.equal(draftAudit.hostedInstallApproved,false);
 return {
  format:"powerhub-cba-package-repair-source-draft-v1",inputSha256:expectedInputSha256,draftSha256:digest(draft),
  changes:changes.map(({schema,identity,before,after})=>({schema,identity,before,after})),
  remainingFixtureOnlyRoutines:draftAudit.isolatedRoutineCount,
  hostedInstallAuthorized:false,releaseAuthorized:false,disposableRestoreVerified:false,
  draftSql:draft,
 };
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 try{
  assert.equal(process.argv.length,4,"provide archive SQL path and independently verified SHA-256");
  console.log(JSON.stringify(composePackageRepairs(readFileSync(process.argv[2]),process.argv[3])));
 }catch(error){
  // Do not dump assertion values or partial SQL to stderr.
  console.error(error.message.split("\n")[0]); process.exitCode=1;
 }
}
