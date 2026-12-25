-- Synthetic inventory fixture in its own disposable database only.
CREATE SCHEMA cron;
CREATE SCHEMA net;
CREATE TABLE cron.job(active boolean);
CREATE TABLE cron.job_run_details(end_time timestamptz,status text);
CREATE TABLE net.http_request_queue(id integer);
CREATE TABLE public.notification_messages(status text, provider_request_started_at timestamptz);
CREATE TABLE public.powerhub_message_automation_runs(status text);
CREATE TABLE public.sms_dispatch_queue(status text);
INSERT INTO cron.job VALUES(false),(true),(NULL);
INSERT INTO cron.job_run_details VALUES (NULL,'running'),(now(),'failed');
INSERT INTO net.http_request_queue VALUES (1);
INSERT INTO public.notification_messages VALUES ('needs_review',now()),('delivered',now()),('unrecognized-fixture-text',now());
INSERT INTO public.powerhub_message_automation_runs VALUES ('processing'),('completed');
INSERT INTO public.sms_dispatch_queue VALUES ('pending');
CREATE ROLE ph_reuse_worker_scoped;
GRANT USAGE ON SCHEMA public,cron,net TO ph_reuse_worker_scoped;
GRANT SELECT ON ALL TABLES IN SCHEMA public,cron,net TO ph_reuse_worker_scoped;
ALTER TABLE public.notification_messages ENABLE ROW LEVEL SECURITY;
