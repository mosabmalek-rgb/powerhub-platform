-- Local-only lifecycle recovery characterization. Synthetic data, not a migration.
\set ON_ERROR_STOP on
BEGIN;
DO $guard$ BEGIN IF current_database()<>'pr359_cba_lifecycle_test' THEN RAISE EXCEPTION 'disposable lifecycle fixture only'; END IF; END $guard$;
CREATE TABLE public.subscribers (
 id bigint PRIMARY KEY, tenant_id bigint NOT NULL, site_id bigint NOT NULL,
 service_status text NOT NULL, archived_at timestamptz, archived_by_user_id bigint,
 purge_after_at timestamptz, purge_started_at timestamptz, updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.offline_sync_operations (
 user_id bigint NOT NULL, client_operation_id text NOT NULL, tenant_id bigint NOT NULL, site_id bigint NOT NULL,
 operation_type text NOT NULL, entity_type text NOT NULL, entity_id bigint NOT NULL, response jsonb NOT NULL,
 UNIQUE(user_id,client_operation_id)
);
CREATE TABLE public.audit_logs (
 tenant_id bigint NOT NULL, site_id bigint NOT NULL, user_id bigint, entity_type text NOT NULL, entity_id text NOT NULL,
 action text NOT NULL, before_data jsonb, after_data jsonb
);
CREATE TABLE public.fixture_quota(tenant_id bigint PRIMARY KEY, eligible boolean, enabled boolean, effective_limit_mode text, effective_limit integer);
CREATE FUNCTION public.powerhub_resolve_tenant_feature_policy(p_tenant_id bigint,p_feature text)
RETURNS TABLE(eligible boolean,enabled boolean,effective_limit_mode text,effective_limit integer)
LANGUAGE sql AS $$ SELECT eligible,enabled,effective_limit_mode,effective_limit FROM public.fixture_quota WHERE tenant_id=p_tenant_id $$;
-- Mirror the observed Staging helper arity/default, not its implementation.
-- Separate synthetic catalog capacity from the manual feature-policy limit.
ALTER TABLE public.fixture_quota ADD COLUMN catalog_limit integer;
CREATE FUNCTION public.powerhub_effective_tenant_quota(p_tenant_id bigint,p_resource text,p_at timestamptz DEFAULT now())
RETURNS integer LANGUAGE sql AS $fixture_quota$ SELECT catalog_limit FROM public.fixture_quota WHERE tenant_id=p_tenant_id AND p_resource='subscribers' AND p_at IS NOT NULL $fixture_quota$;
INSERT INTO public.fixture_quota(tenant_id,eligible,enabled,effective_limit_mode,effective_limit,catalog_limit) VALUES(10,true,true,'manual',1,1);
INSERT INTO public.subscribers(id,tenant_id,site_id,service_status) VALUES(101,10,20,'active'),(102,10,21,'suspended'),(201,11,20,'active');

-- Exact lifecycle function only from migration blob e41dd91c9eb76d49fb9834b57b2733ee96fc7cf8; no retention or purge DDL.
create or replace function public.powerhub_change_subscriber_lifecycle(
  p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_subscriber_id bigint,p_action text,p_client_operation_id uuid
) returns table(subscriber_id bigint,action text,service_status text,archived_at timestamptz,purge_after_at timestamptz,replayed boolean)
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_s public.subscribers%rowtype; v_response jsonb; v_limit integer; v_count integer; v_now timestamptz:=now(); v_before_status text; v_before_archived timestamptz;
begin
 if p_action not in ('suspend','activate','archive','restore') then raise exception 'INVALID_SUBSCRIBER_LIFECYCLE_ACTION'; end if;
 if p_client_operation_id is not null then
   perform pg_advisory_xact_lock(hashtext('subscriber-lifecycle:'||p_user_id||':'||p_client_operation_id));
   select response into v_response from public.offline_sync_operations where user_id=p_user_id and client_operation_id=p_client_operation_id::text limit 1;
   if found then
     if not exists(select 1 from public.offline_sync_operations where user_id=p_user_id and client_operation_id=p_client_operation_id::text and tenant_id=p_tenant_id and site_id=p_site_id and operation_type='subscriber_lifecycle' and entity_id=p_subscriber_id) then raise exception 'SUBSCRIBER_OPERATION_SCOPE_CONFLICT'; end if;
     return query select (v_response->>'subscriberId')::bigint,v_response->>'action',v_response->>'serviceStatus',nullif(v_response->>'archivedAt','')::timestamptz,nullif(v_response->>'purgeAfterAt','')::timestamptz,true; return;
   end if;
 end if;
 perform pg_advisory_xact_lock(case when p_action in('archive','restore') then p_tenant_id else p_subscriber_id end);
 select * into v_s from public.subscribers where id=p_subscriber_id and tenant_id=p_tenant_id and site_id=p_site_id for update;
 if not found then raise exception 'SUBSCRIBER_OUT_OF_SCOPE'; end if;
 if v_s.purge_started_at is not null then raise exception 'SUBSCRIBER_PURGE_IN_PROGRESS'; end if;
 v_before_status:=v_s.service_status; v_before_archived:=v_s.archived_at;
 if p_action='suspend' then
   if v_s.archived_at is not null then raise exception 'SUBSCRIBER_ARCHIVED'; end if;
   if v_s.service_status='suspended' then raise exception 'SUBSCRIBER_ALREADY_SUSPENDED'; end if;
   update public.subscribers set service_status='suspended',updated_at=v_now where id=v_s.id; v_s.service_status:='suspended';
 elsif p_action='activate' then
   if v_s.archived_at is not null then raise exception 'SUBSCRIBER_ARCHIVED'; end if;
   if v_s.service_status='active' then raise exception 'SUBSCRIBER_ALREADY_ACTIVE'; end if;
   update public.subscribers set service_status='active',updated_at=v_now where id=v_s.id; v_s.service_status:='active';
 elsif p_action='archive' then
   if v_s.archived_at is not null then raise exception 'SUBSCRIBER_ALREADY_ARCHIVED'; end if;
   update public.subscribers set archived_at=v_now,archived_by_user_id=p_user_id,purge_after_at=v_now+interval '60 days',purge_started_at=null,updated_at=v_now where id=v_s.id;
   v_s.archived_at:=v_now; v_s.purge_after_at:=v_now+interval '60 days';
 elsif p_action='restore' then
   if v_s.archived_at is null then raise exception 'SUBSCRIBER_NOT_ARCHIVED'; end if;
   select count(*)::integer into v_count from public.subscribers where tenant_id=p_tenant_id and archived_at is null and id<>p_subscriber_id;
   v_limit:=public.powerhub_effective_tenant_quota(p_tenant_id,'subscribers');
   if v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;
   update public.subscribers set archived_at=null,archived_by_user_id=null,purge_after_at=null,purge_started_at=null,service_status='active',updated_at=v_now where id=v_s.id;
   v_s.archived_at:=null; v_s.purge_after_at:=null; v_s.service_status:='active';
 end if;
 insert into public.audit_logs(tenant_id,site_id,user_id,entity_type,entity_id,action,before_data,after_data)
 values(p_tenant_id,p_site_id,p_user_id,'subscriber',p_subscriber_id::text,'lifecycle_'||p_action,
   jsonb_build_object('serviceStatus',v_before_status,'archivedAt',v_before_archived),
   jsonb_build_object('serviceStatus',v_s.service_status,'archivedAt',v_s.archived_at,'purgeAfterAt',v_s.purge_after_at,'action',p_action));
 if p_client_operation_id is not null then
   insert into public.offline_sync_operations(tenant_id,site_id,user_id,client_operation_id,operation_type,entity_type,entity_id,response)
   values(p_tenant_id,p_site_id,p_user_id,p_client_operation_id::text,'subscriber_lifecycle','subscriber',p_subscriber_id,
     jsonb_build_object('subscriberId',p_subscriber_id,'action',p_action,'serviceStatus',v_s.service_status,'archivedAt',v_s.archived_at,'purgeAfterAt',v_s.purge_after_at));
 end if;
 return query select p_subscriber_id,p_action,v_s.service_status,v_s.archived_at,v_s.purge_after_at,false;
end $$;

revoke all on function public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid) from public;
grant execute on function public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid) to service_role;

-- Candidate resolver from integration draft, with synthetic entitlement source.
CREATE FUNCTION public.powerhub_subscriber_quota_contract_v2(p_tenant_id bigint)
RETURNS TABLE(eligible boolean,enabled boolean,active_count integer,effective_limit integer,limit_source text)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT coalesce(p.eligible,false),coalesce(p.enabled,false),
   (SELECT count(*)::integer FROM public.subscribers s WHERE s.tenant_id=p_tenant_id AND s.archived_at IS NULL),
   CASE WHEN p.effective_limit_mode='unlimited' THEN NULL
        WHEN p.effective_limit_mode='manual' THEN p.effective_limit
        ELSE public.powerhub_effective_tenant_quota(p_tenant_id,'subscribers') END,
   CASE WHEN p.effective_limit_mode='unlimited' THEN 'unlimited'
        WHEN p.effective_limit_mode='manual' THEN 'manual'
        ELSE 'catalog_and_approved_addons' END
 FROM public.powerhub_resolve_tenant_feature_policy(p_tenant_id,'subscriber_management') p;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_subscriber_quota_contract_v2(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_subscriber_quota_contract_v2(bigint) TO service_role;
CREATE FUNCTION public.powerhub_subscriber_quota_summary_v2(p_tenant_id bigint)
RETURNS TABLE(eligible boolean,enabled boolean,current_count integer,quota_limit integer,remaining integer,limit_source text,can_create boolean)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT q.eligible,q.enabled,q.active_count,q.effective_limit,
   CASE WHEN q.effective_limit IS NULL THEN NULL ELSE greatest(0,q.effective_limit-q.active_count) END,
   q.limit_source,
   q.eligible AND q.enabled AND (q.effective_limit IS NULL OR q.active_count<q.effective_limit)
 FROM public.powerhub_subscriber_quota_contract_v2(p_tenant_id) q;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_subscriber_quota_summary_v2(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_subscriber_quota_summary_v2(bigint) TO service_role;


-- Candidate lifecycle patch, adjusted only for historical source indentation.
DO $patch$ DECLARE d text; old text; replacement text; BEGIN
 d:=pg_get_functiondef('public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid)'::regprocedure);
 old:='v_before_archived timestamptz;';
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle declaration drift'; END IF;
 d:=replace(d,old,old||' v_quota_contract record;');
 -- Reject NULL actions and operation-ID reuse with a different action.
 -- Match exact source anchors; no edits to the historical migration itself.
 old:=$body$if p_action not in ('suspend','activate','archive','restore')$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle action validation anchor drift'; END IF;
 d:=replace(d,old,$body$if p_action is null or p_action not in ('suspend','activate','archive','restore')$body$);
 old:=$body$return query select (v_response->>'subscriberId')::bigint,v_response->>'action'$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle replay action anchor drift'; END IF;
 d:=replace(d,old,$body$if v_response->>'action' is distinct from p_action then raise exception 'SUBSCRIBER_OPERATION_SCOPE_CONFLICT'; end if;
     $body$||old);

 old:=$body$ if p_client_operation_id is not null then$body$;
 -- Existing lifecycle contains two such branches; replace the first only,
 -- after verifying the operation lock immediately follows the target branch.
 old:=$body$ if p_client_operation_id is not null then
   perform pg_advisory_xact_lock(hashtext('subscriber-lifecycle:'$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle lock anchor drift'; END IF;
 d:=replace(d,old,$body$ perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
 perform pg_advisory_xact_lock(p_tenant_id);
$body$||old);
 old:=$body$   select count(*)::integer into v_count from public.subscribers where tenant_id=p_tenant_id and archived_at is null and id<>p_subscriber_id;
   v_limit:=public.powerhub_effective_tenant_quota(p_tenant_id,'subscribers');
   if v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;$body$;
 replacement:=$body$    select * into strict v_quota_contract from public.powerhub_subscriber_quota_contract_v2(p_tenant_id);
    if not coalesce(v_quota_contract.eligible,false) or not coalesce(v_quota_contract.enabled,false) then raise exception 'SUBSCRIBER_FEATURE_DISABLED'; end if;
    v_count:=v_quota_contract.active_count;
    v_limit:=v_quota_contract.effective_limit;
    if v_limit is not null and v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle quota anchor drift'; END IF;
 EXECUTE replace(d,old,replacement);

END $patch$;

DO $test$
DECLARE r record; q record; audit_count bigint;
BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'archive','00000000-0000-4000-8000-000000000001');
 IF r.archived_at IS NULL OR r.replayed THEN RAISE EXCEPTION 'archive outcome invalid'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF q.current_count<>1 OR q.can_create THEN RAISE EXCEPTION 'suspended quota not retained'; END IF;
 BEGIN
   PERFORM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'restore','00000000-0000-4000-8000-000000000002');
   RAISE EXCEPTION 'restore at capacity accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 IF EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE client_operation_id='00000000-0000-4000-8000-000000000002') THEN RAISE EXCEPTION 'failed restore persisted operation'; END IF;
 UPDATE public.fixture_quota SET effective_limit=2 WHERE tenant_id=10;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'restore','00000000-0000-4000-8000-000000000002');
 IF r.archived_at IS NOT NULL OR r.replayed THEN RAISE EXCEPTION 'restore outcome invalid'; END IF;
 SELECT count(*) INTO audit_count FROM public.audit_logs;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'restore','00000000-0000-4000-8000-000000000002');
 IF NOT r.replayed OR (SELECT count(*) FROM public.audit_logs)<>audit_count THEN RAISE EXCEPTION 'restore replay duplicated effects'; END IF;
 -- A reused operation ID must bind to the original action, even when the
 -- subscriber and caller match. NULL must not be treated as a valid action.
 BEGIN
   PERFORM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'archive','00000000-0000-4000-8000-000000000002');
   RAISE EXCEPTION 'conflicting lifecycle replay accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'SUBSCRIBER_OPERATION_SCOPE_CONFLICT' THEN RAISE; END IF; END;
 BEGIN
   PERFORM public.powerhub_change_subscriber_lifecycle(10,20,7,101,NULL::text,'00000000-0000-4000-8000-000000000099');
   RAISE EXCEPTION 'null lifecycle action accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'INVALID_SUBSCRIBER_LIFECYCLE_ACTION' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.audit_logs)<>audit_count
    OR (SELECT archived_at FROM public.subscribers WHERE id=101) IS NOT NULL
    OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE client_operation_id='00000000-0000-4000-8000-000000000099')
 THEN RAISE EXCEPTION 'invalid lifecycle request persisted effects'; END IF;
 RAISE NOTICE 'PR359_CBA_A1_LIFECYCLE_REPLAY_ACTION_BINDING_PASS';
 PERFORM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'archive','00000000-0000-4000-8000-000000000003');
 UPDATE public.fixture_quota SET enabled=false WHERE tenant_id=10;
 BEGIN
   PERFORM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'restore','00000000-0000-4000-8000-000000000004');
   RAISE EXCEPTION 'disabled restore accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 UPDATE public.fixture_quota SET enabled=true,effective_limit_mode='unlimited',effective_limit=NULL WHERE tenant_id=10;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,20,7,101,'restore','00000000-0000-4000-8000-000000000004');
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF r.archived_at IS NOT NULL OR q.current_count<>2 OR q.quota_limit IS NOT NULL OR NOT q.can_create THEN RAISE EXCEPTION 'unlimited restore invalid'; END IF;
 IF (SELECT service_status FROM public.subscribers WHERE id=201)<>'active' THEN RAISE EXCEPTION 'unrelated tenant changed'; END IF;
 RAISE NOTICE 'PR359_CBA_HISTORICAL_LIFECYCLE_A1_FIXTURE_PASS';
END $test$;

-- Exercise the exact draft quota summary through policy transitions without
-- changing its source or the historical lifecycle function.
DO $quota_policy_test$
DECLARE q record;
BEGIN
 IF current_database()<>'pr359_cba_lifecycle_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 INSERT INTO public.subscribers(id,tenant_id,site_id,service_status,archived_at)
 VALUES(103,10,20,'active',now());
 UPDATE public.fixture_quota SET effective_limit_mode='manual',effective_limit=0 WHERE tenant_id=10;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create,q.limit_source)
    IS DISTINCT FROM ROW(2,0,0,false,'manual'::text)
 THEN RAISE EXCEPTION 'zero quota or archived-row accounting mismatch'; END IF;
 UPDATE public.fixture_quota SET effective_limit=3 WHERE tenant_id=10;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create)
    IS DISTINCT FROM ROW(2,3,1,true)
 THEN RAISE EXCEPTION 'capacity increase mismatch'; END IF;
 UPDATE public.fixture_quota SET eligible=false WHERE tenant_id=10;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF ROW(q.eligible,q.enabled,q.remaining,q.can_create)
    IS DISTINCT FROM ROW(false,true,1,false)
 THEN RAISE EXCEPTION 'ineligible policy mismatch'; END IF;
 UPDATE public.fixture_quota SET eligible=true,enabled=false WHERE tenant_id=10;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF ROW(q.eligible,q.enabled,q.remaining,q.can_create)
    IS DISTINCT FROM ROW(true,false,1,false)
 THEN RAISE EXCEPTION 'disabled policy mismatch'; END IF;
 UPDATE public.fixture_quota SET enabled=true,effective_limit_mode='unlimited',effective_limit=NULL WHERE tenant_id=10;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create,q.limit_source)
    IS DISTINCT FROM ROW(2,NULL::integer,NULL::integer,true,'unlimited'::text)
 THEN RAISE EXCEPTION 'unlimited policy mismatch'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_subscriber_quota_summary_v2(11))
 THEN RAISE EXCEPTION 'missing policy was silently treated as quota'; END IF;
 RAISE NOTICE 'PR359_CBA_A1_QUOTA_POLICY_TRANSITIONS_FIXTURE_PASS';
END $quota_policy_test$;

-- The catalog-mode resolver must use the actual callable arity with its default
-- timestamp and keep the quota summary and restoration decision consistent.
DO $catalog_policy_test$
DECLARE q record; r record; n bigint;
BEGIN
 IF current_database()<>'pr359_cba_lifecycle_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 IF to_regprocedure('public.powerhub_effective_tenant_quota(bigint,text)') IS NOT NULL OR
    to_regprocedure('public.powerhub_effective_tenant_quota(bigint,text,timestamptz)') IS NULL
 THEN RAISE EXCEPTION 'synthetic helper signature mismatch'; END IF;
 UPDATE public.fixture_quota SET eligible=true,enabled=true,effective_limit_mode='package',effective_limit=99,catalog_limit=2 WHERE tenant_id=10;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create,q.limit_source)
    IS DISTINCT FROM ROW(2,2,0,false,'catalog_and_approved_addons'::text)
 THEN RAISE EXCEPTION 'catalog capacity mismatch'; END IF;
 SELECT count(*) INTO n FROM public.audit_logs;
 BEGIN
   PERFORM public.powerhub_change_subscriber_lifecycle(10,20,7,103,'restore','00000000-0000-4000-8000-000000000005');
   RAISE EXCEPTION 'catalog limit restore accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.audit_logs)<>n OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE client_operation_id='00000000-0000-4000-8000-000000000005')
 THEN RAISE EXCEPTION 'catalog refusal persisted effects'; END IF;
 UPDATE public.fixture_quota SET catalog_limit=3 WHERE tenant_id=10;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,20,7,103,'restore','00000000-0000-4000-8000-000000000005');
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(10);
 IF r.archived_at IS NOT NULL OR r.replayed OR
    ROW(q.current_count,q.quota_limit,q.remaining,q.can_create)
    IS DISTINCT FROM ROW(3,3,0,false)
 THEN RAISE EXCEPTION 'catalog capacity restore mismatch'; END IF;
 RAISE NOTICE 'PR359_CBA_A1_CATALOG_DEFAULT_ARITY_FIXTURE_PASS';
END $catalog_policy_test$;

ROLLBACK;
