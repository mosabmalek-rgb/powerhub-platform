-- Opening deposits imported with a new subscriber are statistical observations only.
-- Never create a payment, movement, receipt lot or GL entry from this RPC.
CREATE TABLE public.subscriber_opening_deposit_import_stats (
  tenant_id bigint NOT NULL REFERENCES public.tenants(id),
  site_id bigint NOT NULL REFERENCES public.sites(id),
  subscriber_id bigint PRIMARY KEY REFERENCES public.subscribers(id),
  prepared_by_user_id bigint NOT NULL REFERENCES public.users(id),
  client_operation_id text NOT NULL,
  source_row integer NOT NULL CHECK (source_row >= 2),
  amount numeric(11,2) NOT NULL CHECK (amount > 0 AND amount <= 100000000),
  prepared_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (prepared_by_user_id, client_operation_id, source_row)
);
COMMENT ON TABLE public.subscriber_opening_deposit_import_stats IS
  'Statistical import only; no cash movement, ledger entry or available deposit balance.';
ALTER TABLE public.subscriber_opening_deposit_import_stats ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.subscriber_opening_deposit_import_stats FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.powerhub_bulk_subscribers_opening_deposit_stats(
  p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_rows jsonb,
  p_update_existing boolean, p_quota_limit integer,
  p_client_operation_id text, p_request_fingerprint text
)
RETURNS TABLE(created jsonb, updated jsonb, failed jsonb, replayed boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $function$
DECLARE
  result record;
  item jsonb;
  item_amount text;
  subscriber_key bigint;
  source_line integer;
  marked_created jsonb := '[]'::jsonb;
  inserted_rows integer;
BEGIN
  IF p_update_existing IS DISTINCT FROM false
    OR jsonb_typeof(p_rows) IS DISTINCT FROM 'array'
    OR jsonb_array_length(p_rows) NOT BETWEEN 1 AND 300
  THEN RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_INVALID'; END IF;
  IF (
    SELECT count(DISTINCT row_data->>'sourceRow')
    FROM jsonb_array_elements(p_rows) AS rows(row_data)
  ) <> jsonb_array_length(p_rows) THEN
    RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_INVALID';
  END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    IF item ? 'openingDepositAmount' THEN
      item_amount := item->>'openingDepositAmount';
      IF jsonb_typeof(item->'openingDepositAmount') IS DISTINCT FROM 'string'
        OR item_amount !~ '^[0-9]{1,9}\.[0-9]{2}$'
      THEN RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_INVALID'; END IF;
      IF item_amount::numeric <= 0 OR item_amount::numeric > 100000000 THEN
        RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_INVALID';
      END IF;
    END IF;
  END LOOP;

  -- The existing operation lock, scope, quota, and exact replay remain the
  -- authority for creation; statistical capture is committed in the same transaction.
  SELECT * INTO STRICT result FROM public.powerhub_bulk_upsert_subscribers(
    p_tenant_id, p_site_id, p_user_id, p_rows, false, p_quota_limit,
    p_client_operation_id, p_request_fingerprint
  );
  IF jsonb_typeof(result.created) IS DISTINCT FROM 'array'
     OR result.updated IS DISTINCT FROM '[]'::jsonb
     OR jsonb_typeof(result.failed) IS DISTINCT FROM 'array'
     OR result.replayed IS NULL
  THEN RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_UNCONFIRMED'; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(result.created) LOOP
    source_line := (item->>'sourceRow')::integer;
    subscriber_key := (item->>'id')::bigint;
    SELECT row_data->>'openingDepositAmount' INTO STRICT item_amount
      FROM jsonb_array_elements(p_rows) AS rows(row_data)
      WHERE row_data->>'sourceRow' = source_line::text;
    IF item_amount IS NOT NULL THEN
      IF NOT result.replayed THEN
        INSERT INTO public.subscriber_opening_deposit_import_stats (
          tenant_id, site_id, subscriber_id, prepared_by_user_id,
          client_operation_id, source_row, amount
        )
        SELECT p_tenant_id, p_site_id, s.id, p_user_id,
          trim(p_client_operation_id), source_line, item_amount::numeric
        FROM public.subscribers s
        WHERE s.id = subscriber_key AND s.tenant_id = p_tenant_id AND s.site_id = p_site_id;
        GET DIAGNOSTICS inserted_rows = ROW_COUNT;
        IF inserted_rows <> 1 THEN RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_UNCONFIRMED'; END IF;
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM public.subscriber_opening_deposit_import_stats observation
        WHERE observation.subscriber_id = subscriber_key AND observation.tenant_id = p_tenant_id
          AND observation.site_id = p_site_id AND observation.prepared_by_user_id = p_user_id
          AND observation.client_operation_id = trim(p_client_operation_id)
          AND observation.source_row = source_line AND observation.amount = item_amount::numeric
      ) THEN RAISE EXCEPTION 'OPENING_DEPOSIT_IMPORT_UNCONFIRMED'; END IF;
      item := item || jsonb_build_object('openingDepositReportedAmount', item_amount);
    END IF;
    marked_created := marked_created || jsonb_build_array(item);
  END LOOP;
  RETURN QUERY SELECT marked_created, result.updated, result.failed, result.replayed;
END;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_bulk_subscribers_opening_deposit_stats(
  bigint,bigint,bigint,jsonb,boolean,integer,text,text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_bulk_subscribers_opening_deposit_stats(
  bigint,bigint,bigint,jsonb,boolean,integer,text,text
) TO service_role;
