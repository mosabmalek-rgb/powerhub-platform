-- Local author-selection guard; the owner-reviewed payload stays byte-for-byte unchanged.
-- Load after the reviewed payload in the same disposable transaction.
CREATE FUNCTION pg_temp.cba_install_linked_knowledge_seed(p_author_id bigint,p_author_auth_id uuid)
RETURNS integer LANGUAGE plpgsql SECURITY INVOKER AS $seed_author$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_AUTHOR_DISPOSABLE_ONLY'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.users u JOIN auth.users a ON a.id=u.auth_user_id
  WHERE u.id=p_author_id AND a.id=p_author_auth_id AND a.aud='authenticated' AND a.role='authenticated'
  AND (a.banned_until IS NULL OR a.banned_until<=statement_timestamp()) AND a.deleted_at IS NULL
  AND u.role='admin' AND u.account_status='active' AND u.platform_role IN ('platform_owner','platform_admin'))
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_AUTHOR_REQUIRED'; END IF;
 RETURN pg_temp.cba_install_knowledge_seed(p_author_id);
END $seed_author$;
