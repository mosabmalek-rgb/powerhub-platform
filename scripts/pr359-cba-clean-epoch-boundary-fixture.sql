-- Disposable contract rehearsal, not a hosted migration. No real project
-- identifiers, runtime enrollment, or provider/worker activation.
BEGIN;
DO $fixture_database$
BEGIN
 IF current_database()<>'ph_cba_epoch_fixture' OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1' THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_DATABASE_REQUIRED';
 END IF;
END
$fixture_database$;

CREATE ROLE cba_epoch_fixture_runtime NOLOGIN;
CREATE ROLE cba_epoch_fixture_browser NOLOGIN;
CREATE SCHEMA cba_epoch_fixture;
REVOKE ALL ON SCHEMA cba_epoch_fixture FROM PUBLIC;
GRANT USAGE ON SCHEMA cba_epoch_fixture TO cba_epoch_fixture_runtime;
CREATE TABLE cba_epoch_fixture.seal (
 singleton boolean PRIMARY KEY CHECK (singleton),
 project_ref text NOT NULL CHECK (length(project_ref)=20 AND project_ref ~ '^[a-z0-9]+$'),
 schema_epoch integer NOT NULL CHECK (schema_epoch=2),
 app_revision text NOT NULL CHECK (length(app_revision)=40 AND app_revision ~ '^[0-9a-f]+$'),
 baseline_sha256 text NOT NULL CHECK (length(baseline_sha256)=64 AND baseline_sha256 ~ '^[0-9a-f]+$'),
 mode text NOT NULL CHECK (mode IN ('prepared','clean'))
);
REVOKE ALL ON TABLE cba_epoch_fixture.seal FROM PUBLIC,cba_epoch_fixture_runtime,cba_epoch_fixture_browser;

-- Only answers whether the caller's separately trusted tuple matches. A
-- future installer must own the table and write the seal in the same
-- transaction as the verified baseline. Matching is not rollout approval.
CREATE FUNCTION cba_epoch_fixture.matches_clean_seal(text,integer,text,text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $body$
 SELECT EXISTS (
  SELECT FROM cba_epoch_fixture.seal s
  WHERE s.singleton AND s.mode='clean' AND
   (s.project_ref,s.schema_epoch,s.app_revision,s.baseline_sha256)=($1,$2,$3,$4)
 );
$body$;
REVOKE ALL ON FUNCTION cba_epoch_fixture.matches_clean_seal(text,integer,text,text) FROM PUBLIC,cba_epoch_fixture_browser;
GRANT EXECUTE ON FUNCTION cba_epoch_fixture.matches_clean_seal(text,integer,text,text) TO cba_epoch_fixture_runtime;

INSERT INTO cba_epoch_fixture.seal VALUES (true,repeat('c',20),2,repeat('b',40),repeat('d',64),'prepared');
DO $permissions$
BEGIN
 IF has_schema_privilege('cba_epoch_fixture_runtime','cba_epoch_fixture','CREATE')
 OR has_schema_privilege('cba_epoch_fixture_browser','cba_epoch_fixture','USAGE')
 OR has_function_privilege('cba_epoch_fixture_browser','cba_epoch_fixture.matches_clean_seal(text,integer,text,text)','EXECUTE')
 OR EXISTS (SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) AS v(priv)
  WHERE has_table_privilege('cba_epoch_fixture_runtime','cba_epoch_fixture.seal',priv)) THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_UNEXPECTED_PRIVILEGES';
 END IF;
END
$permissions$;
SET LOCAL ROLE cba_epoch_fixture_runtime;
DO $empty_authorization$
BEGIN
 IF cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('b',40),repeat('d',64)) THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_PREPARED_MUST_DENY';
 END IF;
END
$empty_authorization$;
RESET ROLE;
\if :{?commit_prepared_for_visibility_fixture}
COMMIT;
\else

SAVEPOINT uncommitted_install;
UPDATE cba_epoch_fixture.seal SET mode='clean';
SET LOCAL ROLE cba_epoch_fixture_runtime;
DO $clean_contract$
BEGIN
 IF NOT cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('b',40),repeat('d',64))
 OR cba_epoch_fixture.matches_clean_seal(repeat('x',20),2,repeat('b',40),repeat('d',64))
 OR cba_epoch_fixture.matches_clean_seal(repeat('c',20),3,repeat('b',40),repeat('d',64))
 OR cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('e',40),repeat('d',64))
 OR cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('b',40),repeat('e',64))
 OR cba_epoch_fixture.matches_clean_seal(NULL,2,repeat('b',40),repeat('d',64)) THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_SCOPE_MATCH_INCORRECT';
 END IF;
END
$clean_contract$;
ROLLBACK TO SAVEPOINT uncommitted_install;
SET LOCAL ROLE cba_epoch_fixture_runtime;
DO $rollback_contract$
BEGIN
 IF cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('b',40),repeat('d',64)) THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_ROLLBACK_LEFT_CLEAN_SEAL';
 END IF;
END
$rollback_contract$;
ROLLBACK;
DO $no_residual$
BEGIN
 IF to_regnamespace('cba_epoch_fixture') IS NOT NULL OR
    EXISTS (SELECT FROM pg_roles WHERE rolname IN ('cba_epoch_fixture_runtime','cba_epoch_fixture_browser')) THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_LEFT_OBJECTS';
 END IF;
END
$no_residual$;
SELECT 'CB_A_CLEAN_EPOCH_BOUNDARY_PASS synthetic_only=true hosted_install=false release_authorized=false';
\endif
