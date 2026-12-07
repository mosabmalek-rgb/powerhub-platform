-- Disposable A1 candidate; must run in the enclosing combined bulk transaction.
-- Lifecycle body derived from repository migration 20261007143000; not a
-- fresh hosted definition capture or release migration. All changes roll back.
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable multi-writer quota candidate only'; END IF;
END $guard$;
ALTER TABLE public.subscribers ADD COLUMN archived_by_user_id bigint,
 ADD COLUMN purge_after_at timestamptz, ADD COLUMN purge_started_at timestamptz;

create or replace function public.powerhub_change_subscriber_lifecycle(
  p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_subscriber_id bigint,p_action text,p_client_operation_id uuid
) returns table(subscriber_id bigint,action text,service_status text,archived_at timestamptz,purge_after_at timestamptz,replayed boolean)
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_s public.subscribers%rowtype; v_response jsonb; v_limit integer; v_count integer; v_now timestamptz:=now(); v_before_status text; v_before_archived timestamptz; v_contract record;
begin
 if p_action not in ('suspend','activate','archive','restore') then raise exception 'INVALID_SUBSCRIBER_LIFECYCLE_ACTION'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
 perform pg_advisory_xact_lock(p_tenant_id);
 if p_client_operation_id is not null then
   perform pg_advisory_xact_lock(hashtext('subscriber-lifecycle:'||p_user_id||':'||p_client_operation_id));
   select response into v_response from public.offline_sync_operations where user_id=p_user_id and client_operation_id=p_client_operation_id::text limit 1;
   if found then
     if not exists(select 1 from public.offline_sync_operations where user_id=p_user_id and client_operation_id=p_client_operation_id::text and tenant_id=p_tenant_id and site_id=p_site_id and operation_type='subscriber_lifecycle' and entity_id=p_subscriber_id) then raise exception 'SUBSCRIBER_OPERATION_SCOPE_CONFLICT'; end if;
     if v_response->>'action' is distinct from p_action then raise exception 'SUBSCRIBER_OPERATION_SCOPE_CONFLICT'; end if;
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
   select * into strict v_contract from public.pr359_subscriber_quota_contract_candidate(p_tenant_id);
   if not coalesce(v_contract.eligible,false) or not coalesce(v_contract.enabled,false) then raise exception 'SUBSCRIBER_FEATURE_DISABLED'; end if;
   v_count:=v_contract.active_count;
   v_limit:=v_contract.effective_limit;
   if v_limit is not null and v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;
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

REVOKE ALL ON FUNCTION public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid) TO service_role;

-- The plain and numbered writers already take the verified early tenant
-- publication lock and their existing tenant quota lock. Keep both; replace
-- only the fresh-operation capacity calculation, after the replay branch.
DO $patch$ DECLARE sig regprocedure; d text; old text; replacement text; BEGIN
 FOREACH sig IN ARRAY ARRAY[
 'public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)'::regprocedure,
 'public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)'::regprocedure
 ] LOOP
  d:=pg_get_functiondef(sig);
  old:='  v_effective_limit integer;';
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'writer quota declaration anchor drift'; END IF;
  d:=replace(d,old,old||E'\n  v_quota_contract record;');
  old:=$body$  v_effective_limit := public.powerhub_effective_tenant_quota(p_tenant_id, 'subscribers');$body$;
  replacement:=$body$  select * into strict v_quota_contract from public.pr359_subscriber_quota_contract_candidate(p_tenant_id);
  if not coalesce(v_quota_contract.eligible,false) or not coalesce(v_quota_contract.enabled,false) then
    raise exception 'SUBSCRIBER_FEATURE_DISABLED' using errcode='P0001';
  end if;
  v_current_count := v_quota_contract.active_count;
  v_effective_limit := v_quota_contract.effective_limit;$body$;
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'writer quota resolver anchor drift'; END IF;
  EXECUTE replace(d,old,replacement);
 END LOOP;
 -- Opening and deposit compositions delegate to the existing leaf writers.
 d:=pg_get_functiondef('public.powerhub_create_subscriber_with_opening_reading(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean)'::regprocedure);
 old:='from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, ''subscriber_management'')';
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'opening quota resolver anchor drift'; END IF;
 EXECUTE replace(d,old,'from public.pr359_subscriber_quota_contract_candidate(p_tenant_id)');
 -- Bulk already uses the selected quota/archived-identity candidate here.
 -- Give it the same early tenant publication and quota locks before its
 -- operation lock. This does not prove full global ordering.
 d:=pg_get_functiondef('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure);
 old:=$body$  perform pg_advisory_xact_lock(hashtextextended('subscriber-bulk-operation:'$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'bulk quota lock anchor drift'; END IF;
 EXECUTE replace(d,old,$body$  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
  perform pg_advisory_xact_lock(p_tenant_id);
$body$||old);
END $patch$;

DO $verify$ DECLARE
 n integer; sid bigint; fresh_id bigint; r record; g record; c record; op uuid;
 deposit_account bigint; payment_count bigint; tx_count bigint; deposit_sub bigint; deposit_payment bigint;
 dev uuid:='35900000-0000-4000-8000-000000000151';
 BEGIN
 SELECT s.id INTO STRICT sid FROM public.subscribers s WHERE s.tenant_id=10 AND s.site_id=100 AND s.full_name='PR359 combined archived identity' AND s.archived_at IS NOT NULL;
 SELECT s.id INTO STRICT fresh_id FROM public.subscribers s WHERE s.tenant_id=10 AND s.site_id=100 AND s.full_name='PR359 combined fresh' AND s.archived_at IS NULL;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 n:=c.active_count;
 IF NOT EXISTS(SELECT 1 FROM public.pr359_subscriber_quota_summary_candidate(10) q
 WHERE q.current_count=n AND q.quota_limit=n AND q.remaining=0 AND q.can_create=false AND q.eligible AND q.enabled)
 THEN RAISE EXCEPTION 'shared summary disagrees at inherited capacity'; END IF;
 SELECT t.account_id INTO STRICT deposit_account FROM public.account_transactions t
 JOIN public.offline_sync_operations o ON t.related_payment_id=(o.response->>'securityDepositPaymentId')::bigint
 WHERE o.tenant_id=10 AND o.site_id=100 AND o.user_id=1 AND o.client_operation_id='35900000-0000-4000-8000-000000000074' AND t.tenant_id=10;
 SELECT count(*) INTO payment_count FROM public.payments WHERE tenant_id=10;
 SELECT count(*) INTO tx_count FROM public.account_transactions WHERE tenant_id=10;
 IF c.effective_limit IS DISTINCT FROM n THEN RAISE EXCEPTION 'combined writer quota precondition'; END IF;
 SELECT * INTO STRICT g FROM public.powerhub_reserve_offline_number_grant(10,100,1,dev,'35900000-0000-4000-8000-000000000152','subscriber','global',1,120);
 -- All fresh writers must reject the same exhausted inherited limit,
 -- despite the deliberately divergent legacy feature default.
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 A1 plain','0590000353',NULL,NULL,'residential','35900000-0000-4000-8000-000000000153',999999);
  RAISE EXCEPTION 'plain quota overrun';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 A1 opening','0590000354',NULL,NULL,'residential','35900000-0000-4000-8000-000000000154',999999,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
  RAISE EXCEPTION 'opening quota overrun';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,dev,g.grant_id,g.reserved_values[1],'PR359 A1 offline','0590000355',NULL,NULL,'residential','35900000-0000-4000-8000-000000000155');
  RAISE EXCEPTION 'offline quota overrun';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'restore','35900000-0000-4000-8000-000000000156');
  RAISE EXCEPTION 'restore quota overrun';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 A1 deposit','0590000356',NULL,NULL,'residential','35900000-0000-4000-8000-000000000159',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,2,deposit_account,'cash','PR359-A1-DEPOSIT',NULL,'35900000-0000-4000-8000-000000000160');
  RAISE EXCEPTION 'compound quota overrun';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.payments WHERE tenant_id=10)<>payment_count OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10)<>tx_count
 THEN RAISE EXCEPTION 'quota rejection changed financial state'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims x WHERE x.grant_id=g.grant_id)
 OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=10 AND s.archived_at IS NULL)<>n
 THEN RAISE EXCEPTION 'rejected writers changed capacity or claim'; END IF;

 -- Real archive and restore, using manual capacity rather than catalog.
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,fresh_id,'archive','35900000-0000-4000-8000-000000000157');
 IF r.replayed OR r.archived_at IS NULL THEN RAISE EXCEPTION 'archive did not release capacity'; END IF;
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(10,'subscriber_management','inherit','manual',n);
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM n-1 OR c.effective_limit IS DISTINCT FROM n THEN RAISE EXCEPTION 'archive capacity mismatch'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.pr359_subscriber_quota_summary_candidate(10) q
 WHERE q.current_count=n-1 AND q.quota_limit=n AND q.remaining=1 AND q.can_create=true AND q.limit_source='manual')
 THEN RAISE EXCEPTION 'shared summary disagrees after archive'; END IF;
 op:='35900000-0000-4000-8000-000000000156';
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'restore',op);
 IF r.replayed OR r.archived_at IS NOT NULL OR r.service_status IS DISTINCT FROM 'active' THEN RAISE EXCEPTION 'restore result mismatch'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'restore',op);
 IF NOT r.replayed OR r.archived_at IS NOT NULL THEN RAISE EXCEPTION 'restore replay at capacity failed'; END IF;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM n THEN RAISE EXCEPTION 'restore consumed incorrect capacity'; END IF;

 -- Unlimited is not eligibility: all new operations must remain disabled.
 UPDATE public.tenant_feature_controls SET status='disabled',limit_mode='unlimited',manual_limit=NULL WHERE tenant_id=10 AND feature_key='subscriber_management';
 IF NOT EXISTS(SELECT 1 FROM public.pr359_subscriber_quota_summary_candidate(10) q
 WHERE q.quota_limit IS NULL AND q.remaining IS NULL AND q.can_create=false AND q.enabled=false)
 THEN RAISE EXCEPTION 'shared summary confused unlimited and eligibility'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 A1 plain','0590000353',NULL,NULL,'residential','35900000-0000-4000-8000-000000000153',0);
  RAISE EXCEPTION 'disabled plain allowed';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 A1 opening','0590000354',NULL,NULL,'residential','35900000-0000-4000-8000-000000000154',0,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
  RAISE EXCEPTION 'disabled opening allowed';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,dev,g.grant_id,g.reserved_values[1],'PR359 A1 offline','0590000355',NULL,NULL,'residential','35900000-0000-4000-8000-000000000155');
  RAISE EXCEPTION 'disabled offline allowed';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_change_subscriber_lifecycle(10,100,1,fresh_id,'restore','35900000-0000-4000-8000-000000000158');
  RAISE EXCEPTION 'disabled restore allowed';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 -- Enable unlimited; the exact previously rejected fresh operations can
 -- now commit within this disposable transaction.
 UPDATE public.tenant_feature_controls SET status='inherit' WHERE tenant_id=10 AND feature_key='subscriber_management';
 IF NOT EXISTS(SELECT 1 FROM public.pr359_subscriber_quota_summary_candidate(10) q
 WHERE q.quota_limit IS NULL AND q.remaining IS NULL AND q.can_create=true AND q.limit_source='unlimited')
 THEN RAISE EXCEPTION 'shared summary disagrees with enabled unlimited writer'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber(10,100,1,'PR359 A1 plain','0590000353',NULL,NULL,'residential','35900000-0000-4000-8000-000000000153',0);
 IF r.replayed OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'unlimited plain failed'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 A1 opening','0590000354',NULL,NULL,'residential','35900000-0000-4000-8000-000000000154',0,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
 IF r.replayed OR r.opening_reading_id IS NULL THEN RAISE EXCEPTION 'unlimited opening failed'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,dev,g.grant_id,g.reserved_values[1],'PR359 A1 offline','0590000355',NULL,NULL,'residential','35900000-0000-4000-8000-000000000155');
 IF r.replayed OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'unlimited offline failed'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,fresh_id,'restore','35900000-0000-4000-8000-000000000158');
 IF r.replayed OR r.archived_at IS NOT NULL THEN RAISE EXCEPTION 'unlimited restore failed'; END IF;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM n+4 OR c.effective_limit IS NOT NULL
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims x WHERE x.grant_id=g.grant_id)<>1
 THEN RAISE EXCEPTION 'unlimited multi-writer final state mismatch'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 A1 deposit','0590000356',NULL,NULL,'residential','35900000-0000-4000-8000-000000000159',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,2,deposit_account,'cash','PR359-A1-DEPOSIT',NULL,'35900000-0000-4000-8000-000000000160');
 IF r.replayed OR r.subscriber_id IS NULL OR r.security_deposit_payment_id IS NULL THEN RAISE EXCEPTION 'unlimited compound failed'; END IF;
 deposit_sub:=r.subscriber_id; deposit_payment:=r.security_deposit_payment_id;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 A1 deposit','0590000356',NULL,NULL,'residential','35900000-0000-4000-8000-000000000159',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,2,deposit_account,'cash','PR359-A1-DEPOSIT',NULL,'35900000-0000-4000-8000-000000000160');
 IF NOT r.replayed OR r.subscriber_id IS DISTINCT FROM deposit_sub OR r.security_deposit_payment_id IS DISTINCT FROM deposit_payment THEN RAISE EXCEPTION 'unlimited compound replay failed'; END IF;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM n+5 OR (SELECT count(*) FROM public.payments WHERE tenant_id=10)<>payment_count+1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10)<>tx_count+1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=10 AND l.payment_id=deposit_payment AND l.balance_type='security_deposit' AND l.amount=2)<>1
 THEN RAISE EXCEPTION 'compound quota and financial effects mismatch'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.pr359_subscriber_quota_summary_candidate(10) q
 WHERE q.current_count=n+5 AND q.quota_limit IS NULL AND q.remaining IS NULL AND q.can_create=true)
 THEN RAISE EXCEPTION 'shared summary disagrees with compound replay'; END IF;
 RAISE NOTICE 'PR359_SUBSCRIBER_WRITER_SUMMARY_PARITY_CANDIDATE_PASS';
END $verify$;
