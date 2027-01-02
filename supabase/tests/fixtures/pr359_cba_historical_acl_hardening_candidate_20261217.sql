-- Candidate-only restoration of restrictive Staging ACL verified 2026-12-17.
-- No new grants, owner changes or RLS changes.
BEGIN;
DO $guard$ BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' THEN
  RAISE EXCEPTION 'CB-A ACL correction requires disposable composition clone';
 END IF;
END $guard$;
REVOKE ALL PRIVILEGES ON TABLE public.invoice_share_links,
 public.messaging_schedule_runs,
 public.notification_messages,
 public.platform_settings,
 public.platform_sms_fallback_providers,
 public.platform_tweetsms_accounts,
 public.platform_tweetsms_balance_alerts,
 public.tenant_invoice_message_templates,
 public.tenant_payment_receipt_message_templates,
 public.tenant_tweetsms_accounts FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION public.powerhub_create_generator(bigint,bigint,bigint,text,text,text,numeric,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION public.powerhub_update_generator(bigint,bigint,bigint,bigint,text,numeric,numeric,numeric,text,timestamp with time zone,text) FROM PUBLIC, anon, authenticated;
-- The adopted five-field staff lifecycle remains intact; only remove
-- unnecessary owner execution. The historical three-field body is not restored.
SET LOCAL search_path TO pg_catalog, public;
DO $staff_guard$
DECLARE p oid:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)');
BEGIN
 IF p IS NULL OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=p AND prosecdef
  AND pg_get_userbyid(proowner)='postgres'
  AND encode(extensions.digest(pg_get_functiondef(oid),'sha256'),'hex')='262e639512c987fb458c4f9a02bbd99400098c50cec05857c97d12533160852d')
 THEN RAISE EXCEPTION 'CB-A staff status source changed; review required'; END IF;
END $staff_guard$;
ALTER FUNCTION public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean) SECURITY INVOKER;

-- Staff assignment and restore share one tenant capacity boundary. Acquire
-- the same advisory lock before profile row locks; no change to return
-- contracts, roles or quota policy. The prior guarded definition was just
-- converted to INVOKER above.
DO $staff_capacity$
DECLARE p oid:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)');
 assignment oid:=to_regprocedure('public.powerhub_assign_existing_staff(bigint,bigint,bigint,bigint,text,boolean)');
 old_def text; anchor constant text:='perform pg_advisory_xact_lock(hashtextextended(''staff-account-status:''||p_tenant_id||'':''||p_profile_id,0));';
BEGIN
 IF p IS NULL OR assignment IS NULL OR (SELECT prosecdef FROM pg_proc WHERE oid=p)
 OR position('pg_advisory_xact_lock(hashtextextended(''staff-assignment:''||p_tenant_id::text,0))' in pg_get_functiondef(assignment))=0
 THEN RAISE EXCEPTION 'CB_A_STAFF_ASSIGNMENT_LOCK_SOURCE_DRIFT'; END IF;
 old_def:=pg_get_functiondef(p);
 IF (length(old_def)-length(replace(old_def,anchor,'')))<>length(anchor)
 THEN RAISE EXCEPTION 'CB_A_STAFF_STATUS_LOCK_SOURCE_DRIFT'; END IF;
 EXECUTE replace(old_def,anchor,'perform pg_advisory_xact_lock(hashtextextended(''staff-assignment:''||p_tenant_id::text,0));'||E'\n '||anchor);
 IF (SELECT prosecdef FROM pg_proc WHERE oid=p) THEN RAISE EXCEPTION 'CB_A_STAFF_STATUS_INVOKER_DRIFT'; END IF;
END $staff_capacity$;
-- Reject ambiguous status operations and inactive identities before taking
-- locks or changing profiles. Exact single-match guards fail closed on drift.
DO $staff_input$
DECLARE p oid:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)');
 old_def text; new_def text; a text; b text; i integer;
 anchors text[]:=ARRAY[
  'if p_operation not in (''suspend'',''clear_suspension'',''archive'',''restore'',''set_active'')',
  'if p_operation=''set_active'' then p_operation:=case when p_is_active',
  'from public.users u where u.id=p_actor_user_id;'
 ];
 replacements text[]:=ARRAY[
  'if p_operation is null or p_operation not in (''suspend'',''clear_suspension'',''archive'',''restore'',''set_active'')',
  'if p_operation=''set_active'' then if p_is_active is null then raise exception ''INVALID_STAFF_STATUS_OPERATION''; end if; p_operation:=case when p_is_active',
  'from public.users u where u.id=p_actor_user_id and u.account_status=''active'';'
 ];
BEGIN
 IF p IS NULL OR (SELECT prosecdef FROM pg_proc WHERE oid=p) THEN RAISE EXCEPTION 'CB_A_STAFF_INPUT_SOURCE_DRIFT'; END IF;
 old_def:=pg_get_functiondef(p); new_def:=old_def;
 FOR i IN 1..array_length(anchors,1) LOOP
  a:=anchors[i]; b:=replacements[i];
  IF length(new_def)-length(replace(new_def,a,''))<>length(a) THEN RAISE EXCEPTION 'CB_A_STAFF_INPUT_SOURCE_DRIFT %',i; END IF;
  new_def:=replace(new_def,a,b);
 END LOOP;
 EXECUTE new_def;
 IF (SELECT prosecdef FROM pg_proc WHERE oid=p) THEN RAISE EXCEPTION 'CB_A_STAFF_INPUT_INVOKER_DRIFT'; END IF;
END $staff_input$;
-- New-candidate privilege review: old generator-owner creator accepts a caller
-- supplied actor and has no internal role check; scheduler must not be browser
-- callable. Preserve existing service/owner rights, do not add grants.
REVOKE ALL PRIVILEGES ON FUNCTION public.powerhub_create_generator_owner(integer,character varying,character varying,character varying,character varying,text,character varying,character varying,character varying,character varying,character varying,integer,character varying,character varying,character varying,character varying,character varying,numeric,character varying,character varying,character varying,character varying,timestamp without time zone,boolean,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION public.powerhub_publish_due_platform_announcements() FROM PUBLIC, anon, authenticated;
-- Trigger-only function. Existing auth trigger runs under its configured
-- owner context; direct role execution is unnecessary.
REVOKE ALL PRIVILEGES ON FUNCTION private.powerhub_create_profile_for_auth_user() FROM PUBLIC, anon, authenticated;
-- Owner-approved statistical import: retain the reported value only in
-- import result and immutable audit history. Never create a payment, GL,
-- receipt lot, balance, opening liability, collection, or message.
DO $bulk_statistics$
DECLARE p oid:=to_regprocedure('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)');
 old_def text; new_def text; a text; b text; i integer;
 anchors text[]:=ARRAY[
  $a$  v_owner boolean := false;$a$,
  $a$  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));$a$,
  $a$    n:=coalesce(nullif(r->>'sourceRow','')::int,idx+1);$a$,
  $a$      out_updated:=out_updated||jsonb_build_array(jsonb_build_object('id',mid,'sourceRow',n,'fullName',f,'subscriberNo',mno));$a$,
  $a$        'openingReadingApproved',v_opening_approved
      )$a$,
  $a$      'openingReadingStatus',case when v_opening_reading is null then null when v_opening_approved then 'approved' else 'pending_review' end
    ));$a$
 ];
 replacements text[]:=ARRAY[
  $a$  v_owner boolean := false;
  v_stat text;$a$,
  $a$  if exists(
    select 1 from jsonb_array_elements(p_rows) with ordinality x(row_value,ord)
    group by coalesce(nullif(row_value->>'sourceRow','')::int,(ord+1)::int)
    having count(*)>1
  ) then raise exception 'INVALID_BULK_ROWS'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));$a$,
  $a$    n:=coalesce(nullif(r->>'sourceRow','')::int,idx+1);
    v_stat:=nullif(trim(r->>'importedDepositStatistic'),'');
    if v_stat is not null and v_stat !~ '^[0-9]{1,12}([.][0-9]{1,2})?$' then
      out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',coalesce(r->>'fullName',''),'reason','INVALID_IMPORTED_DEPOSIT_STATISTIC'));
      continue;
    end if;$a$,
  $a$      if v_stat is not null then
        insert into public.audit_logs(tenant_id,site_id,user_id,actor_platform_role,entity_type,entity_id,action,after_data)
        values(p_tenant_id,p_site_id,p_user_id,role_name,'subscriber',mid::text,'bulk_import_deposit_statistic',
          jsonb_build_object('sourceRow',n,'operationId',trim(p_client_operation_id),'importedDepositStatistic',v_stat,'depositTreatment','statistics_only'));
      end if;
      out_updated:=out_updated||jsonb_build_array(jsonb_build_object('id',mid,'sourceRow',n,'fullName',f,'subscriberNo',mno)
       || case when v_stat is null then '{}'::jsonb else jsonb_build_object('importedDepositStatistic',v_stat,'depositTreatment','statistics_only') end);$a$,
  $a$        'openingReadingApproved',v_opening_approved
      ) || case when v_stat is null then '{}'::jsonb else jsonb_build_object('importedDepositStatistic',v_stat,'depositTreatment','statistics_only','operationId',trim(p_client_operation_id)) end$a$,
  $a$      'openingReadingStatus',case when v_opening_reading is null then null when v_opening_approved then 'approved' else 'pending_review' end
    ) || case when v_stat is null then '{}'::jsonb else jsonb_build_object('importedDepositStatistic',v_stat,'depositTreatment','statistics_only') end);$a$
 ];
BEGIN
 IF p IS NULL THEN RAISE EXCEPTION 'CB_A_BULK_STATISTICS_CONTRACT_MISSING'; END IF;
 old_def:=pg_get_functiondef(p); new_def:=old_def;
 FOR i IN 1..array_length(anchors,1) LOOP
  a:=anchors[i]; b:=replacements[i];
  IF length(new_def)-length(replace(new_def,a,''))<>length(a) THEN RAISE EXCEPTION 'CB_A_BULK_STATISTICS_SOURCE_DRIFT %',i; END IF;
  new_def:=replace(new_def,a,b);
 END LOOP;
 IF NOT (position('powerhub:company-account-delta-tenant:' in new_def)>0 AND
  position('powerhub:company-account-delta-tenant:' in new_def)<position('pg_advisory_xact_lock(p_tenant_id)' in new_def) AND
  position('pg_advisory_xact_lock(p_tenant_id)' in new_def)<position('subscriber-bulk-operation:' in new_def) AND
  position('subscriber-bulk-operation:' in new_def)<position('for update;' in new_def))
 THEN RAISE EXCEPTION 'CB_A_BULK_LOCK_ORDER_DRIFT'; END IF;
 EXECUTE new_def;
END $bulk_statistics$;
-- The historical Staging identity-bound elevation routine is preserved for
-- provenance, but no application service or browser can invoke it in the
-- new empty composition. No Staging role, user, or provider object is touched.
REVOKE ALL ON FUNCTION public.powerhub_staging_bootstrap_first_platform_admin() FROM PUBLIC, anon, authenticated, service_role;
-- Persistent candidate storage. Keep the offline holder independent of
-- the mutable/deletable online lease, including across logout and handover.
-- No historical identities are seeded and no production migration is added.
CREATE TABLE powerhub_private.cba_offline_reading_device_fences (
 user_id uuid PRIMARY KEY,
 device_id uuid NOT NULL,
 reserved_until timestamptz NOT NULL CHECK(isfinite(reserved_until))
);
ALTER TABLE powerhub_private.cba_offline_reading_device_fences ENABLE ROW LEVEL SECURITY;
-- pg_dump omits an explicit owner-only ACL when it equals the built-in
-- default, causing NULL versus explicit raw ACL drift on a clean restore.
-- Keep the canonical built-in representation only if it is actually private.
-- Fail composition rather than inheriting a changed default or role grant.
DO $fence_table_acl$
DECLARE fence oid:='powerhub_private.cba_offline_reading_device_fences'::regclass;
BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c
   WHERE c.oid=fence AND c.relacl IS NULL AND c.relrowsecurity
     AND pg_catalog.pg_get_userbyid(c.relowner)='postgres')
   OR EXISTS (
    SELECT 1 FROM unnest(ARRAY['anon','authenticated','service_role']::name[]) AS r(role_name)
    WHERE pg_catalog.has_table_privilege(r.role_name,fence,
     'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, MAINTAIN')
   )
 THEN RAISE EXCEPTION 'CBA_OFFLINE_FENCE_TABLE_ACL_NOT_CANONICAL'; END IF;
END $fence_table_acl$;

CREATE FUNCTION public.powerhub_cba_reserve_offline_reading_device(
 p_user uuid,p_device uuid,p_issued timestamptz,p_until timestamptz
) RETURNS TABLE(user_id uuid,device_id uuid,reserved_until timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog,powerhub_private,pg_temp
AS $reserve$
DECLARE live public.powerhub_user_device_locks%ROWTYPE; observed_at timestamptz;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CBA_OFFLINE_FENCE_DISPOSABLE_ONLY' USING ERRCODE='42501'; END IF;
 IF p_user IS NULL OR p_device IS NULL OR p_issued IS NULL OR p_until IS NULL
 OR NOT isfinite(p_issued) OR NOT isfinite(p_until) OR p_until<=p_issued
 OR p_until-p_issued>interval '48 hours' THEN RETURN; END IF;
 -- Match the online claim's existing row-first lock order. No online lease
 -- refresh or replacement is permitted as a side effect of this RPC.
 SELECT d.* INTO live FROM public.powerhub_user_device_locks d WHERE d.user_id=p_user FOR UPDATE;
 IF NOT FOUND THEN RETURN; END IF;
 observed_at:=clock_timestamp();
 IF p_issued>observed_at OR p_until<=observed_at OR live.device_id IS DISTINCT FROM p_device
 OR NOT isfinite(live.locked_until) OR live.locked_until<=observed_at
 OR NOT isfinite(live.last_seen_at) OR live.last_seen_at>observed_at
 OR live.last_seen_at<=observed_at-interval '15 minutes' THEN RETURN; END IF;
 RETURN QUERY
 INSERT INTO powerhub_private.cba_offline_reading_device_fences AS f(user_id,device_id,reserved_until)
 VALUES(p_user,p_device,p_until)
 ON CONFLICT ON CONSTRAINT cba_offline_reading_device_fences_pkey DO UPDATE
 SET device_id=EXCLUDED.device_id,
 reserved_until=CASE WHEN f.device_id=EXCLUDED.device_id THEN greatest(f.reserved_until,EXCLUDED.reserved_until)
 ELSE EXCLUDED.reserved_until END
 WHERE f.device_id=EXCLUDED.device_id OR f.reserved_until<=clock_timestamp()
 RETURNING f.user_id,f.device_id,f.reserved_until;
END $reserve$;
REVOKE ALL ON FUNCTION public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz) TO service_role;
COMMIT;
