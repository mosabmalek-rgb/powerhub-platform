-- Synthetic inventory fixture in its own disposable database only.
CREATE SCHEMA cron;
CREATE SCHEMA net;
CREATE TABLE cron.job(active boolean);
CREATE TABLE cron.job_run_details(end_time timestamptz,status text);
CREATE TABLE net.http_request_queue(id integer);
CREATE TABLE net._http_response(status_code integer,timed_out boolean,created timestamptz,headers jsonb,content text,error_msg text);
CREATE TABLE public.notification_messages(status text, provider_request_started_at timestamptz, provider_message_id text);
CREATE TABLE public.powerhub_message_automation_runs(status text);
CREATE TABLE public.sms_dispatch_queue(status text);
INSERT INTO cron.job VALUES(false),(true),(NULL);
INSERT INTO cron.job_run_details VALUES (NULL,'running'),(now(),'failed');
INSERT INTO net.http_request_queue VALUES (1);
INSERT INTO net._http_response VALUES
 (200,false,now(),'{"private":"fixture-sensitive-header"}','fixture-sensitive-content','fixture-sensitive-error'),
 (401,false,now(),NULL,NULL,NULL),(NULL,true,now(),NULL,NULL,NULL),
 (204,NULL,now()-interval '2 hours',NULL,NULL,NULL);
INSERT INTO public.notification_messages VALUES
 ('needs_review',now(),NULL),('delivered',now(),'fixture-delivered'),('unrecognized-fixture-text',now(),NULL),
 ('submitted',now(),'fixture-submitted'),('failed',now(),NULL),('cancelled',now(),'fixture-cancelled'),
 ('sent',now(),NULL),('read',now(),' '),('failed',NULL,NULL);
INSERT INTO public.powerhub_message_automation_runs VALUES ('processing'),('completed');
INSERT INTO public.sms_dispatch_queue VALUES ('pending');
CREATE ROLE ph_reuse_worker_scoped;
GRANT USAGE ON SCHEMA public,cron,net TO ph_reuse_worker_scoped;
GRANT SELECT ON ALL TABLES IN SCHEMA public,cron,net TO ph_reuse_worker_scoped;
ALTER TABLE public.notification_messages ADD COLUMN tenant_id bigint,
 ADD COLUMN channel text;
INSERT INTO public.notification_messages(status,provider_request_started_at,provider_message_id,tenant_id,channel) VALUES
 ('sent',now(),'fixture-sensitive-correlated-id',1,'whatsapp'),
 ('delivered',NULL,'fixture-sensitive-correlated-id',1,'whatsapp'),
 ('delivered',now(),'fixture-sensitive-correlated-id',2,'whatsapp'),
 ('delivered',now(),'fixture-sensitive-correlated-id',1,'sms'),
 ('delivered',now()+interval '1 hour','fixture-sensitive-future-id',1,'whatsapp'),
 ('delivered',now(),'fixture-sensitive-unscoped-id',NULL,'whatsapp');
ALTER TABLE public.notification_messages ENABLE ROW LEVEL SECURITY;
