-- Disposable fixture only. No public tables, scheduled jobs or transport code.
DO $$
BEGIN
  IF current_database() <> 'ph_whatsapp_custody_fixture'
     OR inet_server_addr() IS NULL
     OR inet_server_addr() <> inet '127.0.0.1' THEN
    RAISE EXCEPTION 'not disposable custody fixture';
  END IF;
END $$;
CREATE SCHEMA wa_fixture;
CREATE TABLE wa_fixture.attempt (
  tenant_id bigint NOT NULL,
  site_id bigint NOT NULL,
  operation_id uuid NOT NULL,
  sender_id bigint NOT NULL,
  provider_id text,
  state text NOT NULL CHECK (state IN ('started','needs_reconciliation','provider_received')),
  CHECK ((state = 'provider_received') = (provider_id IS NOT NULL)),
  PRIMARY KEY (tenant_id, site_id, operation_id),
  UNIQUE (tenant_id, provider_id)
);
CREATE TABLE wa_fixture.status_evidence (
  tenant_id bigint NOT NULL,
  sender_id bigint NOT NULL,
  provider_id text NOT NULL,
  status text NOT NULL CHECK (status IN ('sent','failed','delivered','read')),
  PRIMARY KEY (tenant_id, sender_id, provider_id, status)
);

-- Separate key from the transport attempt UUID: sender or operation rotation
-- cannot re-submit the same scoped invoice-issued notification.
CREATE TABLE wa_fixture.invoice_attempt (
  tenant_id bigint NOT NULL,
  site_id bigint NOT NULL,
  operation_id uuid NOT NULL,
  sender_id bigint NOT NULL,
  invoice_id bigint NOT NULL,
  purpose text NOT NULL CHECK (purpose='invoice_issued'),
  provider_id text,
  state text NOT NULL CHECK (state IN ('started','provider_received','provider_held','needs_reconciliation')),
  CHECK ((state IN ('provider_received','provider_held'))=(provider_id IS NOT NULL)),
  PRIMARY KEY (tenant_id,site_id,operation_id),
  UNIQUE (tenant_id,site_id,invoice_id,purpose),
  UNIQUE (tenant_id,provider_id)
);

-- Candidate persistence contract, kept entirely in the isolated fixture.
-- A held reply reserves custody just like an accepted reply, without claiming
-- delivery. A duplicate exact observation is idempotent; a changed receipt is
-- never allowed to replace the first, even after a restart.
CREATE FUNCTION wa_fixture.record_invoice_observation(
  p_tenant bigint, p_site bigint, p_operation uuid, p_sender bigint, p_invoice bigint,
  p_purpose text, p_state text, p_provider text
) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog AS $$
DECLARE observed boolean;
BEGIN
  IF current_database() <> 'ph_whatsapp_custody_fixture'
     OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1' THEN
    RAISE EXCEPTION 'not disposable custody fixture';
  END IF;
  IF p_state IS NULL OR p_state NOT IN ('provider_received','provider_held','needs_reconciliation')
     OR p_purpose IS DISTINCT FROM 'invoice_issued'
     OR ((p_state IN ('provider_received','provider_held')) IS DISTINCT FROM (p_provider IS NOT NULL))
     OR (p_provider IS NOT NULL AND (length(p_provider)>512 OR p_provider !~ '^wamid\.[A-Za-z0-9_+/=-]+$')) THEN
    RETURN false;
  END IF;
  UPDATE wa_fixture.invoice_attempt
  SET state=p_state,provider_id=p_provider
  WHERE (tenant_id,site_id,operation_id,sender_id,invoice_id,purpose)=
        (p_tenant,p_site,p_operation,p_sender,p_invoice,p_purpose)
    AND state='started'
  RETURNING true INTO observed;
  IF observed IS TRUE THEN RETURN true; END IF;
  RETURN EXISTS (
    SELECT 1 FROM wa_fixture.invoice_attempt
    WHERE (tenant_id,site_id,operation_id,sender_id,invoice_id,purpose)=
          (p_tenant,p_site,p_operation,p_sender,p_invoice,p_purpose)
      AND state=p_state AND provider_id IS NOT DISTINCT FROM p_provider
  );
EXCEPTION WHEN unique_violation THEN
  RETURN false;
END;
$$;
