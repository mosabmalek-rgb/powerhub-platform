-- Invoked only after committed preparation and exact owner approval of the
-- finance lane, on the disposable peer. No payment or provider flow.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres'
 OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants)
 OR cba_combined_admission_probe.admits('finance') IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_FINANCE_APPROVAL_SAMPLE_PEER_REQUIRED'; END IF;
END $guard$;
INSERT INTO public.feature_catalog(feature_key,name,description,category,feature_type,limit_type,enforcement_mode,is_active,sort_order)
 SELECT f.feature_key,f.name,f.description,f.category,f.feature_type,f.limit_type,f.enforcement_mode,f.is_active,f.sort_order
 FROM jsonb_to_recordset((:'cba_reference_seed_json'::jsonb)->'features')
 AS f(feature_key text,name text,description text,category text,feature_type text,
      limit_type text,enforcement_mode text,is_active boolean,sort_order integer);
INSERT INTO public.platform_settings(setting_key,is_enabled,value,message)
 SELECT x.setting_key,x.is_enabled,x.value,x.message
 FROM jsonb_to_record((:'cba_reference_seed_json'::jsonb)->'catalog')
 AS x(setting_key text,is_enabled boolean,value jsonb,message text);

DO $sample$
DECLARE package text; company bigint; site bigint; subscriber bigint; receipt bigint;
BEGIN
 SELECT p->>'code' INTO STRICT package FROM public.platform_settings s
 CROSS JOIN LATERAL jsonb_array_elements(s.value->'packages') p
 WHERE s.setting_key='subscription_package_catalog' AND s.is_enabled
 AND coalesce((p->>'active')::boolean,true) AND public.powerhub_catalog_package(p->>'code') IS NOT NULL
 ORDER BY 1 LIMIT 1;
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('Synthetic finance activation','cba-finance-activation-peer','active',package) RETURNING id INTO company;
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(company,'Synthetic finance site','CBA-FINANCE-EPOCH','active') RETURNING id INTO site;
 INSERT INTO public.subscribers(tenant_id,site_id,full_name,subscriber_no,phone,service_status)
 VALUES(company,site,'Synthetic subscriber','CBA-FIN-SUB','0000000000','active') RETURNING id INTO subscriber;
 INSERT INTO public.subscriber_balance_ledger(tenant_id,site_id,subscriber_id,balance_type,entry_type,direction,amount,idempotency_key)
 VALUES(company,site,subscriber,'security_deposit','receipt','credit',40,'cba-finance-activation-receipt') RETURNING id INTO receipt;
 INSERT INTO public.subscriber_balance_ledger(tenant_id,site_id,subscriber_id,balance_type,entry_type,direction,amount,idempotency_key,source_ledger_id)
 VALUES(company,site,subscriber,'security_deposit','refund','debit',12.50,'cba-finance-activation-refund',receipt);
END $sample$;
COMMIT;
