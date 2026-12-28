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
  state text NOT NULL CHECK (state IN ('started','provider_received')),
  CHECK ((state='provider_received')=(provider_id IS NOT NULL)),
  PRIMARY KEY (tenant_id,site_id,operation_id),
  UNIQUE (tenant_id,site_id,invoice_id,purpose),
  UNIQUE (tenant_id,provider_id)
);
