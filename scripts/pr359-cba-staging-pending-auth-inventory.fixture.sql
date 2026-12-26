-- Disposable synthetic metadata; never use actual tokens in this fixture.
CREATE SCHEMA auth;
CREATE ROLE ph_pending_inventory_read;
CREATE TABLE auth.flow_state(id integer);
CREATE TABLE auth.one_time_tokens(expires_at timestamptz);
CREATE TABLE auth.mfa_challenges(id integer);
CREATE TABLE auth.oauth_authorizations(expires_at timestamptz);
CREATE TABLE auth.oauth_consents(revoked_at timestamptz);
CREATE TABLE auth.saml_relay_states(id integer);
INSERT INTO auth.flow_state VALUES (1);
INSERT INTO auth.one_time_tokens VALUES (NULL),(now()-interval '1 day'),(now()+interval '1 day');
INSERT INTO auth.mfa_challenges VALUES (1),(2);
INSERT INTO auth.oauth_authorizations VALUES (now()-interval '1 day'),(now()+interval '1 day');
INSERT INTO auth.oauth_consents VALUES (NULL),(now());
INSERT INTO auth.saml_relay_states VALUES (1);
GRANT USAGE ON SCHEMA auth TO ph_pending_inventory_read;
GRANT SELECT ON ALL TABLES IN SCHEMA auth TO ph_pending_inventory_read;
ALTER TABLE auth.flow_state ENABLE ROW LEVEL SECURITY;
CREATE POLICY test_subset ON auth.flow_state USING (false);
