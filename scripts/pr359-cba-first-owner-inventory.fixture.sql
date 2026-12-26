-- Disposable fixture only, loaded after the trial initializer fixture.
CREATE SCHEMA auth;
CREATE TABLE auth.users(id uuid PRIMARY KEY,email_confirmed_at timestamptz,deleted_at timestamptz,banned_until timestamptz);
CREATE TABLE public.users(id bigint PRIMARY KEY,role text,platform_role text,account_status text,auth_user_id uuid);
CREATE ROLE ph_first_owner_filtered;
GRANT USAGE ON SCHEMA public,auth TO ph_first_owner_filtered;
GRANT SELECT ON auth.users,public.users TO ph_first_owner_filtered;
ALTER TABLE auth.users ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION public.powerhub_staging_transfer_platform_admin_to_known_e2e_account()
RETURNS integer LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'NEVER_CALL_FIXTURE'; END $$;
REVOKE ALL ON FUNCTION public.powerhub_staging_transfer_platform_admin_to_known_e2e_account() FROM PUBLIC;
INSERT INTO auth.users VALUES ('00000000-0000-4000-8000-000000000001',now(),NULL,NULL);
INSERT INTO public.users VALUES (1,'user',NULL,'active',NULL);
