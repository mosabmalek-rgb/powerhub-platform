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
COMMIT;
