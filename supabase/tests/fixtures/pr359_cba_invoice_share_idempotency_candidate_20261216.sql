-- Candidate reconciliation of the historical eight-argument share contract.
-- This is a rollback-only trial on the independently restored runtime clone.
-- It is NOT a release migration. The existing seven-argument overload remains.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_INVOICE_SHARE_DISPOSABLE_ONLY'; END IF;
 IF to_regprocedure('public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz)') IS NULL
 OR to_regprocedure('public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz,text)') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_INVOICE_SHARE_UNEXPECTED_BASELINE'; END IF;
 -- The dated advisory signature repair defines the exact interoperable lock.
 IF position('pg_advisory_xact_lock(hashtext(''invoice-share:'' || p_tenant_id::text || '':'' || p_invoice_id::text)::bigint)' IN pg_get_functiondef('public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz)'::regprocedure))=0
 THEN RAISE EXCEPTION 'CB_A_SHARE_CURRENT_LOCK_CONTRACT_DRIFT'; END IF;
END $guard$;
-- Check installed definitions before adding the trial overload. This proves
-- the named SQL producer set, not external deployments or dynamic SQL.
DO $installed_callers$
DECLARE
 supported regprocedure := 'public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz)'::regprocedure;
 actual oid[];
 expected oid[] := ARRAY[
  'public.powerhub_enqueue_invoice_sms(bigint,bigint,bigint)'::regprocedure::oid,
  'public.powerhub_queue_payment_sms(bigint,bigint,bigint,text,bigint,bigint,text,text)'::regprocedure::oid,
  'public.powerhub_queue_selected_invoice_sms(bigint,bigint,bigint,bigint[])'::regprocedure::oid
 ];
 invoice_args text := $invoice$(p_tenant_id,p_site_id,v_actor_user_id,v_invoice.id,encode(digest(v_share_token,'sha256'),'hex'),left(v_share_token,8),null);$invoice$;
 payment_args text := $payment$(p_tenant_id,p_site_id,p_user_id,p_invoice_id,encode(digest(v_share_token,'sha256'),'hex'),left(v_share_token,8),null);$payment$;
BEGIN
 IF (SELECT count(*) FROM pg_catalog.pg_proc p
     WHERE p.pronamespace='public'::regnamespace AND p.proname='powerhub_create_invoice_share_link')<>1
  OR (SELECT p.pronargdefaults FROM pg_catalog.pg_proc p WHERE p.oid=supported)<>0
 THEN RAISE EXCEPTION 'CB_A_SHARE_INSTALLED_OVERLOAD_DRIFT'; END IF;
 SELECT array_agg(p.oid ORDER BY p.oid) INTO actual
 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','powerhub_private')
   AND p.prosrc ~* '\mpowerhub_create_invoice_share_link\M';
 IF cardinality(actual) IS DISTINCT FROM 3 OR NOT (actual @> expected AND expected @> actual)
 THEN RAISE EXCEPTION 'CB_A_SHARE_INSTALLED_CALLER_SET_DRIFT: %',actual::regprocedure[]; END IF;
 IF EXISTS (
  SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid=ANY(expected)
  AND (regexp_count(p.prosrc,'\mpowerhub_create_invoice_share_link\M',1,'i')<>1
   OR strpos(regexp_replace(lower(p.prosrc),'[[:space:]]','','g'),
    'public.powerhub_create_invoice_share_link' ||
    CASE WHEN p.proname='powerhub_queue_payment_sms' THEN payment_args ELSE invoice_args END)=0)
 ) THEN RAISE EXCEPTION 'CB_A_SHARE_INSTALLED_CALLER_ARGUMENT_DRIFT'; END IF;
 IF EXISTS (
  SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname IN ('public','powerhub_private')
    AND (p.proname='powerhub_mobile_touch_session' OR p.prosrc ~* '\mpowerhub_mobile_touch_session\M')
 ) THEN RAISE EXCEPTION 'CB_A_MOBILE_LEGACY_CATALOG_CALLER_DRIFT'; END IF;
 IF NOT has_function_privilege('service_role',supported,'EXECUTE')
  OR has_function_privilege('anon',supported,'EXECUTE') OR has_function_privilege('authenticated',supported,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SHARE_SEVEN_ARG_EXECUTE_PRIVILEGE_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_INSTALLED_CALLER_BOUNDARY_PASS share=3 named SQL producers seven_args=true mobile_legacy_literal_references=0 external_callers_certified=false';
END $installed_callers$;
ALTER TABLE public.invoice_share_links ADD COLUMN IF NOT EXISTS client_operation_id text;
ALTER TABLE public.invoice_share_links ADD COLUMN IF NOT EXISTS created_by_user_id bigint REFERENCES public.users(id);
CREATE UNIQUE INDEX IF NOT EXISTS invoice_share_links_client_operation_id_key
 ON public.invoice_share_links(client_operation_id) WHERE client_operation_id IS NOT NULL;
-- Global operation-key uniqueness needs a matching global lock, not merely
-- a user-specific lock. The invoice lock matches the seven-argument writer.
CREATE FUNCTION public.powerhub_create_invoice_share_link(
 p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_invoice_id bigint,
 p_token_hash text,p_token_preview text,p_expires_at timestamptz,p_client_operation_id text
) RETURNS TABLE(share_link_id bigint,replayed boolean)
LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $candidate$
DECLARE v_role text; v_existing public.invoice_share_links%ROWTYPE; v_operation text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 v_operation:=nullif(btrim(p_client_operation_id),'');
 IF p_tenant_id IS NULL OR p_tenant_id<=0 OR p_site_id IS NULL OR p_site_id<=0
 OR p_user_id IS NULL OR p_user_id<=0 OR p_invoice_id IS NULL OR p_invoice_id<=0
 OR p_token_hash IS NULL OR length(p_token_hash)<32
 OR p_token_preview IS NULL OR length(p_token_preview)<1
 OR v_operation IS NULL OR length(v_operation)>160
 THEN RAISE EXCEPTION 'INVALID_SHARE_INTENT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:invoice-share-operation:'||v_operation,0));
 PERFORM pg_advisory_xact_lock(hashtext('invoice-share:' || p_tenant_id::text || ':' || p_invoice_id::text)::bigint);
 PERFORM 1 FROM public.invoices i WHERE i.id=p_invoice_id AND i.tenant_id=p_tenant_id
  AND i.site_id=p_site_id AND i.status NOT IN ('draft','cancelled') FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'INVOICE_NOT_SHAREABLE' USING ERRCODE='P0001'; END IF;
 SELECT u.platform_role INTO v_role FROM public.users u WHERE u.id=p_user_id AND u.account_status='active';
 IF NOT FOUND THEN RAISE EXCEPTION 'INVOICE_SHARE_ACTOR_DENIED' USING ERRCODE='42501'; END IF;
 SELECT * INTO v_existing FROM public.invoice_share_links l WHERE l.client_operation_id=v_operation FOR UPDATE;
 IF FOUND THEN
  IF v_existing.tenant_id IS DISTINCT FROM p_tenant_id
  OR v_existing.invoice_id IS DISTINCT FROM p_invoice_id
  OR v_existing.created_by_user_id IS DISTINCT FROM p_user_id
  OR v_existing.token_hash IS DISTINCT FROM p_token_hash
  OR v_existing.token_preview IS DISTINCT FROM p_token_preview
  OR v_existing.expires_at IS DISTINCT FROM p_expires_at
  THEN RAISE EXCEPTION 'INVOICE_SHARE_OPERATION_CONFLICT' USING ERRCODE='23505'; END IF;
  IF v_existing.revoked_at IS NOT NULL OR (v_existing.expires_at IS NOT NULL AND v_existing.expires_at<=now())
  THEN RAISE EXCEPTION 'INVOICE_SHARE_NO_LONGER_ACTIVE' USING ERRCODE='P0001'; END IF;
  share_link_id:=v_existing.id; replayed:=true; RETURN NEXT; RETURN;
 END IF;
 IF p_expires_at IS NOT NULL AND p_expires_at<=now() THEN RAISE EXCEPTION 'INVALID_SHARE_EXPIRY' USING ERRCODE='22023'; END IF;
 INSERT INTO public.invoice_share_links(tenant_id,invoice_id,token_hash,token_preview,expires_at,client_operation_id,created_by_user_id)
 VALUES(p_tenant_id,p_invoice_id,p_token_hash,p_token_preview,p_expires_at,v_operation,p_user_id) RETURNING id INTO share_link_id;
 INSERT INTO public.audit_logs(tenant_id,site_id,user_id,actor_platform_role,entity_type,entity_id,action,metadata)
 VALUES(p_tenant_id,p_site_id,p_user_id,v_role,'invoice_share_link',share_link_id::text,'create',
 jsonb_build_object('invoiceId',p_invoice_id,'clientOperationId',v_operation));
 replayed:=false; RETURN NEXT;
END $candidate$;
REVOKE ALL ON FUNCTION public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz,text) TO service_role;
DO $acl$
DECLARE f regprocedure:='public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz,text)'::regprocedure;
BEGIN
 IF has_function_privilege('anon',f,'EXECUTE') OR has_function_privilege('authenticated',f,'EXECUTE')
 OR NOT has_function_privilege('service_role',f,'EXECUTE') OR (SELECT prosecdef FROM pg_proc WHERE oid=f)
 THEN RAISE EXCEPTION 'CB_A_SHARE_CANDIDATE_ACL'; END IF;
END $acl$;
SET LOCAL ROLE service_role;
DO $proof$
DECLARE t bigint;s bigint;u bigint;other_user bigint;i bigint;j bigint;other_site bigint;
 op text:='cba-eight-argument-share-trial'; h text:=repeat('a',64); exp timestamptz:=now()+interval '1 day';
 a record;b record;c record; before_links bigint; before_payments bigint; before_messages bigint; k integer; rejected boolean;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT u FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT other_user FROM public.users WHERE email='cba-correction-race-checker@example.invalid';
 SELECT id INTO STRICT i FROM public.invoices WHERE tenant_id=t AND site_id=s AND invoice_no='CBA-HTTP-FRESH-INVOICE-943';
 SELECT id INTO STRICT j FROM public.invoices WHERE tenant_id=t AND site_id=s AND invoice_no='CBA-CR-INVOICE-935';
 SELECT y.id INTO STRICT other_site FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-a2-vis-fixture';
 SELECT count(*) INTO before_links FROM public.invoice_share_links WHERE tenant_id=t;
 SELECT count(*) INTO before_payments FROM public.payments WHERE tenant_id=t;
 SELECT count(*) INTO before_messages FROM public.notification_messages WHERE tenant_id=t;
 SELECT * INTO STRICT a FROM public.powerhub_create_invoice_share_link(t,s,u,i,h,'trial-01',exp,op);
 SELECT * INTO STRICT b FROM public.powerhub_create_invoice_share_link(t,s,u,i,h,'trial-01',exp,' '||op||' ');
 IF a.share_link_id IS NULL OR a.replayed IS DISTINCT FROM false OR b.replayed IS DISTINCT FROM true
 OR a.share_link_id IS DISTINCT FROM b.share_link_id THEN RAISE EXCEPTION 'CB_A_SHARE_EXACT_REPLAY'; END IF;
 FOR k IN 1..5 LOOP
  rejected:=false;
  BEGIN
   PERFORM public.powerhub_create_invoice_share_link(t,CASE WHEN k=5 THEN other_site ELSE s END,
     CASE WHEN k=4 THEN other_user ELSE u END,CASE WHEN k=3 THEN j ELSE i END,
     CASE WHEN k=1 THEN repeat('b',64) ELSE h END,'trial-01',CASE WHEN k=2 THEN exp+interval '1 day' ELSE exp END,op);
  EXCEPTION WHEN unique_violation THEN
   IF k=5 OR SQLERRM<>'INVOICE_SHARE_OPERATION_CONFLICT' THEN RAISE; END IF;
   rejected:=true;
  WHEN raise_exception THEN
   IF k<>5 OR SQLERRM<>'INVOICE_NOT_SHAREABLE' THEN RAISE; END IF;
   rejected:=true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'CB_A_SHARE_ALTERED_INTENT_ACCEPTED case=%',k; END IF;
 END LOOP;
 SELECT * INTO STRICT c FROM public.powerhub_create_invoice_share_link(t,s,u,i,repeat('c',64),'trial-02',exp);
 IF c.share_link_id IS NULL OR c.share_link_id=a.share_link_id THEN RAISE EXCEPTION 'CB_A_SHARE_SEVEN_ARG_COMPATIBILITY'; END IF;
 IF (SELECT count(*) FROM public.invoice_share_links WHERE tenant_id=t)<>before_links+2
 OR (SELECT count(*) FROM public.invoice_share_links WHERE client_operation_id=op AND created_by_user_id=u AND invoice_id=i)<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t AND entity_type='invoice_share_link' AND entity_id=a.share_link_id::text AND action='create')<>1
 OR (SELECT count(*) FROM public.payments WHERE tenant_id=t)<>before_payments
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=t)<>before_messages
 THEN RAISE EXCEPTION 'CB_A_SHARE_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_SHARE_8ARG_CANDIDATE_PASS; exact replay; five altered intent/scope denials; 7arg compatible; no payment or message changes';
END $proof$;
ROLLBACK;
