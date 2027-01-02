-- Sourced after the transaction-local, source-verified knowledge payload.
-- No real account, credential, auth token or historical identity is copied.
DO $bootstrap$
DECLARE auth_id uuid:='cba00000-0000-4000-8000-000000000099'; actor bigint; expected integer; inserted integer; replayed integer; observed bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_IDENTITY_BOOTSTRAP_DISPOSABLE_ONLY'; END IF;
 IF EXISTS(SELECT 1 FROM public.tenants) OR EXISTS(SELECT 1 FROM public.tenant_members)
 OR EXISTS(SELECT 1 FROM auth.users WHERE id<>auth_id)
 OR EXISTS(SELECT 1 FROM public.users WHERE auth_user_id IS DISTINCT FROM auth_id)
 THEN RAISE EXCEPTION 'CB_A_IDENTITY_BOOTSTRAP_NONEMPTY'; END IF;
 IF NOT EXISTS(SELECT 1 FROM auth.users WHERE id=auth_id) THEN
  IF EXISTS(SELECT 1 FROM public.users) OR EXISTS(SELECT 1 FROM public.chat_knowledge_articles)
  THEN RAISE EXCEPTION 'CB_A_IDENTITY_BOOTSTRAP_ORPHAN'; END IF;
  INSERT INTO auth.users(id,email,aud,role)
   VALUES(auth_id,'cba-baseline-author@example.invalid','authenticated','authenticated');
  INSERT INTO public.users(auth_user_id,name,email,role,platform_role,account_status)
   VALUES(auth_id,'CB-A disposable baseline author','cba-baseline-author@example.invalid','admin','platform_admin','active')
   ON CONFLICT(auth_user_id) DO UPDATE SET role='admin',platform_role='platform_admin';
  expected:=27;
 ELSE
  expected:=0;
 END IF;
 SELECT u.id INTO STRICT actor FROM public.users u JOIN auth.users a ON a.id=u.auth_user_id
 WHERE a.id=auth_id AND a.email='cba-baseline-author@example.invalid'
 AND a.role='authenticated' AND a.aud='authenticated'
 AND u.email=a.email AND u.role='admin' AND u.platform_role='platform_admin' AND u.account_status='active';
 IF (SELECT count(*) FROM auth.users)<>1 OR (SELECT count(*) FROM public.users)<>1
 OR EXISTS(SELECT 1 FROM auth.identities)
 THEN RAISE EXCEPTION 'CB_A_IDENTITY_BOOTSTRAP_SCOPE'; END IF;
 -- Execute volatile writes in separate statements before checking table state.
 inserted:=pg_temp.cba_install_linked_knowledge_seed(actor,auth_id);
 IF inserted<>expected THEN
  RAISE EXCEPTION 'CB_A_IDENTITY_KNOWLEDGE_INSERT_COUNT expected=% actual=%',expected,inserted;
 END IF;
 replayed:=pg_temp.cba_install_linked_knowledge_seed(actor,auth_id);
 IF replayed<>0 THEN RAISE EXCEPTION 'CB_A_IDENTITY_KNOWLEDGE_REPLAY_COUNT actual=%',replayed; END IF;
 SELECT count(*) INTO observed FROM public.chat_knowledge_articles;
 IF observed<>27 THEN RAISE EXCEPTION 'CB_A_IDENTITY_KNOWLEDGE_TOTAL_COUNT actual=%',observed; END IF;
 IF EXISTS(SELECT 1 FROM pg_temp.cba_knowledge_seed_effective p
  WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a
   WHERE a.primary_question=p.primary_question AND a.created_by_user_id=actor AND a.updated_by_user_id=actor
   AND ROW(a.title,a.alternative_questions,a.answer,a.category,a.linked_route,a.related_operation,a.status,a.search_aliases,a.audience,a.source,a.version)
   IS NOT DISTINCT FROM ROW(p.title,p.alternative_questions,p.answer,p.category,p.linked_route,p.related_operation,p.status,p.search_aliases,p.audience,p.source,p.version)))
 THEN RAISE EXCEPTION 'CB_A_IDENTITY_KNOWLEDGE_BOOTSTRAP_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LOCAL_IDENTITY_KNOWLEDGE_BOOTSTRAP_PASS inserted=%; no real credentials or identity transfer',inserted;
END $bootstrap$;
DROP FUNCTION pg_temp.cba_install_linked_knowledge_seed(bigint,uuid);
DROP FUNCTION pg_temp.cba_install_knowledge_seed(bigint);
