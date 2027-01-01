-- Versioned product custody schema CANDIDATE, not a migration or executable scheduler.
-- This file may be loaded ONLY into the dedicated empty disposable PostgreSQL CI database.
-- No business/provider/queue execution, admission change, live actor binding or hosted install.
BEGIN;
DO $guard$
BEGIN
  IF current_database() <> 'ph_external_checkpoint_candidate_v1'
     OR current_user <> 'postgres' OR session_user <> 'postgres'
     OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
     OR EXISTS (SELECT FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema'))
     OR EXISTS (SELECT FROM pg_extension WHERE extname <> 'plpgsql')
     OR to_regnamespace('powerhub_private') IS NOT NULL
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_DISPOSABLE_ONLY'; END IF;
END
$guard$;
CREATE SCHEMA powerhub_private AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA powerhub_private FROM PUBLIC;

-- One stable target/epoch/family/occurrence/phase key; immutable pinned source revision.
-- v1 implements only the currently derived invoice-dispatch source estimate.
-- All records are isolated proof metadata, never execution or provider authority.
CREATE TABLE powerhub_private.cba_external_schedule_checkpoint_v1 (
  checkpoint_key text PRIMARY KEY CHECK (checkpoint_key ~ '^[a-f0-9]{64}$'),
  binding_sha text NOT NULL CHECK (binding_sha ~ '^[a-f0-9]{64}$'),
  schema_epoch integer NOT NULL CHECK (schema_epoch=2),
  source_revision text NOT NULL CHECK (source_revision ~ '^[a-f0-9]{40}$'),
  family text NOT NULL CHECK (family='notification_cycle'),
  occurrence_sha text NOT NULL CHECK (occurrence_sha ~ '^[a-f0-9]{64}$'),
  phase text NOT NULL CHECK (phase='invoice_dispatch'),
  reservation_sha text NOT NULL CHECK (reservation_sha ~ '^[a-f0-9]{64}$'),
  plan_sha text NOT NULL CHECK (plan_sha ~ '^[a-f0-9]{64}$'),
  application_budget integer NOT NULL CHECK (application_budget BETWEEN 3 AND 40),
  planned_count integer NOT NULL CHECK (planned_count BETWEEN 0 AND 4),
  tenant_audit_count integer NOT NULL CHECK (tenant_audit_count BETWEEN 0 AND planned_count),
  reserved_calls integer NOT NULL,
  revision integer NOT NULL CHECK (revision IN (1,2)),
  state text NOT NULL CHECK (state IN ('in_progress','completed','deferred','needs_reconciliation')),
  isolation_only boolean NOT NULL DEFAULT true CHECK (isolation_only),
  live_actor_binding_verified boolean NOT NULL DEFAULT false CHECK (NOT live_actor_binding_verified),
  authoritative_effect_verified boolean NOT NULL DEFAULT false CHECK (NOT authoritative_effect_verified),
  execution_authorized boolean NOT NULL DEFAULT false CHECK (NOT execution_authorized),
  activation_authorized boolean NOT NULL DEFAULT false CHECK (NOT activation_authorized),
  continuation_authorized boolean NOT NULL DEFAULT false CHECK (NOT continuation_authorized),
  release_authorized boolean NOT NULL DEFAULT false CHECK (NOT release_authorized),
  UNIQUE (binding_sha,schema_epoch,family,occurrence_sha,phase),
  CHECK ((planned_count=0 AND tenant_audit_count=0) OR (planned_count>0 AND tenant_audit_count>0)),
  CHECK (reserved_calls=3+8*planned_count+2*tenant_audit_count AND reserved_calls<=application_budget),
  CHECK ((revision=1)=(state='in_progress'))
);
-- receipt_sha is scoped to checkpoint_key; opaque refs may repeat across checkpoints.
CREATE TABLE powerhub_private.cba_external_schedule_receipt_v1 (
  checkpoint_key text PRIMARY KEY REFERENCES powerhub_private.cba_external_schedule_checkpoint_v1(checkpoint_key),
  receipt_sha text NOT NULL CHECK (receipt_sha ~ '^[a-f0-9]{64}$'),
  terminal_state text NOT NULL CHECK (terminal_state IN ('completed','deferred','needs_reconciliation')),
  handoff_sha text CHECK (handoff_sha ~ '^[a-f0-9]{64}$'),
  effect_receipt_sha text CHECK (effect_receipt_sha ~ '^[a-f0-9]{64}$'),
  observed_calls integer CHECK (observed_calls BETWEEN 0 AND 40),
  known_deferred integer CHECK (known_deferred BETWEEN 0 AND 200),
  possible_backlog boolean,
  unresolved_reason text CHECK (unresolved_reason IN ('interrupted','outcome_unconfirmed','receipt_conflict','budget_unverified')),
  synthetic_only boolean NOT NULL DEFAULT true CHECK (synthetic_only),
  authoritative_effect_verified boolean NOT NULL DEFAULT false CHECK (NOT authoritative_effect_verified),
  CHECK (
    (terminal_state='needs_reconciliation' AND effect_receipt_sha IS NULL AND observed_calls IS NULL
      AND known_deferred IS NULL AND possible_backlog IS NULL AND unresolved_reason IS NOT NULL)
    OR
    (terminal_state IN ('completed','deferred') AND handoff_sha IS NOT NULL AND effect_receipt_sha IS NOT NULL
      AND observed_calls IS NOT NULL AND known_deferred IS NOT NULL AND possible_backlog IS NOT NULL
      AND unresolved_reason IS NULL
      AND ((terminal_state='completed' AND known_deferred=0 AND NOT possible_backlog)
        OR (terminal_state='deferred' AND (known_deferred>0 OR possible_backlog))))
  )
);
CREATE TABLE powerhub_private.cba_external_schedule_audit_v1 (
  checkpoint_key text NOT NULL REFERENCES powerhub_private.cba_external_schedule_checkpoint_v1(checkpoint_key),
  event_kind text NOT NULL CHECK (event_kind IN ('reserved','source_revision_conflict','reservation_conflict','receipt_recorded','receipt_conflict','needs_reconciliation','reconciliation_conflict')),
  evidence_sha text NOT NULL CHECK (evidence_sha ~ '^[a-f0-9]{64}$'),
  observed_revision integer NOT NULL CHECK (observed_revision IN (1,2)),
  PRIMARY KEY (checkpoint_key,event_kind,evidence_sha)
);
ALTER TABLE powerhub_private.cba_external_schedule_checkpoint_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE powerhub_private.cba_external_schedule_receipt_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE powerhub_private.cba_external_schedule_audit_v1 ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION powerhub_private.cba_external_schedule_local_guard_v1()
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $guard$
BEGIN
  IF current_database() <> 'ph_external_checkpoint_candidate_v1'
     OR current_user <> 'postgres' OR session_user <> 'postgres'
     OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_DISPOSABLE_ONLY' USING ERRCODE='42501'; END IF;
END
$guard$;

CREATE FUNCTION powerhub_private.cba_external_schedule_immutable_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $immutable$
BEGIN
  RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_RECEIPT_IMMUTABLE' USING ERRCODE='55000';
END
$immutable$;
CREATE TRIGGER cba_external_receipt_immutable_v1 BEFORE UPDATE OR DELETE ON powerhub_private.cba_external_schedule_receipt_v1
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_external_audit_immutable_v1 BEFORE UPDATE OR DELETE ON powerhub_private.cba_external_schedule_audit_v1
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_external_receipt_no_truncate_v1 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_receipt_v1
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_external_audit_no_truncate_v1 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_audit_v1
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_external_checkpoint_no_delete_v1 BEFORE DELETE ON powerhub_private.cba_external_schedule_checkpoint_v1
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_external_checkpoint_no_truncate_v1 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_checkpoint_v1
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
-- Owner remains trusted (can alter/drop objects); this prevents ordinary DML identity drift.
CREATE FUNCTION powerhub_private.cba_external_schedule_checkpoint_identity_v1()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $identity$
BEGIN
  IF (to_jsonb(OLD)-'revision'-'state') IS DISTINCT FROM (to_jsonb(NEW)-'revision'-'state')
    OR OLD.revision<>1 OR OLD.state<>'in_progress' OR NEW.revision<>2
    OR NEW.state NOT IN ('completed','deferred','needs_reconciliation')
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_IDENTITY_IMMUTABLE' USING ERRCODE='55000'; END IF;
  RETURN NEW;
END
$identity$;
CREATE TRIGGER cba_external_checkpoint_identity_v1 BEFORE UPDATE ON powerhub_private.cba_external_schedule_checkpoint_v1
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_checkpoint_identity_v1();

-- Metadata-only response, never a work cursor, actor or execution authorization.
CREATE FUNCTION powerhub_private.cba_external_schedule_status_v1(p_key text,p_disposition text)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $status$
SELECT jsonb_build_object('checkpointKey',c.checkpoint_key,'revision',c.revision,'state',c.state,
  'disposition',p_disposition,'reconciliationRequired',c.state='needs_reconciliation' OR EXISTS(
    SELECT FROM powerhub_private.cba_external_schedule_audit_v1 a
    WHERE a.checkpoint_key=c.checkpoint_key AND a.event_kind IN ('source_revision_conflict','reservation_conflict','receipt_conflict','reconciliation_conflict')),
  'isolationOnly',true,'liveActorBindingVerified',false,'authoritativeEffectVerified',false,
  'executionAuthorized',false,'activationAuthorized',false,'continuationAuthorized',false,'releaseAuthorized',false)
FROM powerhub_private.cba_external_schedule_checkpoint_v1 c WHERE c.checkpoint_key=p_key
$status$;

-- Atomic metadata reservation only. No caller or effect is authorized by this record.
CREATE FUNCTION powerhub_private.cba_external_schedule_reserve_v1(
  p_binding_sha text,p_epoch integer,p_source_revision text,p_family text,p_occurrence_sha text,p_phase text,
  p_expected_revision integer,p_reservation_sha text,p_plan_sha text,p_budget integer,p_planned integer,p_tenants integer,p_reserved integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $reserve$
DECLARE k text; c powerhub_private.cba_external_schedule_checkpoint_v1%ROWTYPE; n integer; attempted_sha text;
BEGIN
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
  IF p_family IS DISTINCT FROM 'notification_cycle' OR p_phase IS DISTINCT FROM 'invoice_dispatch' THEN
    RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_PHASE_BOUND_UNVERIFIED' USING ERRCODE='22023';
  END IF;
  IF p_epoch IS DISTINCT FROM 2 OR p_expected_revision IS DISTINCT FROM 0
    OR NOT coalesce(p_binding_sha ~ '^[a-f0-9]{64}$',false)
    OR NOT coalesce(p_source_revision ~ '^[a-f0-9]{40}$',false)
    OR NOT coalesce(p_occurrence_sha ~ '^[a-f0-9]{64}$',false)
    OR NOT coalesce(p_reservation_sha ~ '^[a-f0-9]{64}$',false)
    OR NOT coalesce(p_plan_sha ~ '^[a-f0-9]{64}$',false)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_SCOPE_UNVERIFIED' USING ERRCODE='22023'; END IF;
  IF NOT coalesce(p_budget BETWEEN 3 AND 40 AND p_planned BETWEEN 0 AND 4
    AND p_tenants BETWEEN 0 AND p_planned
    AND ((p_planned=0 AND p_tenants=0) OR (p_planned>0 AND p_tenants>0))
    AND p_reserved=3+8*p_planned::bigint+2*p_tenants::bigint AND p_reserved<=p_budget,false)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_BUDGET_UNVERIFIED' USING ERRCODE='22023'; END IF;
  k:=encode(sha256(convert_to(jsonb_build_array('checkpoint-v1',p_binding_sha,p_epoch,p_family,p_occurrence_sha,p_phase)::text,'UTF8')),'hex');
  INSERT INTO powerhub_private.cba_external_schedule_checkpoint_v1(
    checkpoint_key,binding_sha,schema_epoch,source_revision,family,occurrence_sha,phase,reservation_sha,plan_sha,
    application_budget,planned_count,tenant_audit_count,reserved_calls,revision,state)
  VALUES(k,p_binding_sha,p_epoch,p_source_revision,p_family,p_occurrence_sha,p_phase,p_reservation_sha,p_plan_sha,
    p_budget,p_planned,p_tenants,p_reserved,1,'in_progress') ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n=ROW_COUNT;
  SELECT * INTO STRICT c FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE checkpoint_key=k FOR UPDATE;
  IF (c.binding_sha,c.schema_epoch,c.family,c.occurrence_sha,c.phase)
    IS DISTINCT FROM (p_binding_sha,p_epoch,p_family,p_occurrence_sha,p_phase) THEN
    RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_SCOPE_UNVERIFIED';
  END IF;
  attempted_sha:=encode(sha256(convert_to(jsonb_build_array('reservation-attempt-v1',p_binding_sha,p_epoch,p_source_revision,p_family,p_occurrence_sha,p_phase,p_expected_revision,p_reservation_sha,p_plan_sha,p_budget,p_planned,p_tenants,p_reserved)::text,'UTF8')),'hex');
  IF c.source_revision IS DISTINCT FROM p_source_revision THEN
    INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(k,'source_revision_conflict',attempted_sha,c.revision) ON CONFLICT DO NOTHING;
    RETURN powerhub_private.cba_external_schedule_status_v1(k,'reconciliation_required');
  END IF;
  IF n=1 THEN
    INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(k,'reserved',p_reservation_sha,1);
    RETURN powerhub_private.cba_external_schedule_status_v1(k,'reserved');
  ELSIF (c.reservation_sha,c.plan_sha,c.application_budget,c.planned_count,c.tenant_audit_count,c.reserved_calls)
       IS NOT DISTINCT FROM (p_reservation_sha,p_plan_sha,p_budget,p_planned,p_tenants,p_reserved) THEN
    RETURN powerhub_private.cba_external_schedule_status_v1(k,'exact_replay');
  END IF;
  INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(k,'reservation_conflict',attempted_sha,c.revision) ON CONFLICT DO NOTHING;
  RETURN powerhub_private.cba_external_schedule_status_v1(k,'reconciliation_required');
END
$reserve$;

-- Terminal receipt records synthetic opaque cross-boundary references, NOT proof
-- of actual domain/provider effects. No handoff, effect, replay or continuation is invoked.
CREATE FUNCTION powerhub_private.cba_external_schedule_finish_v1(
  p_key text,p_binding_sha text,p_source_revision text,p_occurrence_sha text,p_expected_revision integer,
  p_reservation_sha text,p_plan_sha text,p_receipt_sha text,p_terminal_state text,p_handoff_sha text,
  p_effect_receipt_sha text,p_observed integer,p_known_deferred integer,p_possible_backlog boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $finish$
DECLARE c powerhub_private.cba_external_schedule_checkpoint_v1%ROWTYPE;
        r powerhub_private.cba_external_schedule_receipt_v1%ROWTYPE;
        attempted_sha text;
BEGIN
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
  SELECT * INTO c FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE checkpoint_key=p_key FOR UPDATE;
  IF NOT FOUND OR p_expected_revision IS DISTINCT FROM 1
    OR (c.binding_sha,c.source_revision,c.occurrence_sha,c.reservation_sha,c.plan_sha)
      IS DISTINCT FROM (p_binding_sha,p_source_revision,p_occurrence_sha,p_reservation_sha,p_plan_sha)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_SCOPE_UNVERIFIED' USING ERRCODE='22023'; END IF;
  attempted_sha:=encode(sha256(convert_to(jsonb_build_array('receipt-attempt-v1',p_key,p_binding_sha,p_source_revision,p_occurrence_sha,p_expected_revision,p_reservation_sha,p_plan_sha,p_receipt_sha,p_terminal_state,p_handoff_sha,p_effect_receipt_sha,p_observed,p_known_deferred,p_possible_backlog)::text,'UTF8')),'hex');
  IF NOT coalesce(p_receipt_sha ~ '^[a-f0-9]{64}$' AND p_handoff_sha ~ '^[a-f0-9]{64}$'
    AND p_effect_receipt_sha ~ '^[a-f0-9]{64}$' AND p_observed BETWEEN 0 AND c.reserved_calls
    AND p_known_deferred BETWEEN 0 AND 200 AND p_possible_backlog IS NOT NULL
    AND ((p_terminal_state='completed' AND p_known_deferred=0 AND NOT p_possible_backlog)
      OR (p_terminal_state='deferred' AND (p_known_deferred>0 OR p_possible_backlog))),false)
  THEN
    INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(p_key,'receipt_conflict',
      attempted_sha,c.revision) ON CONFLICT DO NOTHING;
    RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'reconciliation_required');
  END IF;
  IF c.revision=2 THEN
    SELECT * INTO STRICT r FROM powerhub_private.cba_external_schedule_receipt_v1 WHERE checkpoint_key=p_key;
    IF (r.receipt_sha,r.terminal_state,r.handoff_sha,r.effect_receipt_sha,r.observed_calls,r.known_deferred,r.possible_backlog)
      IS NOT DISTINCT FROM (p_receipt_sha,p_terminal_state,p_handoff_sha,p_effect_receipt_sha,p_observed,p_known_deferred,p_possible_backlog)
    THEN RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'exact_replay'); END IF;
    INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(p_key,'receipt_conflict',attempted_sha,c.revision) ON CONFLICT DO NOTHING;
    RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'reconciliation_required');
  END IF;
  IF EXISTS(SELECT FROM powerhub_private.cba_external_schedule_audit_v1
    WHERE checkpoint_key=p_key AND event_kind IN ('source_revision_conflict','reservation_conflict','receipt_conflict','reconciliation_conflict')) THEN
    RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'reconciliation_required');
  END IF;
  INSERT INTO powerhub_private.cba_external_schedule_receipt_v1(
    checkpoint_key,receipt_sha,terminal_state,handoff_sha,effect_receipt_sha,observed_calls,known_deferred,possible_backlog)
  VALUES(p_key,p_receipt_sha,p_terminal_state,p_handoff_sha,p_effect_receipt_sha,p_observed,p_known_deferred,p_possible_backlog);
  UPDATE powerhub_private.cba_external_schedule_checkpoint_v1 SET revision=2,state=p_terminal_state
    WHERE checkpoint_key=p_key AND revision=p_expected_revision AND state='in_progress';
  IF NOT FOUND THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_REVISION_CONFLICT'; END IF;
  INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(p_key,'receipt_recorded',p_receipt_sha,2);
  RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'receipt_recorded');
END
$finish$;

-- Record uncertainty explicitly, never a reviewed positive disposition. Reviewer
-- identity and future cross-boundary protocol remain unresolved; no recovery executor.
CREATE FUNCTION powerhub_private.cba_external_schedule_uncertain_v1(
  p_key text,p_binding_sha text,p_source_revision text,p_occurrence_sha text,p_expected_revision integer,
  p_reservation_sha text,p_plan_sha text,p_evidence_sha text,p_handoff_sha text,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $uncertain$
DECLARE c powerhub_private.cba_external_schedule_checkpoint_v1%ROWTYPE;
        r powerhub_private.cba_external_schedule_receipt_v1%ROWTYPE;
        attempted_sha text;
BEGIN
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
  SELECT * INTO c FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE checkpoint_key=p_key FOR UPDATE;
  IF NOT FOUND OR p_expected_revision IS DISTINCT FROM 1
    OR (c.binding_sha,c.source_revision,c.occurrence_sha,c.reservation_sha,c.plan_sha)
      IS DISTINCT FROM (p_binding_sha,p_source_revision,p_occurrence_sha,p_reservation_sha,p_plan_sha)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_SCOPE_UNVERIFIED' USING ERRCODE='22023'; END IF;
  attempted_sha:=encode(sha256(convert_to(jsonb_build_array('uncertain-attempt-v1',p_key,p_binding_sha,p_source_revision,p_occurrence_sha,p_expected_revision,p_reservation_sha,p_plan_sha,p_evidence_sha,p_handoff_sha,p_reason)::text,'UTF8')),'hex');
  IF NOT coalesce(p_evidence_sha ~ '^[a-f0-9]{64}$'
    AND (p_handoff_sha IS NULL OR p_handoff_sha ~ '^[a-f0-9]{64}$')
    AND p_reason IN ('interrupted','outcome_unconfirmed','receipt_conflict','budget_unverified'),false)
  THEN
    INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(p_key,'reconciliation_conflict',
      attempted_sha,c.revision) ON CONFLICT DO NOTHING;
    RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'reconciliation_required');
  END IF;
  IF c.revision=2 THEN
    SELECT * INTO STRICT r FROM powerhub_private.cba_external_schedule_receipt_v1 WHERE checkpoint_key=p_key;
    IF (r.receipt_sha,r.terminal_state,r.handoff_sha,r.unresolved_reason)
      IS NOT DISTINCT FROM (p_evidence_sha,'needs_reconciliation',p_handoff_sha,p_reason)
    THEN RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'exact_replay'); END IF;
    INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(p_key,'reconciliation_conflict',attempted_sha,c.revision) ON CONFLICT DO NOTHING;
    RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'reconciliation_required');
  END IF;
  INSERT INTO powerhub_private.cba_external_schedule_receipt_v1(checkpoint_key,receipt_sha,terminal_state,handoff_sha,unresolved_reason)
  VALUES(p_key,p_evidence_sha,'needs_reconciliation',p_handoff_sha,p_reason);
  UPDATE powerhub_private.cba_external_schedule_checkpoint_v1 SET revision=2,state='needs_reconciliation'
    WHERE checkpoint_key=p_key AND revision=p_expected_revision AND state='in_progress';
  IF NOT FOUND THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_REVISION_CONFLICT'; END IF;
  INSERT INTO powerhub_private.cba_external_schedule_audit_v1 VALUES(p_key,'needs_reconciliation',p_evidence_sha,2);
  RETURN powerhub_private.cba_external_schedule_status_v1(p_key,'reconciliation_required');
END
$uncertain$;

-- No live actor or app role has access. Scope is a newly created private schema
-- in this disposable database; no existing object or role is changed.
REVOKE ALL ON ALL TABLES IN SCHEMA powerhub_private FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA powerhub_private FROM PUBLIC;
DO $acl$
DECLARE role_name text;
BEGIN
  FOR role_name IN SELECT rolname FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role') LOOP
    EXECUTE format('REVOKE ALL ON SCHEMA powerhub_private FROM %I',role_name);
    EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA powerhub_private FROM %I',role_name);
    EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA powerhub_private FROM %I',role_name);
  END LOOP;
  IF EXISTS(SELECT FROM pg_namespace n CROSS JOIN LATERAL aclexplode(coalesce(n.nspacl,acldefault('n',n.nspowner))) a
    WHERE n.nspname='powerhub_private' AND a.grantee<>n.nspowner)
    OR EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
      CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
      WHERE n.nspname='powerhub_private' AND c.relkind='r' AND a.grantee<>c.relowner)
    OR EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
      CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
      WHERE n.nspname='powerhub_private' AND a.grantee<>p.proowner)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CHECKPOINT_ACL_UNVERIFIED'; END IF;
END
$acl$;
COMMIT;
