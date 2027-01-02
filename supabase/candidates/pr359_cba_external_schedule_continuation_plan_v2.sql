-- Owner-only, isolated metadata planning. Not a migration or execution API.
BEGIN;
DO $guard$
BEGIN
  IF current_database()<>'ph_external_checkpoint_candidate_v1'
    OR current_user<>'postgres' OR session_user<>'postgres'
    OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
    OR to_regnamespace('powerhub_private') IS NULL
    OR to_regclass('powerhub_private.cba_external_schedule_checkpoint_v1') IS NULL
    OR to_regclass('powerhub_private.cba_external_schedule_receipt_v1') IS NULL
    OR to_regclass('powerhub_private.cba_external_schedule_audit_v1') IS NULL
    OR EXISTS(SELECT FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema','powerhub_private'))
    OR EXISTS(SELECT FROM pg_extension WHERE extname<>'plpgsql')
    OR (SELECT count(*) FROM pg_tables WHERE schemaname='powerhub_private')<>3
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_DISPOSABLE_ONLY'; END IF;
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
END
$guard$;

-- A candidate planning request is not a successor reservation, work cursor,
-- provider receipt, effect authorization, or phase advance. One plan per
-- immutable predecessor; source revision and occurrence are pinned in v1.
-- Top-level transaction identity is captured by PostgreSQL, not supplied by
-- the caller. Receipts predating this candidate trigger have no origin proof.
CREATE TABLE powerhub_private.cba_external_schedule_continuation_receipt_origin_v2 (
  checkpoint_key text PRIMARY KEY REFERENCES powerhub_private.cba_external_schedule_receipt_v1(checkpoint_key),
  originating_xact xid8 NOT NULL
);
ALTER TABLE powerhub_private.cba_external_schedule_continuation_receipt_origin_v2 ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION powerhub_private.cba_external_schedule_capture_receipt_origin_v2()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $origin$
BEGIN
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
  INSERT INTO powerhub_private.cba_external_schedule_continuation_receipt_origin_v2 VALUES(NEW.checkpoint_key,pg_current_xact_id());
  RETURN NEW;
END
$origin$;
CREATE TRIGGER cba_continuation_capture_receipt_origin_v2 AFTER INSERT ON powerhub_private.cba_external_schedule_receipt_v1
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_capture_receipt_origin_v2();
CREATE TRIGGER cba_continuation_receipt_origin_immutable_v2 BEFORE UPDATE OR DELETE ON powerhub_private.cba_external_schedule_continuation_receipt_origin_v2
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_continuation_receipt_origin_no_truncate_v2 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_continuation_receipt_origin_v2
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();

CREATE TABLE powerhub_private.cba_external_schedule_continuation_observation_v2 (
  checkpoint_key text PRIMARY KEY REFERENCES powerhub_private.cba_external_schedule_receipt_v1(checkpoint_key),
  observation_sha text NOT NULL UNIQUE CHECK(observation_sha ~ '^[a-f0-9]{64}$'),
  predecessor_receipt_sha text NOT NULL CHECK(predecessor_receipt_sha ~ '^[a-f0-9]{64}$'),
  predecessor_receipt_fingerprint text NOT NULL CHECK(predecessor_receipt_fingerprint ~ '^[a-f0-9]{64}$'),
  predecessor_revision integer NOT NULL CHECK(predecessor_revision=2),
  discovery_content_sha text NOT NULL CHECK(discovery_content_sha ~ '^[a-f0-9]{64}$'),
  observed_count integer NOT NULL CHECK(observed_count BETWEEN 0 AND 200),
  receipt_originating_xact xid8 NOT NULL,
  originating_xact xid8 NOT NULL,
  CHECK(originating_xact<>receipt_originating_xact),
  synthetic_only boolean NOT NULL DEFAULT true CHECK(synthetic_only),
  authoritative_discovery_verified boolean NOT NULL DEFAULT false CHECK(NOT authoritative_discovery_verified),
  UNIQUE(checkpoint_key,observation_sha)
);
CREATE TABLE powerhub_private.cba_external_schedule_continuation_plan_v2 (
  checkpoint_key text PRIMARY KEY REFERENCES powerhub_private.cba_external_schedule_checkpoint_v1(checkpoint_key),
  request_sha text NOT NULL UNIQUE CHECK(request_sha ~ '^[a-f0-9]{64}$'),
  predecessor_receipt_sha text NOT NULL CHECK(predecessor_receipt_sha ~ '^[a-f0-9]{64}$'),
  predecessor_revision integer NOT NULL CHECK(predecessor_revision=2),
  observation_sha text NOT NULL UNIQUE,
  predecessor_receipt_fingerprint text NOT NULL CHECK(predecessor_receipt_fingerprint ~ '^[a-f0-9]{64}$'),
  budget integer NOT NULL CHECK(budget BETWEEN 3 AND 40),
  planned integer NOT NULL CHECK(planned BETWEEN 0 AND 4),
  tenant_count integer NOT NULL CHECK(tenant_count BETWEEN 0 AND planned),
  reserved_calls integer NOT NULL CHECK(reserved_calls=3+8*planned+2*tenant_count AND reserved_calls<=budget),
  CHECK((planned=0 AND tenant_count=0) OR (planned>0 AND tenant_count>0)),
  isolation_only boolean NOT NULL DEFAULT true CHECK(isolation_only),
  planning_only boolean NOT NULL DEFAULT true CHECK(planning_only),
  fresh_synthetic_observation_verified boolean NOT NULL DEFAULT true CHECK(fresh_synthetic_observation_verified),
  authoritative_discovery_verified boolean NOT NULL DEFAULT false CHECK(NOT authoritative_discovery_verified),
  authoritative_effect_verified boolean NOT NULL DEFAULT false CHECK(NOT authoritative_effect_verified),
  continuation_authorized boolean NOT NULL DEFAULT false CHECK(NOT continuation_authorized),
  execution_authorized boolean NOT NULL DEFAULT false CHECK(NOT execution_authorized),
  activation_authorized boolean NOT NULL DEFAULT false CHECK(NOT activation_authorized),
  release_authorized boolean NOT NULL DEFAULT false CHECK(NOT release_authorized),
  FOREIGN KEY(checkpoint_key,observation_sha) REFERENCES powerhub_private.cba_external_schedule_continuation_observation_v2(checkpoint_key,observation_sha)
);
CREATE TABLE powerhub_private.cba_external_schedule_continuation_audit_v2 (
  checkpoint_key text NOT NULL REFERENCES powerhub_private.cba_external_schedule_checkpoint_v1(checkpoint_key),
  event_kind text NOT NULL CHECK(event_kind IN ('observation_recorded','observation_conflict','plan_recorded','plan_conflict')),
  evidence_sha text NOT NULL CHECK(evidence_sha ~ '^[a-f0-9]{64}$'),
  PRIMARY KEY(checkpoint_key,event_kind,evidence_sha)
);
ALTER TABLE powerhub_private.cba_external_schedule_continuation_observation_v2 ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER cba_continuation_observation_immutable_v2 BEFORE UPDATE OR DELETE ON powerhub_private.cba_external_schedule_continuation_observation_v2
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_continuation_observation_no_truncate_v2 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_continuation_observation_v2
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
ALTER TABLE powerhub_private.cba_external_schedule_continuation_plan_v2 ENABLE ROW LEVEL SECURITY;
ALTER TABLE powerhub_private.cba_external_schedule_continuation_audit_v2 ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER cba_continuation_plan_immutable_v2 BEFORE UPDATE OR DELETE ON powerhub_private.cba_external_schedule_continuation_plan_v2
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_continuation_plan_no_truncate_v2 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_continuation_plan_v2
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_continuation_audit_immutable_v2 BEFORE UPDATE OR DELETE ON powerhub_private.cba_external_schedule_continuation_audit_v2
FOR EACH ROW EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();
CREATE TRIGGER cba_continuation_audit_no_truncate_v2 BEFORE TRUNCATE ON powerhub_private.cba_external_schedule_continuation_audit_v2
FOR EACH STATEMENT EXECUTE FUNCTION powerhub_private.cba_external_schedule_immutable_v1();

-- Independently committed local synthetic observation of bounded aggregate counts.
-- A content hash can repeat; only the post-terminal observation identity is new.
CREATE FUNCTION powerhub_private.cba_external_schedule_observe_continuation_v2(
  p_key text,p_binding text,p_epoch integer,p_source text,p_family text,p_occurrence text,p_phase text,
  p_revision integer,p_predecessor_receipt text,p_observation text,p_content text,p_count integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $observe$
DECLARE c powerhub_private.cba_external_schedule_checkpoint_v1%ROWTYPE;
        r powerhub_private.cba_external_schedule_receipt_v1%ROWTYPE;
        o powerhub_private.cba_external_schedule_continuation_observation_v2%ROWTYPE;
        receipt_origin_xact xid8; receipt_fingerprint text; attempted_sha text; disposition text; conflict_exists boolean;
BEGIN
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
  -- Serialize with v1 reservation/finish/uncertainty and audit conflict writers.
  SELECT * INTO c FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE checkpoint_key=p_key FOR UPDATE;
  IF NOT FOUND OR p_revision IS DISTINCT FROM 2 OR c.revision IS DISTINCT FROM p_revision
    OR (c.binding_sha,c.schema_epoch,c.source_revision,c.family,c.occurrence_sha,c.phase)
      IS DISTINCT FROM(p_binding,p_epoch,p_source,p_family,p_occurrence,p_phase)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_SCOPE_UNVERIFIED' USING ERRCODE='22023'; END IF;
  SELECT * INTO r FROM powerhub_private.cba_external_schedule_receipt_v1 WHERE checkpoint_key=p_key;
  IF NOT FOUND OR r.receipt_sha IS DISTINCT FROM p_predecessor_receipt
    OR c.state<>'deferred' OR r.terminal_state<>'deferred'
    OR r.known_deferred IS NULL OR r.known_deferred<=0 OR r.possible_backlog IS DISTINCT FROM false
    OR r.unresolved_reason IS NOT NULL OR NOT r.synthetic_only
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED' USING ERRCODE='22023'; END IF;
  -- Existing v1 conflicts deny even an exact planning replay after new dispute.
  IF EXISTS(SELECT FROM powerhub_private.cba_external_schedule_audit_v1
    WHERE checkpoint_key=p_key AND event_kind IN ('source_revision_conflict','reservation_conflict','receipt_conflict','reconciliation_conflict'))
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_PREDECESSOR_DISPUTED' USING ERRCODE='22023'; END IF;
  SELECT originating_xact INTO receipt_origin_xact FROM powerhub_private.cba_external_schedule_continuation_receipt_origin_v2 WHERE checkpoint_key=p_key;
  IF NOT FOUND OR receipt_origin_xact=pg_current_xact_id()
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_RECEIPT_PRIOR_COMMIT_UNVERIFIED' USING ERRCODE='22023'; END IF;
  receipt_fingerprint:=encode(sha256(convert_to(jsonb_build_array('predecessor-receipt-v2',
    r.checkpoint_key,r.receipt_sha,r.terminal_state,r.handoff_sha,r.effect_receipt_sha,r.observed_calls,
    r.known_deferred,r.possible_backlog,r.unresolved_reason,r.synthetic_only,r.authoritative_effect_verified)::text,'UTF8')),'hex');
  IF NOT coalesce(p_observation ~ '^[a-f0-9]{64}$' AND p_content ~ '^[a-f0-9]{64}$'
    AND p_observation<>c.reservation_sha AND p_observation<>c.plan_sha AND p_observation<>r.receipt_sha
    AND p_count BETWEEN 0 AND 200,false)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED' USING ERRCODE='22023'; END IF;
  attempted_sha:=encode(sha256(convert_to(jsonb_build_array('continuation-observation-v2',
    p_key,p_binding,p_epoch,p_source,p_family,p_occurrence,p_phase,p_revision,p_predecessor_receipt,
    receipt_fingerprint,p_observation,p_content,p_count)::text,'UTF8')),'hex');
  SELECT * INTO o FROM powerhub_private.cba_external_schedule_continuation_observation_v2 WHERE checkpoint_key=p_key;
  IF NOT FOUND THEN
    IF EXISTS(SELECT FROM powerhub_private.cba_external_schedule_continuation_observation_v2 WHERE observation_sha=p_observation)
    THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_OBSERVATION_REUSED' USING ERRCODE='22023'; END IF;
    INSERT INTO powerhub_private.cba_external_schedule_continuation_observation_v2(
      checkpoint_key,observation_sha,predecessor_receipt_sha,predecessor_receipt_fingerprint,predecessor_revision,discovery_content_sha,observed_count,receipt_originating_xact,originating_xact)
      VALUES(p_key,p_observation,p_predecessor_receipt,receipt_fingerprint,p_revision,p_content,p_count,receipt_origin_xact,pg_current_xact_id());
    INSERT INTO powerhub_private.cba_external_schedule_continuation_audit_v2 VALUES(p_key,'observation_recorded',attempted_sha);
    disposition:='observation_recorded';
  ELSIF (o.observation_sha,o.predecessor_receipt_sha,o.predecessor_receipt_fingerprint,o.predecessor_revision,o.discovery_content_sha,o.observed_count,o.receipt_originating_xact)
     IS NOT DISTINCT FROM(p_observation,p_predecessor_receipt,receipt_fingerprint,p_revision,p_content,p_count,receipt_origin_xact) THEN
    disposition:='exact_replay';
  ELSE
    INSERT INTO powerhub_private.cba_external_schedule_continuation_audit_v2 VALUES(p_key,'observation_conflict',attempted_sha) ON CONFLICT DO NOTHING;
    disposition:='reconciliation_required';
  END IF;
  conflict_exists:=EXISTS(SELECT FROM powerhub_private.cba_external_schedule_continuation_audit_v2 WHERE checkpoint_key=p_key AND event_kind IN ('observation_conflict','plan_conflict'));
  IF conflict_exists THEN disposition:='reconciliation_required'; END IF;
  RETURN jsonb_build_object('disposition',disposition,'reconciliationRequired',conflict_exists,
    'planningOnly',true,'freshSyntheticObservationVerified',NOT conflict_exists,'authoritativeDiscoveryVerified',false,
    'authoritativeEffectVerified',false,'continuationAuthorized',false,'executionAuthorized',false,'activationAuthorized',false,'releaseAuthorized',false);
END
$observe$;

CREATE FUNCTION powerhub_private.cba_external_schedule_plan_continuation_v2(
  p_key text,p_binding text,p_epoch integer,p_source text,p_family text,p_occurrence text,p_phase text,
  p_revision integer,p_predecessor_receipt text,p_request text,p_observation text,
  p_budget integer,p_planned integer,p_tenants integer,p_reserved integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $plan$
DECLARE c powerhub_private.cba_external_schedule_checkpoint_v1%ROWTYPE;
        r powerhub_private.cba_external_schedule_receipt_v1%ROWTYPE;
        q powerhub_private.cba_external_schedule_continuation_plan_v2%ROWTYPE;
        o powerhub_private.cba_external_schedule_continuation_observation_v2%ROWTYPE;
        receipt_origin_xact xid8; receipt_fingerprint text; attempted_sha text; disposition text;
        conflict_exists boolean;
BEGIN
  PERFORM powerhub_private.cba_external_schedule_local_guard_v1();
  -- Serialize with v1 reservation/finish/uncertainty and audit conflict writers.
  SELECT * INTO c FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE checkpoint_key=p_key FOR UPDATE;
  IF NOT FOUND OR p_revision IS DISTINCT FROM 2 OR c.revision IS DISTINCT FROM p_revision
    OR (c.binding_sha,c.schema_epoch,c.source_revision,c.family,c.occurrence_sha,c.phase)
      IS DISTINCT FROM(p_binding,p_epoch,p_source,p_family,p_occurrence,p_phase)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_SCOPE_UNVERIFIED' USING ERRCODE='22023'; END IF;
  SELECT * INTO r FROM powerhub_private.cba_external_schedule_receipt_v1 WHERE checkpoint_key=p_key;
  IF NOT FOUND OR r.receipt_sha IS DISTINCT FROM p_predecessor_receipt
    OR c.state<>'deferred' OR r.terminal_state<>'deferred'
    OR r.known_deferred IS NULL OR r.known_deferred<=0 OR r.possible_backlog IS DISTINCT FROM false
    OR r.unresolved_reason IS NOT NULL OR NOT r.synthetic_only
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED' USING ERRCODE='22023'; END IF;
  -- Existing v1 conflicts deny even an exact planning replay after new dispute.
  IF EXISTS(SELECT FROM powerhub_private.cba_external_schedule_audit_v1
    WHERE checkpoint_key=p_key AND event_kind IN ('source_revision_conflict','reservation_conflict','receipt_conflict','reconciliation_conflict'))
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_PREDECESSOR_DISPUTED' USING ERRCODE='22023'; END IF;
  SELECT originating_xact INTO receipt_origin_xact FROM powerhub_private.cba_external_schedule_continuation_receipt_origin_v2 WHERE checkpoint_key=p_key;
  IF NOT FOUND OR receipt_origin_xact=pg_current_xact_id()
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_RECEIPT_PRIOR_COMMIT_UNVERIFIED' USING ERRCODE='22023'; END IF;
  receipt_fingerprint:=encode(sha256(convert_to(jsonb_build_array('predecessor-receipt-v2',
    r.checkpoint_key,r.receipt_sha,r.terminal_state,r.handoff_sha,r.effect_receipt_sha,r.observed_calls,
    r.known_deferred,r.possible_backlog,r.unresolved_reason,r.synthetic_only,r.authoritative_effect_verified)::text,'UTF8')),'hex');
  SELECT * INTO o FROM powerhub_private.cba_external_schedule_continuation_observation_v2 WHERE checkpoint_key=p_key;
  IF NOT FOUND OR o.observation_sha IS DISTINCT FROM p_observation
    OR o.predecessor_receipt_sha IS DISTINCT FROM p_predecessor_receipt OR o.predecessor_revision IS DISTINCT FROM p_revision
    OR o.predecessor_receipt_fingerprint IS DISTINCT FROM receipt_fingerprint
    OR NOT o.synthetic_only
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED' USING ERRCODE='22023'; END IF;
  IF o.receipt_originating_xact IS DISTINCT FROM receipt_origin_xact OR o.originating_xact=pg_current_xact_id()
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_OBSERVATION_PRIOR_COMMIT_UNVERIFIED' USING ERRCODE='22023'; END IF;
  IF EXISTS(SELECT FROM powerhub_private.cba_external_schedule_continuation_audit_v2 WHERE checkpoint_key=p_key AND event_kind='observation_conflict')
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_OBSERVATION_DISPUTED' USING ERRCODE='22023'; END IF;
  IF NOT coalesce(p_request ~ '^[a-f0-9]{64}$' AND p_request<>p_observation AND p_request<>c.reservation_sha,false)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED' USING ERRCODE='22023'; END IF;
  IF NOT coalesce(p_budget BETWEEN 3 AND 40 AND p_planned BETWEEN 0 AND least(4,o.observed_count)
    AND p_tenants BETWEEN 0 AND p_planned
    AND ((p_planned=0 AND p_tenants=0) OR (p_planned>0 AND p_tenants>0))
    AND p_reserved=3+8*p_planned::bigint+2*p_tenants::bigint AND p_reserved<=p_budget,false)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_BUDGET_UNVERIFIED' USING ERRCODE='22023'; END IF;
  attempted_sha:=encode(sha256(convert_to(jsonb_build_array('continuation-plan-attempt-v2',
    p_key,p_binding,p_epoch,p_source,p_family,p_occurrence,p_phase,p_revision,p_predecessor_receipt,
    receipt_fingerprint,p_request,p_observation,p_budget,p_planned,p_tenants,p_reserved)::text,'UTF8')),'hex');
  SELECT * INTO q FROM powerhub_private.cba_external_schedule_continuation_plan_v2 WHERE checkpoint_key=p_key;
  IF NOT FOUND THEN
    -- Cross-predecessor reuse is not a new isolated planning identity.
    IF EXISTS(SELECT FROM powerhub_private.cba_external_schedule_continuation_plan_v2
      WHERE request_sha=p_request OR observation_sha=p_observation)
    THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_PLAN_IDENTITY_REUSED' USING ERRCODE='22023'; END IF;
    INSERT INTO powerhub_private.cba_external_schedule_continuation_plan_v2(
      checkpoint_key,request_sha,predecessor_receipt_sha,predecessor_revision,observation_sha,predecessor_receipt_fingerprint,budget,planned,tenant_count,reserved_calls)
      VALUES(p_key,p_request,p_predecessor_receipt,p_revision,p_observation,receipt_fingerprint,p_budget,p_planned,p_tenants,p_reserved);
    INSERT INTO powerhub_private.cba_external_schedule_continuation_audit_v2 VALUES(p_key,'plan_recorded',attempted_sha);
    disposition:='plan_recorded';
  ELSIF (q.request_sha,q.predecessor_receipt_sha,q.predecessor_revision,q.observation_sha,q.predecessor_receipt_fingerprint,q.budget,q.planned,q.tenant_count,q.reserved_calls)
    IS NOT DISTINCT FROM(p_request,p_predecessor_receipt,p_revision,p_observation,receipt_fingerprint,p_budget,p_planned,p_tenants,p_reserved) THEN
    disposition:='exact_replay';
  ELSE
    INSERT INTO powerhub_private.cba_external_schedule_continuation_audit_v2 VALUES(p_key,'plan_conflict',attempted_sha) ON CONFLICT DO NOTHING;
    disposition:='reconciliation_required';
  END IF;
  conflict_exists:=EXISTS(SELECT FROM powerhub_private.cba_external_schedule_continuation_audit_v2 WHERE checkpoint_key=p_key AND event_kind='plan_conflict');
  IF conflict_exists THEN disposition:='reconciliation_required'; END IF;
  RETURN jsonb_build_object('checkpointKey',p_key,'predecessorRevision',c.revision,'predecessorState',c.state,
    'disposition',disposition,'reconciliationRequired',conflict_exists,'isolationOnly',true,
    'planningOnly',true,'freshSyntheticObservationVerified',true,'authoritativeDiscoveryVerified',false,'authoritativeEffectVerified',false,'continuationAuthorized',false,
    'executionAuthorized',false,'activationAuthorized',false,'releaseAuthorized',false);
END
$plan$;

REVOKE ALL ON TABLE powerhub_private.cba_external_schedule_continuation_receipt_origin_v2,powerhub_private.cba_external_schedule_continuation_observation_v2,powerhub_private.cba_external_schedule_continuation_plan_v2,powerhub_private.cba_external_schedule_continuation_audit_v2 FROM PUBLIC;
REVOKE ALL ON FUNCTION powerhub_private.cba_external_schedule_plan_continuation_v2(text,text,integer,text,text,text,text,integer,text,text,text,integer,integer,integer,integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION powerhub_private.cba_external_schedule_observe_continuation_v2(text,text,integer,text,text,text,text,integer,text,text,text,integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION powerhub_private.cba_external_schedule_capture_receipt_origin_v2() FROM PUBLIC;
DO $acl$
BEGIN
  -- No grants to any role; fail closed on inherited/default ACL drift.
  IF EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
    WHERE n.nspname='powerhub_private' AND c.relkind='r' AND a.grantee<>c.relowner)
    OR EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
    WHERE n.nspname='powerhub_private' AND a.grantee<>p.proowner)
  THEN RAISE EXCEPTION 'CBA_EXTERNAL_CONTINUATION_ACL_UNVERIFIED'; END IF;
END
$acl$;
COMMIT;
