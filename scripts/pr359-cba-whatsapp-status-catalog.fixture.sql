-- Synthetic, isolated catalog. The observer must not execute these functions.
DO $roles$
BEGIN
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role; END IF;
END
$roles$;
CREATE TABLE public.notification_messages(id integer PRIMARY KEY,tenant_id integer,channel text,provider_message_id text,status text);
ALTER TABLE public.notification_messages ENABLE ROW LEVEL SECURITY;
GRANT SELECT(tenant_id,channel,provider_message_id,status), UPDATE(status) ON public.notification_messages TO service_role;
GRANT UPDATE(provider_message_id) ON public.notification_messages TO authenticated;
CREATE FUNCTION public.ph_status_row() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'FIXTURE_MUST_NOT_RUN'; END $$;
CREATE FUNCTION public.ph_status_statement() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER AS $$ BEGIN RAISE EXCEPTION 'FIXTURE_MUST_NOT_RUN'; END $$;
CREATE TRIGGER status_only BEFORE UPDATE OF status ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION public.ph_status_row();
CREATE TRIGGER unrelated BEFORE UPDATE OF provider_message_id ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION public.ph_status_row();
CREATE TRIGGER row_ins_upd BEFORE INSERT OR UPDATE ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION public.ph_status_row();
CREATE CONSTRAINT TRIGGER defer_upd AFTER UPDATE ON public.notification_messages DEFERRABLE FOR EACH ROW EXECUTE FUNCTION public.ph_status_row();
CREATE TRIGGER statement_upd AFTER UPDATE ON public.notification_messages FOR EACH STATEMENT EXECUTE FUNCTION public.ph_status_statement();
ALTER TABLE public.notification_messages ENABLE REPLICA TRIGGER statement_upd;
ALTER TABLE public.notification_messages DISABLE TRIGGER status_only;
CREATE RULE preserve_note AS ON UPDATE TO public.notification_messages DO ALSO NOTHING;
CREATE TABLE public.ph_whatsapp_child(notification_id integer REFERENCES public.notification_messages(id));
