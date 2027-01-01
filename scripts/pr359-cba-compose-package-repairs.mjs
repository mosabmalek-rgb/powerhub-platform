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
 ["public","powerhub_staff_reset_password_begin",4,"b6eadbd631584a52769a4948069b172353d7cde7090ffd31cbe0cc6f190e4ce7","558f4e7e392b0bf17d40ee56171d35596090c369d3bed7ae4556d0bf91a226f2",[
  ["where tenant_id=p_tenant_id and status='pending' and expires_at<=now();","where tenant_id=p_tenant_id and status='pending' and staff_password_reset_intents.expires_at<=now();"],
  ["select auth_user_id into v_auth_user_id","select users.auth_user_id into v_auth_user_id"]]],
 ["public","powerhub_maintenance_transition_work_order",12,"4ed868d63848e0a32860b3ee7b87edd5f47cceb680e1b51017029d4ed43cf67a","725f11f91c58955ca72affdf3f8ac63b2635bdf3a87578cf09419b650e8a3c11","and a.action='transition_operation'\n    for update;","and a.action='transition_operation';"],
 ["public","powerhub_queue_payment_sms",8,"a5ffe86932c8b01e403ea1c12a6f11fba258c77eff2adb0e10327038df0e76ea","81720724e43b4d8fbedb245e50a7d252b702f87822564f37efb4644bbe2b4ed0","pg_advisory_xact_lock(p_tenant_id, hashtext(trim(p_operation_key)))","pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(pg_catalog.format('powerhub:payment-sms:%s:%s', p_tenant_id, trim(p_operation_key)), 0))"],
 ["public","powerhub_finalize_expired_subscriber_purge",1,"afe0edde30d3df3c426587a831988bb07daf7169704a65b864ed2458414664e6","7294da06c33065191496d4fc8202ca45c2f2d0a38eb5e86d456f19081e937612",[["declare v_rids bigint[];","declare v_rids bigint[]; v_tenant_id bigint; v_site_id bigint;"],[" perform 1 from public.subscribers where id=p_subscriber_id"," select s.tenant_id,s.site_id into v_tenant_id,v_site_id from public.subscribers s where s.id=p_subscriber_id"],[" delete from public.offline_sync_operations where entity_type in('subscriber','meter_reading') and entity_id=p_subscriber_id;"," delete from public.offline_sync_operations o\n  where o.tenant_id=v_tenant_id and o.site_id=v_site_id\n    and ((o.entity_type='subscriber' and o.entity_id=p_subscriber_id)\n      or (o.entity_type='meter_reading' and o.entity_id=any(v_rids)));"]]],
 ["public","powerhub_create_payment",16,"a6a333fcc66ebd2c89e27ab0177330d571e5c5945e7428fabb5c9a6c4bdcf7da","9e577cec9ff0583e3af88d8409fca7d7d92c2a44f97910f75882a66f4a3879c0",[["  perform pg_advisory_xact_lock(hashtext(p_payment_no));\n",""],["  if p_collector_session_id is not null then\n","  perform pg_advisory_xact_lock(hashtext(p_payment_no));\n  if exists(select 1 from public.payments where payment_no=p_payment_no) then raise exception 'DUPLICATE_PAYMENT_NO' using errcode='P0001'; end if;\n  if p_collector_session_id is not null then\n"]]],
 ["public","powerhub_create_payment_with_discount",18,"18015e692dbe77be92a41cde61e11d8e18f089c097f272bd383e9ed6de381389","f94b911789e4e08664e1f64c76f01564f67a8dbd41f519b492fa6836cb8885dc",[["  perform pg_advisory_xact_lock(hashtext(p_payment_no));\n",""],["  if p_collector_session_id is not null then\n","  perform pg_advisory_xact_lock(hashtext(p_payment_no));\n  if exists(select 1 from public.payments where payment_no=p_payment_no) then raise exception 'DUPLICATE_PAYMENT_NO' using errcode='P0001'; end if;\n  if p_collector_session_id is not null then\n"]]],
 ["public","powerhub_refund_subscriber_security_deposit",11,"95ad0a6b125f570fc2cb54b138b13024bff82413d2f20901188609a78fb614ac","3b91661ac04adcdaacdcb17b5b441b0453b73174b446244417176cb7fbaaa9c8",[["    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(p_payment_no));\n",""],["  -- Use the subscriber deposit to settle outstanding invoices in oldest-first order.\n","  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(p_payment_no));\n\n  -- Use the subscriber deposit to settle outstanding invoices in oldest-first order.\n"]]],
 ["public","powerhub_enforce_single_reading_per_cycle",0,"01265c5346308f9e55640e1f916db1bab773539159832a5160c40c54c613b69c","42ed6a36712c0c64c2b0d876a69390b50acd138763211ee0c33dca09e3b2f3b4",[["  v_conflicting_reading_id bigint;\n","  v_conflicting_reading_id bigint;\n  v_mobile_audit_count bigint;\n  v_mobile_audit_matches boolean;\n  v_previous_value numeric;\n"],["\n  return new;\nend;\n","\n  -- Mobile pending rows retain the basis captured at creation/edit. Approval\n  -- must not bless stale consumption after a different cycle was approved.\n  -- The subscriber row lock above serializes approvals and field insertion.\n  IF TG_OP = 'UPDATE' AND old.status = 'pending_review' AND new.status = 'approved' THEN\n    SELECT count(*), coalesce(bool_and(a.user_id = old.entered_by_user_id\n      AND a.after_data->>'clientOperationId' = old.client_operation_id), false)\n    INTO v_mobile_audit_count, v_mobile_audit_matches\n    FROM public.audit_logs a\n    WHERE a.tenant_id = old.tenant_id AND a.entity_type = 'meter_reading'\n      AND a.entity_id = old.id::text AND a.action = 'mobile_create';\n    IF v_mobile_audit_count > 0 THEN\n      IF current_setting('transaction_isolation') IS DISTINCT FROM 'read committed' THEN\n        RAISE EXCEPTION 'MOBILE_READING_CHRONOLOGY_ISOLATION_REQUIRED' USING ERRCODE='25001';\n      END IF;\n      IF v_mobile_audit_count <> 1 OR v_mobile_audit_matches IS DISTINCT FROM true\n        OR new.tenant_id IS DISTINCT FROM old.tenant_id OR new.subscriber_id IS DISTINCT FROM old.subscriber_id\n        OR new.client_operation_id IS DISTINCT FROM old.client_operation_id\n        OR new.entered_by_user_id IS DISTINCT FROM old.entered_by_user_id\n      THEN RAISE EXCEPTION 'MOBILE_READING_PROVENANCE_UNVERIFIED' USING ERRCODE='P0001'; END IF;\n      IF EXISTS (SELECT 1 FROM public.meter_readings r\n        WHERE r.tenant_id = new.tenant_id AND r.subscriber_id = new.subscriber_id\n          AND r.id IS DISTINCT FROM new.id AND r.status = 'approved' AND r.reading_at > new.reading_at)\n      THEN RAISE EXCEPTION 'MOBILE_READING_OUT_OF_ORDER' USING ERRCODE='P0001'; END IF;\n      SELECT r.reading_value INTO v_previous_value\n      FROM public.meter_readings r\n      WHERE r.tenant_id = new.tenant_id AND r.subscriber_id = new.subscriber_id\n        AND r.id IS DISTINCT FROM new.id AND r.status = 'approved'\n      ORDER BY r.reading_at DESC, r.id DESC LIMIT 1;\n      IF new.previous_reading_value IS DISTINCT FROM nullif(coalesce(v_previous_value,0),0)\n      THEN RAISE EXCEPTION 'MOBILE_READING_STALE_BASELINE' USING ERRCODE='P0001'; END IF;\n    END IF;\n  END IF;\n\n  return new;\nend;\n"]]],
 ["public","powerhub_mobile_create_field_reading",16,"8d1e89f33ad5ae32980e82eb37fb5be99e661582b10ef94d0fd5823e76462804","6099017262e541a609292fe9497eeac93bc8bc7435a8a40a9850d8f0486fed6f","  -- Keep mobile's established same-day behavior; the shared cycle trigger\n","  -- A late field row cannot derive consumption from a newer approved reading.\n  -- The subscriber lock is already held; approval's cycle trigger uses the\n  -- same row lock. Read committed is required for a fresh post-lock snapshot.\n  IF current_setting('transaction_isolation') IS DISTINCT FROM 'read committed' THEN\n    RAISE EXCEPTION 'MOBILE_READING_CHRONOLOGY_ISOLATION_REQUIRED' USING ERRCODE='25001';\n  END IF;\n  IF EXISTS (SELECT 1 FROM public.meter_readings r\n    WHERE r.tenant_id=p_tenant_id AND r.subscriber_id=p_subscriber_id\n      AND r.status='approved' AND r.reading_at>p_reading_at)\n  THEN RAISE EXCEPTION 'MOBILE_READING_OUT_OF_ORDER' USING ERRCODE='P0001'; END IF;\n\n  -- Keep mobile's established same-day behavior; the shared cycle trigger\n"],
 ["public","powerhub_claim_sms_notification",2,"a6e10ab983746f8d097d4f23d55e9d0e409e9039a3e68ec01f167f9516f14935","41fd2c7d80bc3d0c61d28ffafc7e594c1db29823ee19ce4fa13604976574c272",[["  if v_account.sms_dispatch_lease_until is not null\n     and v_account.sms_dispatch_lease_until > now() then\n    return;\n  end if;\n","  if v_account.sms_dispatch_lease_until is not null\n     and v_account.sms_dispatch_lease_until > now() then\n    return;\n  end if;\n\n  if current_setting('transaction_isolation') is distinct from 'read committed' then\n    raise exception 'TWEETSMS_CUSTODY_READ_COMMITTED_REQUIRED' using errcode='25001';\n  end if;\n\n  if exists (\n    select 1 from public.notification_messages m\n    where m.tenant_id=v_message.tenant_id and m.id<>v_message.id\n      and m.channel='sms' and m.status in ('processing','needs_review')\n      and m.provider_request_started_at is not null\n  ) then\n    raise exception 'SMS_ACCOUNT_UNRESOLVED_PROVIDER_CUSTODY' using errcode='P0001';\n  end if;\n"],["  select *\n  into v_feature_policy\n  from public.powerhub_resolve_tenant_feature_policy(v_message.tenant_id, 'sms');\n","  -- A retained pre-fence automation message is unresolved custody, even if\n  -- a dispatcher or manual retry selects it. No account or quota is taken.\n  -- Invoice-issued rows use their distinct database hook, not V2.\n  if v_message.event_type='invoice_issued' then\n    if v_message.producer_attempt_id is not null then\n      raise exception 'SMS_AUTOMATION_PROVENANCE_UNVERIFIED' using errcode='P0001';\n    end if;\n  elsif v_message.automation_id is not null\n     or v_message.producer_attempt_id is not null\n     or coalesce(v_message.operation_key,'') like 'automation:%'\n     or coalesce(v_message.payload->>'operationKey','') like 'automation:%'\n     or v_message.send_type in ('automatic','scheduled') then\n    if v_message.producer_attempt_id is null\n       or not exists (\n         select 1 from public.powerhub_message_automations a\n         join public.powerhub_message_automation_runs r\n           on (r.tenant_id,r.site_id,r.automation_id)=(a.tenant_id,a.site_id,a.id)\n         where a.id=v_message.automation_id and a.tenant_id=v_message.tenant_id and a.site_id=v_site_id\n           and (v_message.site_id is null or v_message.site_id=v_site_id)\n           and v_message.event_type=(case when a.event_type='subscriber_created' then 'subscriber_reference' else a.event_type end)\n           and v_message.send_type in ('automatic','scheduled')\n           and r.producer_attempt_id is not null\n           and jsonb_typeof(v_message.payload->'occurrenceKey')='string'\n           and btrim(v_message.payload->>'occurrenceKey')<>''\n           and r.occurrence_key=v_message.payload->>'occurrenceKey'\n           and r.started_at is not null and r.started_at<=clock_timestamp()\n           and ((r.status='processing' and r.finished_at is null)\n                or (r.status in ('completed','failed','skipped') and r.finished_at>=r.started_at\n                    and r.finished_at>=v_message.created_at and r.finished_at<=clock_timestamp()))\n           and v_message.payload->>'operationKey'=v_message.operation_key\n           and v_message.payload->>'automationId'=a.id::text\n           and (\n             (a.event_type='payment_received' and v_message.payment_id is not null\n               and v_message.operation_key=format('automation:%s:payment:%s',a.id,v_message.payment_id)\n               and exists (select 1 from public.powerhub_payment_completion_targets_v2 t\n                           join public.powerhub_payment_completion_events_v2 e\n                             on (e.tenant_id,e.site_id,e.payment_id)=(t.tenant_id,t.site_id,t.payment_id)\n                           where (t.tenant_id,t.site_id,t.automation_id,t.payment_id)\n                             =(a.tenant_id,a.site_id,a.id,v_message.payment_id)))\n             or (a.event_type='invoice_overdue' and v_message.payment_id is null and v_message.invoice_id is not null\n               and v_message.operation_key=format('automation:%s:invoice:%s:%s',a.id,v_message.invoice_id,\n                 case when v_message.send_type='automatic' and v_message.schedule_type='none' then 'eligible'\n                      else v_message.payload->>'occurrenceKey' end))\n             or (a.event_type in ('subscriber_created','service_alert') and v_message.invoice_id is null\n               and v_message.payment_id is null\n               and v_message.operation_key=(case when a.event_type='service_alert'\n                 then format('automation:%s:subscriber:%s:occurrence:%s',a.id,v_message.subscriber_id,v_message.payload->>'occurrenceKey')\n                 else format('automation:%s:subscriber:%s',a.id,v_message.subscriber_id) end)\n               and exists (select 1 from public.subscribers s where s.id=v_message.subscriber_id\n                 and s.tenant_id=v_message.tenant_id and s.site_id=v_site_id and s.archived_at is null))\n           )\n       ) then\n      raise exception 'SMS_AUTOMATION_PROVENANCE_UNVERIFIED' using errcode='P0001';\n    end if;\n  end if;\n\n  select *\n  into v_feature_policy\n  from public.powerhub_resolve_tenant_feature_policy(v_message.tenant_id, 'sms');\n"]]],
 ["public","powerhub_save_tenant_tweetsms_account",8,"e78cfe644bc00d8bb85f2b09ff9765da1bb6a4be9b4d84329e13b25bdcf98747","5d5a087d351c4b0b4ed18b249c234dff210edfcde7c41e7d1574bda53cbd2b57","  v_exists := found;\n  if v_exists then\n","  v_exists := found;\n  if current_setting('transaction_isolation') is distinct from 'read committed' then\n    raise exception 'TWEETSMS_CUSTODY_READ_COMMITTED_REQUIRED' using errcode='25001';\n  end if;\n  if v_account.sms_dispatch_lease_until > clock_timestamp() or exists (\n    select 1 from public.notification_messages m\n    where m.tenant_id=p_tenant_id and m.channel='sms' and m.status in ('processing','needs_review')\n      and m.provider_request_started_at is not null\n  ) then\n    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';\n  end if;\n  if v_exists then\n"],
 ["public","powerhub_record_tenant_tweetsms_test",6,"88b9c2292fa66bd7e996ad19bd4138f7c0ec0537dba68996a67cbc4e9bd25bf1","dec180378bdc59d24634ed4a7e2802f3d549c70f455ce2b8444eacd713ce59a0","  if not found then raise exception 'TWEETSMS_ACCOUNT_NOT_FOUND' using errcode = 'P0001'; end if;\n","  if not found then raise exception 'TWEETSMS_ACCOUNT_NOT_FOUND' using errcode = 'P0001'; end if;\n  if current_setting('transaction_isolation') is distinct from 'read committed' then\n    raise exception 'TWEETSMS_CUSTODY_READ_COMMITTED_REQUIRED' using errcode='25001';\n  end if;\n  if v_account.sms_dispatch_lease_until > clock_timestamp() or exists (\n    select 1 from public.notification_messages m\n    where m.tenant_id=p_tenant_id and m.channel='sms' and m.status in ('processing','needs_review')\n      and m.provider_request_started_at is not null\n  ) then\n    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';\n  end if;\n"],
 ["public","powerhub_mark_sms_provider_request_started",3,"8ef50815d354878d3b14b9d0bb7eb407e210b643c2bd3aae21293fa1e332d43b","d5cc5d4c4351812c13919875e4f1bff61cf7c9394b4e7a1cc647746207d677f3",[["  v_message public.notification_messages%rowtype;\n","  v_message public.notification_messages%rowtype;\n  v_account public.tenant_tweetsms_accounts%rowtype;\n"],["begin\n","begin\n  if current_setting('transaction_isolation') is distinct from 'read committed' then\n    raise exception 'TWEETSMS_CUSTODY_READ_COMMITTED_REQUIRED' using errcode='25001';\n  end if;\n"],["  if not exists (\n    select 1 from public.tenant_tweetsms_accounts a\n    where a.tenant_id=v_message.tenant_id\n      and a.sms_dispatch_lease_notification_id=v_message.id\n      and a.sms_dispatch_lease_until>now()\n  ) then raise exception 'SMS_DISPATCH_LEASE_LOST' using errcode='P0001'; end if;","  select a.* into v_account from public.tenant_tweetsms_accounts a\n  where a.tenant_id=v_message.tenant_id for update;\n  if not found or v_account.sms_dispatch_lease_notification_id is distinct from v_message.id\n     or v_account.sms_dispatch_lease_until is null or v_account.sms_dispatch_lease_until<=clock_timestamp()\n  then raise exception 'SMS_DISPATCH_LEASE_LOST' using errcode='P0001'; end if;"]]],
 ["public","powerhub_resolve_sms_needs_review",4,"c18e9c0dce396e605ce56c9d2ceed2e58aa4705a38156ca1f403d0ee54bed293","bc478bae6500cc2107b4a75ec4088c920df788b6aceb6fc470142777b1febdb5",[["  update public.notification_messages\n","  update public.notification_messages as msg\n"],["  where id = v_message.id\n  returning id,status,provider_message_id,attempts","  where msg.id = v_message.id\n  returning msg.id,msg.status,msg.provider_message_id,msg.attempts"]]],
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
  let repaired=original;
  for(const [fragment,replacement] of (Array.isArray(from)?from:[[from,to]])){
   assert.equal(repaired.split(fragment).length,2,"repair fragment missing or ambiguous");
   repaired=repaired.replace(fragment,()=>replacement);
  }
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
