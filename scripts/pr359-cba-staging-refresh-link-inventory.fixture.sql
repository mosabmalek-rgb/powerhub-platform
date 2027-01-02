-- Synthetic keys only; no provider tokens or credentials.
CREATE SCHEMA auth;
CREATE TABLE auth.users(id uuid PRIMARY KEY);
CREATE TABLE auth.sessions(id integer PRIMARY KEY,user_id uuid NOT NULL);
CREATE TABLE auth.refresh_tokens(session_id integer,user_id varchar,revoked boolean);
CREATE TABLE auth.webauthn_challenges(id integer);
CREATE TABLE auth.webauthn_credentials(id integer);
CREATE TABLE auth.scim_users(id integer);
INSERT INTO auth.users VALUES('00000000-0000-4000-8000-000000000001');
INSERT INTO auth.sessions VALUES(1,'00000000-0000-4000-8000-000000000001'),(2,'00000000-0000-4000-8000-000000000002');
INSERT INTO auth.refresh_tokens VALUES
 (1,'00000000-0000-4000-8000-000000000001',false),
 (1,'00000000-0000-4000-8000-000000000001',true),
 (2,'00000000-0000-4000-8000-000000000002',false),
 (1,NULL,NULL),(9,'arbitrary-string',false),(NULL,'arbitrary-string',false);
INSERT INTO auth.webauthn_challenges VALUES(1);
INSERT INTO auth.webauthn_credentials VALUES(1),(2);
INSERT INTO auth.scim_users VALUES(1);
CREATE ROLE ph_refresh_inventory_reader;
GRANT USAGE ON SCHEMA auth TO ph_refresh_inventory_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA auth TO ph_refresh_inventory_reader;
ALTER TABLE auth.refresh_tokens ENABLE ROW LEVEL SECURITY;
CREATE POLICY hidden_refresh ON auth.refresh_tokens USING(false);
