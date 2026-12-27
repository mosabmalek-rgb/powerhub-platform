-- Synthetic only; use a fresh PostgreSQL database.
CREATE TABLE public.payments(id bigint, tenant_id bigint, site_id bigint,
 collected_by_user_id bigint, subscriber_id bigint, payment_no text,
 client_operation_id text, payment_purpose text, amount numeric);
CREATE TABLE public.offline_sync_operations(client_operation_id text,tenant_id bigint,site_id bigint,user_id bigint,
 entity_id bigint,operation_type text,entity_type text,response jsonb,request_fingerprint text);
CREATE TABLE public.account_transactions(related_payment_id bigint,tenant_id bigint,site_id bigint,
 created_by_user_id bigint,amount numeric,account_id bigint,transaction_type text);
CREATE TABLE public.subscriber_balance_ledger(payment_id bigint,tenant_id bigint,site_id bigint,subscriber_id bigint,
 created_by_user_id bigint,amount numeric,balance_type text,entry_type text,direction text,metadata jsonb,idempotency_key text);
WITH source(id,operation_id) AS (VALUES
 (1,'cba10000-0000-4000-8000-000000000001'),
 (2,'cba10000-0000-4000-8000-000000000002'),
 (3,'fixture-sensitive-malformed-key'),
 (4,'cba10000-0000-4000-8000-000000000004'))
INSERT INTO public.payments SELECT id,1,2,3,4,'DEP-'||operation_id,operation_id,'security_deposit',1.13 FROM source;
INSERT INTO public.offline_sync_operations
 SELECT client_operation_id,tenant_id,site_id,collected_by_user_id,subscriber_id,'security_deposit_receipt',
 'subscriber_balance',jsonb_build_object('paymentId',id),repeat('a',32)
 FROM public.payments WHERE id IN (1,2);
INSERT INTO public.offline_sync_operations VALUES
 ('CBA10000-0000-4000-8000-000000000002',1,2,3,4,'security_deposit_receipt','subscriber_balance','{"paymentId":2}',repeat('a',32)),
 ('fixture-sensitive-orphan-key',1,2,3,4,'security_deposit_receipt','subscriber_balance','{"paymentId":99}',repeat('a',32));
INSERT INTO public.account_transactions VALUES(1,1,2,3,1.13,5,'deposit'),(2,1,2,3,1.13,5,'deposit'),(2,1,2,3,1.13,5,'deposit');
INSERT INTO public.subscriber_balance_ledger
 SELECT id,1,2,4,3,1.13,'security_deposit','receipt','credit','{"companyAccountId":5}',
 'security-deposit:receipt:'||client_operation_id FROM public.payments WHERE id IN (1,2);
CREATE ROLE ph_quick_deposit_legacy_scoped;
GRANT USAGE ON SCHEMA public TO ph_quick_deposit_legacy_scoped;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO ph_quick_deposit_legacy_scoped;
ALTER TABLE public.offline_sync_operations ENABLE ROW LEVEL SECURITY;
