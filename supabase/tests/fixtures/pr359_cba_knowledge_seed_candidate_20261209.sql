-- Use the existing A2 disposable fixture author, not a fabricated production identity.
DO $verify$
DECLARE author_id bigint; author_auth_id uuid; wrong_auth_id uuid:=gen_random_uuid(); missing_count integer; inserted_count integer;
BEGIN
 SELECT u.id,a.id INTO STRICT author_id,author_auth_id FROM public.users u JOIN auth.users a ON a.id=u.auth_user_id
 WHERE a.email='cba-a2-queue@example.invalid' AND u.email=a.email
 AND u.role='admin' AND u.account_status='active' AND u.platform_role='platform_admin';
 SELECT count(*) INTO missing_count FROM pg_temp.cba_knowledge_seed_effective p
 WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a WHERE a.primary_question=p.primary_question);
 IF missing_count<>27 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_CLEAN_FIXTURE_REQUIRED'; END IF;
 -- Invalid/missing author must not insert anything, even on a clean baseline.
 BEGIN
  PERFORM pg_temp.cba_install_linked_knowledge_seed(NULL::bigint,author_auth_id);
  RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_MISSING_AUTHOR_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_KNOWLEDGE_SEED_AUTHOR_REQUIRED' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM pg_temp.cba_install_linked_knowledge_seed(author_id,wrong_auth_id);
  RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_MISMATCHED_AUTH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_KNOWLEDGE_SEED_AUTHOR_REQUIRED' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE auth.users SET banned_until=statement_timestamp()+interval '1 day' WHERE id=author_auth_id;
  PERFORM pg_temp.cba_install_linked_knowledge_seed(author_id,author_auth_id);
  RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_BANNED_AUTH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_KNOWLEDGE_SEED_AUTHOR_REQUIRED' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE auth.users SET deleted_at=statement_timestamp() WHERE id=author_auth_id;
  PERFORM pg_temp.cba_install_linked_knowledge_seed(author_id,author_auth_id);
  RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_DELETED_AUTH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_KNOWLEDGE_SEED_AUTHOR_REQUIRED' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_KNOWLEDGE_AUTH_INACTIVE_DENIED_PASS banned=true soft_deleted=true hosted_approved=false';
 IF EXISTS(SELECT 1 FROM public.chat_knowledge_articles a JOIN pg_temp.cba_knowledge_seed_effective p
  ON a.primary_question=p.primary_question)
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_INVALID_AUTHOR_MUTATED_DATA'; END IF;
 inserted_count:=pg_temp.cba_install_linked_knowledge_seed(author_id,author_auth_id);
 IF inserted_count<>27 OR pg_temp.cba_install_linked_knowledge_seed(author_id,author_auth_id)<>0
 OR (SELECT count(*) FROM public.chat_knowledge_articles a JOIN pg_temp.cba_knowledge_seed_effective p
 ON p.primary_question=a.primary_question)<>27
 OR EXISTS(SELECT 1 FROM pg_temp.cba_knowledge_seed_effective p
 WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a
 WHERE a.primary_question=p.primary_question AND a.created_by_user_id=author_id AND a.updated_by_user_id=author_id
 AND ROW(a.title,a.alternative_questions,a.answer,a.category,a.linked_route,a.related_operation,a.status,a.search_aliases,a.audience,a.source,a.version)
 IS NOT DISTINCT FROM ROW(p.title,p.alternative_questions,p.answer,p.category,p.linked_route,p.related_operation,p.status,p.search_aliases,p.audience,p.source,p.version)))
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_INSTALL_OR_REPLAY_MISMATCH'; END IF;
 -- Preserve an existing article rather than silently overwriting local content.
 UPDATE public.chat_knowledge_articles a SET answer='Disposable authored content'
 WHERE a.primary_question=(SELECT min(primary_question) FROM pg_temp.cba_knowledge_seed_effective);
 IF NOT FOUND OR pg_temp.cba_install_linked_knowledge_seed(author_id,author_auth_id)<>0
 OR NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a
  WHERE a.primary_question=(SELECT min(primary_question) FROM pg_temp.cba_knowledge_seed_effective)
  AND a.answer='Disposable authored content')
 THEN RAISE EXCEPTION 'CB_A_KNOWLEDGE_SEED_OVERWRITE'; END IF;
 RAISE NOTICE 'PR359_CBA_KNOWLEDGE_SEED_AUTHOR_AND_PRESERVATION_PASS';
 RAISE NOTICE 'PR359_CBA_KNOWLEDGE_AUTHOR_AUTH_PAIR_PASS mismatched_auth_denied=true article_replay=0 hosted_approved=false';
 RAISE NOTICE 'PR359_CBA_KNOWLEDGE_SEED_CANDIDATE_PASS source_rows=28 unique_rows=27 replay=0; disposable author only; production bootstrap remains open';
END $verify$;
DROP FUNCTION pg_temp.cba_install_linked_knowledge_seed(bigint,uuid);
DROP FUNCTION pg_temp.cba_install_knowledge_seed(bigint);
