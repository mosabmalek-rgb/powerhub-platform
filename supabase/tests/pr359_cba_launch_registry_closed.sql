-- Non-authorizing permanent-name candidate. The entire rehearsal rolls back.
-- No real target, activation record, user identity, or provider is bound.
BEGIN;
SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='12s';
DO $scope$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres' OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.notification_messages)
 OR EXISTS(SELECT FROM cba_combined_admission_probe.decision WHERE approved)
 OR (SELECT count(*) FROM cba_combined_admission_probe.decision)<>3
 OR to_regclass('powerhub_private.cba_launch_target') IS NOT NULL OR to_regclass('powerhub_private.cba_launch_decision') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_PERMANENT_REGISTRY_DISPOSABLE_ONLY'; END IF;
END $scope$;
CREATE TABLE powerhub_private.cba_launch_target(
 singleton boolean PRIMARY KEY CHECK(singleton),database_oid oid NOT NULL,database_name text NOT NULL CHECK(database_name<>''),
 system_identifier_sha text NOT NULL CHECK(system_identifier_sha~'^[a-f0-9]{64}$'),
 project_ref text NOT NULL CHECK(project_ref='wfsaitbkrxjufhihjyim'),origin text NOT NULL CHECK(origin='https://'||project_ref||'.supabase.co'),
 epoch integer NOT NULL CHECK(epoch=2),revision text NOT NULL CHECK(revision~'^[a-f0-9]{40}$'),
 repaired_sha text NOT NULL CHECK(repaired_sha~'^[a-f0-9]{64}$'),catalog_sha text NOT NULL CHECK(catalog_sha~'^[a-f0-9]{64}$'),
 source_inventory_sha text NOT NULL CHECK(source_inventory_sha~'^[a-f0-9]{64}$'),prepared_inventory_sha text NOT NULL CHECK(prepared_inventory_sha~'^[a-f0-9]{64}$'),
 verified_connection boolean NOT NULL CHECK(verified_connection),worker_isolation_verified boolean NOT NULL CHECK(worker_isolation_verified),
 cron_db text NOT NULL CHECK(cron_db<>'' AND cron_db<>database_name),net_db text NOT NULL CHECK(net_db<>'' AND net_db<>database_name),observed_at timestamptz NOT NULL,
 UNIQUE(singleton,database_oid,project_ref,epoch,revision,repaired_sha)
);
CREATE TABLE powerhub_private.cba_launch_decision(
 lane text PRIMARY KEY CHECK(lane IN ('finance','offline','queue')),singleton boolean NOT NULL CHECK(singleton),database_oid oid NOT NULL,project_ref text NOT NULL,epoch integer NOT NULL,revision text NOT NULL,repaired_sha text NOT NULL,
 approved boolean NOT NULL DEFAULT false,
 FOREIGN KEY(singleton,database_oid,project_ref,epoch,revision,repaired_sha) REFERENCES powerhub_private.cba_launch_target(singleton,database_oid,project_ref,epoch,revision,repaired_sha)
);
ALTER TABLE powerhub_private.cba_launch_target ENABLE ROW LEVEL SECURITY;
ALTER TABLE powerhub_private.cba_launch_decision ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE powerhub_private.cba_launch_target,powerhub_private.cba_launch_decision FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION powerhub_private.cba_launch_target_immutable() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $immutable$
BEGIN RAISE EXCEPTION 'CB_A_LAUNCH_TARGET_IMMUTABLE' USING ERRCODE='55000'; END;
$immutable$;
REVOKE ALL ON FUNCTION powerhub_private.cba_launch_target_immutable() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER cba_launch_target_immutable BEFORE UPDATE OR DELETE ON powerhub_private.cba_launch_target FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_launch_target_immutable();
-- Check the live database and physical worker boundary even after a trusted
-- control-plane binding. The empty registry does not supply such a binding.
CREATE FUNCTION powerhub_private.cba_launch_target_matches(t powerhub_private.cba_launch_target) RETURNS boolean
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $matches$
DECLARE cluster_hash text;
BEGIN
 IF t IS NULL OR NOT t.verified_connection OR NOT t.worker_isolation_verified OR t.database_name<>current_database()
 OR NOT EXISTS(SELECT FROM pg_catalog.pg_database p WHERE p.oid=t.database_oid AND p.datname=current_database())
 OR t.observed_at>transaction_timestamp() OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM t.cron_db
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM t.net_db
 OR NOT pg_has_role(current_user,'pg_read_all_stats','USAGE')
 OR NOT has_function_privilege(current_user,'pg_catalog.pg_control_system()','EXECUTE')
 THEN RETURN false; END IF;
 SELECT encode(sha256(convert_to(c.system_identifier::text,'UTF8')),'hex') INTO STRICT cluster_hash FROM pg_catalog.pg_control_system() c;
 RETURN cluster_hash=t.system_identifier_sha AND NOT EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database()
  AND (coalesce(backend_type,'')~*'(cron|pg_net)' OR coalesce(application_name,'')~*'^pg[_ -]?(cron|net)'));
END;$matches$;
REVOKE ALL ON FUNCTION powerhub_private.cba_launch_target_matches(powerhub_private.cba_launch_target) FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION powerhub_private.cba_launch_admits(p_lane text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $admission$
 SELECT EXISTS(SELECT FROM powerhub_private.cba_launch_target t JOIN powerhub_private.cba_launch_decision d ON (d.singleton,d.database_oid,d.project_ref,d.epoch,d.revision,d.repaired_sha)=(t.singleton,t.database_oid,t.project_ref,t.epoch,t.revision,t.repaired_sha)
 WHERE t.singleton AND d.lane=$1 AND d.approved AND powerhub_private.cba_launch_target_matches(t));
$admission$;
CREATE FUNCTION powerhub_private.cba_launch_admits_locked(p_lane text) RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $locked$
DECLARE bound powerhub_private.cba_launch_target%ROWTYPE;
BEGIN
 IF p_lane IS NULL OR p_lane NOT IN ('finance','offline','queue') THEN RETURN false; END IF;
 SELECT t.* INTO bound FROM powerhub_private.cba_launch_target t
 WHERE t.singleton AND powerhub_private.cba_launch_target_matches(t) FOR SHARE OF t;
 IF NOT FOUND THEN RETURN false; END IF;
 PERFORM 1 FROM powerhub_private.cba_launch_decision d WHERE d.lane=p_lane AND d.approved AND (d.singleton,d.database_oid,d.project_ref,d.epoch,d.revision,d.repaired_sha)=(bound.singleton,bound.database_oid,bound.project_ref,bound.epoch,bound.revision,bound.repaired_sha) FOR SHARE OF d;
 RETURN FOUND;
END;$locked$;
REVOKE ALL ON FUNCTION powerhub_private.cba_launch_admits(text),powerhub_private.cba_launch_admits_locked(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION powerhub_private.cba_launch_admits(text),powerhub_private.cba_launch_admits_locked(text) TO service_role;
CREATE FUNCTION powerhub_private.cba_launch_guard_queue_update() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $guard$
BEGIN IF powerhub_private.cba_launch_admits_locked('queue') IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_COMBINED_LANE_NOT_APPROVED' USING ERRCODE='42501'; END IF; RETURN NEW; END;$guard$;
REVOKE ALL ON FUNCTION powerhub_private.cba_launch_guard_queue_update() FROM PUBLIC,anon,authenticated,service_role;
-- Diagnostic only: strict boolean from exact source-bound tuple. This RPC
-- does not grant execution authority and cannot activate a registry lane.
CREATE FUNCTION public.powerhub_cba_launch_lane_status_candidate(p_lane text,p_origin text,p_project_ref text,p_epoch integer,p_revision text,p_repaired_sha text,p_catalog_sha text,p_source_inventory_sha text,p_prepared_inventory_sha text)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $observe$
 SELECT EXISTS(SELECT FROM powerhub_private.cba_launch_target t WHERE t.singleton AND t.origin=p_origin AND t.project_ref=p_project_ref AND t.epoch=p_epoch AND t.revision=p_revision AND t.repaired_sha=p_repaired_sha AND t.catalog_sha=p_catalog_sha AND t.source_inventory_sha=p_source_inventory_sha AND t.prepared_inventory_sha=p_prepared_inventory_sha AND powerhub_private.cba_launch_admits(p_lane));
$observe$;
REVOKE ALL ON FUNCTION public.powerhub_cba_launch_lane_status_candidate(text,text,text,integer,text,text,text,text,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_launch_lane_status_candidate(text,text,text,integer,text,text,text,text,text) TO service_role;
-- Offline reconnect is distinct from the ordinary online reading writer.
-- Bind the exact repaired online implementation, leave it unchanged, and
-- take the offline decision lock before delegating a narrow manual reading.
DO $reading_pin$
DECLARE f pg_proc;
BEGIN
 SELECT * INTO STRICT f FROM pg_proc WHERE oid='public.powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamp with time zone,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)'::regprocedure;
 IF pg_get_userbyid(f.proowner)<>'postgres' OR f.prosecdef OR f.provolatile<>'v' OR encode(sha256(convert_to(f.prosrc,'UTF8')),'hex')<>'6099017262e541a609292fe9497eeac93bc8bc7435a8a40a9850d8f0486fed6f'
 OR has_function_privilege('anon',f.oid,'EXECUTE') OR has_function_privilege('authenticated',f.oid,'EXECUTE') OR NOT has_function_privilege('service_role',f.oid,'EXECUTE') THEN RAISE EXCEPTION 'CB_A_LAUNCH_ONLINE_READING_PIN_DRIFT'; END IF;
END $reading_pin$;
CREATE FUNCTION public.powerhub_cba_reconnect_offline_reading_candidate(p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_subscriber_id bigint,p_client_operation_id uuid,p_reading_at timestamptz,p_reading_value numeric)
 RETURNS TABLE(reading_id bigint,consumption_kwh numeric,status text,replayed boolean) LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $reconnect$
BEGIN
 IF powerhub_private.cba_launch_admits_locked('offline') IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_COMBINED_LANE_NOT_APPROVED' USING ERRCODE='42501'; END IF;
 RETURN QUERY SELECT r.reading_id,r.consumption_kwh,r.status,r.replayed FROM public.powerhub_mobile_create_field_reading(p_tenant_id,p_site_id,p_user_id,p_subscriber_id,p_client_operation_id,p_reading_at,p_reading_value,'manual',NULL::text,NULL::text,NULL::text,false,false,'technician',NULL::double precision,NULL::double precision) r;
END $reconnect$;
REVOKE ALL ON FUNCTION public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric) TO service_role;
CREATE TEMP TABLE cba_launch_transform_pins ON COMMIT DROP AS SELECT * FROM jsonb_to_recordset(:'cba_launch_pins'::jsonb) AS p(identity text,lane text,locked boolean,original boolean,"originalBodySha256" text,"anchorSha256" text,"preparedBodySha256" text,"permanentBodySha256" text,"securityDefiner" boolean,"serviceExecute" boolean);
DO $overlay$
DECLARE x record; p pg_proc; old_guard text; new_guard text; changed int:=0;
BEGIN
 IF (SELECT count(*) FROM cba_launch_transform_pins)<>15 OR (SELECT count(DISTINCT identity) FROM cba_launch_transform_pins)<>15
 OR (SELECT count(*) FROM cba_launch_transform_pins WHERE original)<>12 OR (SELECT count(*) FROM cba_launch_transform_pins WHERE NOT locked)<>4
 OR (SELECT count(*) FROM cba_launch_transform_pins WHERE lane='finance')<>13 OR (SELECT count(*) FROM cba_launch_transform_pins WHERE lane='offline')<>1 OR (SELECT count(*) FROM cba_launch_transform_pins WHERE lane='queue')<>1
 THEN RAISE EXCEPTION 'CB_A_LAUNCH_PIN_SCOPE'; END IF;
 FOR x IN SELECT * FROM cba_launch_transform_pins ORDER BY identity LOOP
  IF x.identity NOT LIKE 'public.%' OR x.lane NOT IN ('finance','offline','queue') OR x.locked IS NULL OR x.original IS NULL
  OR x."preparedBodySha256" !~ '^[a-f0-9]{64}$' OR x."permanentBodySha256" !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION 'CB_A_LAUNCH_PIN_INVALID'; END IF;
  SELECT f.* INTO STRICT p FROM pg_proc f WHERE f.oid=to_regprocedure(x.identity) AND pg_get_userbyid(f.proowner)='postgres';
  old_guard:='cba_combined_admission_probe.'||CASE WHEN x.locked THEN 'admits_locked' ELSE 'admits' END;
  new_guard:='powerhub_private.cba_launch_'||CASE WHEN x.locked THEN 'admits_locked' ELSE 'admits' END;
  IF encode(sha256(convert_to(p.prosrc,'UTF8')),'hex') IS DISTINCT FROM x."preparedBodySha256" OR cardinality(string_to_array(p.prosrc,old_guard))<>2
  OR p.prosecdef IS DISTINCT FROM x."securityDefiner" OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE')
  OR has_function_privilege('service_role',p.oid,'EXECUTE') IS DISTINCT FROM x."serviceExecute" THEN RAISE EXCEPTION 'CB_A_LAUNCH_PREPARED_BODY_DRIFT: %',x.identity; END IF;
  EXECUTE replace(pg_get_functiondef(p.oid),old_guard,new_guard);
  IF NOT EXISTS(SELECT FROM pg_proc f WHERE f.oid=p.oid AND to_jsonb(f)-'prosrc'=to_jsonb(p)-'prosrc' AND f.prosrc=replace(p.prosrc,old_guard,new_guard) AND encode(sha256(convert_to(f.prosrc,'UTF8')),'hex')=x."permanentBodySha256") THEN RAISE EXCEPTION 'CB_A_LAUNCH_TRANSFORM_DRIFT: %',x.identity; END IF;
  changed:=changed+1;
 END LOOP;
 IF changed<>15 OR NOT EXISTS(SELECT FROM pg_trigger WHERE tgname='cba_combined_queue_dispatch_fence' AND tgrelid='public.notification_messages'::regclass AND tgfoid='cba_combined_admission_probe.guard_queue_update()'::regprocedure AND tgtype=19 AND tgenabled='O' AND NOT tgisinternal)
 OR NOT EXISTS(SELECT FROM pg_trigger WHERE tgfoid='public.powerhub_guard_unified_automation_insert_cba()'::regprocedure AND tgrelid='public.notification_messages'::regclass AND tgtype=23 AND tgenabled='O' AND NOT tgisinternal)
 THEN RAISE EXCEPTION 'CB_A_LAUNCH_TRIGGER_SCOPE'; END IF;
END $overlay$;
DROP TRIGGER cba_combined_queue_dispatch_fence ON public.notification_messages;
CREATE TRIGGER cba_launch_queue_dispatch_fence BEFORE UPDATE ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_launch_guard_queue_update();
DO $acl$
DECLARE role_name oid:='service_role'::regrole;
BEGIN
 IF EXISTS(SELECT FROM powerhub_private.cba_launch_target) OR EXISTS(SELECT FROM powerhub_private.cba_launch_decision)
 OR EXISTS(SELECT FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid IN ('powerhub_private.cba_launch_target'::regclass,'powerhub_private.cba_launch_decision'::regclass) AND a.grantee<>c.relowner)
 OR EXISTS(SELECT FROM pg_class c WHERE c.oid IN ('powerhub_private.cba_launch_target'::regclass,'powerhub_private.cba_launch_decision'::regclass) AND NOT c.relrowsecurity)
 OR EXISTS(SELECT FROM pg_proc f CROSS JOIN LATERAL aclexplode(coalesce(f.proacl,acldefault('f',f.proowner))) a WHERE f.oid IN ('powerhub_private.cba_launch_admits(text)'::regprocedure,'powerhub_private.cba_launch_admits_locked(text)'::regprocedure,'powerhub_private.cba_launch_guard_queue_update()'::regprocedure,'powerhub_private.cba_launch_target_immutable()'::regprocedure,'powerhub_private.cba_launch_target_matches(powerhub_private.cba_launch_target)'::regprocedure,'public.powerhub_cba_launch_lane_status_candidate(text,text,text,integer,text,text,text,text,text)'::regprocedure,'public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric)'::regprocedure)
 AND a.grantee<>f.proowner AND NOT (a.grantee=role_name AND NOT a.is_grantable AND a.privilege_type='EXECUTE' AND f.oid IN ('powerhub_private.cba_launch_admits(text)'::regprocedure,'powerhub_private.cba_launch_admits_locked(text)'::regprocedure,'public.powerhub_cba_launch_lane_status_candidate(text,text,text,integer,text,text,text,text,text)'::regprocedure,'public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric)'::regprocedure)))
 OR NOT has_function_privilege('service_role','powerhub_private.cba_launch_admits(text)','EXECUTE') OR NOT has_function_privilege('service_role','powerhub_private.cba_launch_admits_locked(text)','EXECUTE') OR NOT has_function_privilege('service_role','public.powerhub_cba_launch_lane_status_candidate(text,text,text,integer,text,text,text,text,text)','EXECUTE')
 OR has_function_privilege('anon','public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric)','EXECUTE') OR has_function_privilege('authenticated','public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric)','EXECUTE') OR NOT has_function_privilege('service_role','public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric)','EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_LAUNCH_REGISTRY_ACL_OR_BOUND_STATE'; END IF;
END $acl$;
SET LOCAL ROLE service_role;
DO $closed$
BEGIN
 IF EXISTS(SELECT FROM unnest(ARRAY['finance','offline','queue','unexpected',NULL]) l(lane) WHERE powerhub_private.cba_launch_admits(lane) OR powerhub_private.cba_launch_admits_locked(lane)) THEN RAISE EXCEPTION 'CB_A_LAUNCH_UNBOUND_ADMITTED'; END IF;
 IF public.powerhub_cba_launch_lane_status_candidate('finance','https://wfsaitbkrxjufhihjyim.supabase.co','wfsaitbkrxjufhihjyim',2,repeat('a',40),repeat('b',64),repeat('c',64),repeat('d',64),repeat('e',64)) IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_LAUNCH_UNBOUND_STATUS_ADMITTED'; END IF;
 BEGIN PERFORM public.powerhub_refund_subscriber_security_deposit(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::numeric,NULL::text,NULL::bigint,NULL::text,NULL::text,NULL::uuid,false);RAISE EXCEPTION 'CB_A_LAUNCH_REFUND_ENTERED';EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;END;
 BEGIN PERFORM public.powerhub_cba_reserve_offline_reading_device(NULL::uuid,NULL::uuid,NULL::timestamptz,NULL::timestamptz);RAISE EXCEPTION 'CB_A_LAUNCH_OFFLINE_ENTERED';EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;END;
 BEGIN PERFORM public.powerhub_cba_reconnect_offline_reading_candidate(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::timestamptz,NULL::numeric);RAISE EXCEPTION 'CB_A_LAUNCH_OFFLINE_RECONNECT_ENTERED';EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;END;
 BEGIN INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient) VALUES(0,'sms','manual','0000000000');RAISE EXCEPTION 'CB_A_LAUNCH_QUEUE_ENTERED';EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;END;
END $closed$;RESET ROLE;
ROLLBACK;
DO $rolledback$
BEGIN IF to_regclass('powerhub_private.cba_launch_target') IS NOT NULL OR to_regclass('powerhub_private.cba_launch_decision') IS NOT NULL OR to_regprocedure('powerhub_private.cba_launch_admits(text)') IS NOT NULL OR to_regprocedure('powerhub_private.cba_launch_admits_locked(text)') IS NOT NULL OR to_regprocedure('public.powerhub_cba_launch_lane_status_candidate(text,text,text,integer,text,text,text,text,text)') IS NOT NULL OR to_regprocedure('public.powerhub_cba_reconnect_offline_reading_candidate(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric)') IS NOT NULL OR EXISTS(SELECT FROM pg_trigger WHERE tgname='cba_launch_queue_dispatch_fence' AND tgrelid='public.notification_messages'::regclass) OR NOT EXISTS(SELECT FROM pg_trigger WHERE tgname='cba_combined_queue_dispatch_fence' AND tgrelid='public.notification_messages'::regclass) OR EXISTS(SELECT FROM public.notification_messages) THEN RAISE EXCEPTION 'CB_A_LAUNCH_REGISTRY_ROLLBACK_DRIFT';END IF;END $rolledback$;
\echo PR359_CBA_PERMANENT_REGISTRY_CLOSED_PASS routines=15 unbound=true owner_only=true body_acl_exact=true actual_refund_offline_queue_denied=true rollback=true hosted=false
