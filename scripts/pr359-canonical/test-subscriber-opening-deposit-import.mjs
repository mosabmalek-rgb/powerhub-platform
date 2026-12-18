import assert from 'node:assert/strict';
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';

// Only opens an in-memory database. The optional PGlite install stays out of
// the application dependency tree; pass the absolute path to its ESM entry.
const pgLiteEntry = process.argv[2];
assert.ok(pgLiteEntry?.startsWith('/'), 'provide the absolute path to the PGlite ESM entry');
const { PGlite } = await import(pathToFileURL(pgLiteEntry).href);
const db = new PGlite();
await db.exec(`
create role anon; create role authenticated; create role service_role;
create table public.tenants(id bigint primary key);
create table public.sites(id bigint primary key, tenant_id bigint, status text);
create table public.users(id bigint primary key, role text, platform_role text, account_status text);
create table public.tenant_members(tenant_id bigint,user_id bigint,role text,is_active boolean,membership_status text);
create table public.subscribers(id bigint generated always as identity primary key,tenant_id bigint,site_id bigint,subscriber_no text,full_name text,phone text,whatsapp_number text,address text,subscription_type text,updated_at timestamptz);
create sequence public.subscriber_global_number_seq;
create table public.offline_sync_operations(tenant_id bigint,site_id bigint,user_id bigint,client_operation_id text,operation_type text,entity_type text,entity_id bigint,response jsonb,request_fingerprint text,unique(user_id,client_operation_id));
create table public.audit_logs(tenant_id bigint,site_id bigint,user_id bigint,actor_platform_role text,entity_type text,entity_id text,action text,after_data jsonb);
create table public.meter_readings(id bigint generated always as identity primary key,tenant_id bigint,subscriber_id bigint,client_operation_id text,reading_at timestamptz,reading_value numeric,previous_reading_value numeric,consumption_kwh numeric,capture_method text,status text,entered_by_user_id bigint,reviewed_by_user_id bigint,reviewed_at timestamptz,notes text,is_opening_baseline boolean);
create table public.payments(id bigint); create table public.account_transactions(id bigint); create table public.subscriber_balance_ledger(id bigint);
create function public.powerhub_resolve_tenant_feature_policy(bigint,text)
returns table(eligible boolean,enabled boolean,effective_limit integer) language sql as $$select true,true,300$$;
insert into public.tenants values(1),(2);
insert into public.sites values(11,1,'active'),(22,2,'active');
insert into public.users values(3,'admin','platform_admin','active');
`);
const core=fs.readFileSync('supabase/migrations/20260929150000_powerhub_opening_readings_individual_bulk.sql','utf8');
await db.exec(core.slice(core.indexOf('create or replace function public.powerhub_bulk_upsert_subscribers(')));
await db.exec(fs.readFileSync('supabase/migrations/20261218160000_powerhub_subscriber_opening_deposit_import_stats.sql','utf8'));
const fn='public.powerhub_bulk_subscribers_opening_deposit_stats';
const make=(sourceRow,phone,openingDepositAmount)=>({sourceRow,fullName:'Reader '+phone,phone,subscriptionType:'residential',...(openingDepositAmount ? {openingDepositAmount} : {})});
const row=make(2,'+970599000001','70.50'), blank=make(3,'+970599000002');
function invoke(key, fp, rows, {site=11,update=false}={}) {
  return db.query(`select * from ${fn}(1,$1,3,$2::jsonb,$3,300,$4,$5)`,[site,JSON.stringify(rows),update,key,fp]).then(q=>q.rows[0]);
}
await db.exec('set role authenticated');
await assert.rejects(invoke('denied','a',[row]),/permission denied/);
await db.exec('reset role; set role service_role');
const initial=await invoke('file-1','a',[row,blank]);
assert.equal(initial.created.length,2);
assert.equal(initial.created[0].openingDepositReportedAmount,'70.50');
assert.equal(initial.created[1].openingDepositReportedAmount,undefined);
assert.equal(initial.replayed,false);
const repeat=await invoke('file-1','a',[row,blank]);
assert.deepEqual(repeat,{...initial,replayed:true});
await assert.rejects(invoke('file-1','b',[{...row,openingDepositAmount:'71.50'},blank]),/OPERATION_CONFLICT/);
await assert.rejects(invoke('wrong-tenant','d',[row],{site:22}),/SITE_OUT_OF_SCOPE/);
await assert.rejects(invoke('wrong-format','f',[{...row,openingDepositAmount:'-7.00'}]),/OPENING_DEPOSIT_IMPORT_INVALID/);
await assert.rejects(invoke('wrong-mode','g',[row],{update:true}),/OPENING_DEPOSIT_IMPORT_INVALID/);
const duplicate=await invoke('file-2','h',[row]);
assert.equal(duplicate.created.length,0);
assert.equal(duplicate.failed.length,1);
await assert.rejects(db.query('select * from public.subscriber_opening_deposit_import_stats'),/permission denied/);
await db.exec(`reset role;
create function public.reject_draft_fixture() returns trigger language plpgsql as $$begin
if new.amount=88 then raise exception 'FIXTURE_ROLLBACK'; end if; return new; end$$;
create trigger reject_draft_fixture before insert on public.subscriber_opening_deposit_import_stats for each row execute function public.reject_draft_fixture();
set role service_role;
`);
await assert.rejects(invoke('rollback','i',[make(2,'+970599000003','88.00')]),/FIXTURE_ROLLBACK/);
await db.exec('reset role;');
const q=await db.query(`select (select count(*) from public.subscribers) as subscribers,
  (select count(*) from public.subscriber_opening_deposit_import_stats) as observations,
  (select sum(amount)::text from public.subscriber_opening_deposit_import_stats) as total,
  (select count(*) from public.payments) as payments,
  (select count(*) from public.account_transactions) as movements,
  (select count(*) from public.subscriber_balance_ledger) as balance_entries,
  (select count(*) from public.offline_sync_operations where client_operation_id='rollback') as rolled_back_keys`);
assert.deepEqual(q.rows,[{subscribers:2,observations:1,total:'70.50',payments:0,movements:0,balance_entries:0,rolled_back_keys:0}]);
console.log('PASS opening-deposit PostgreSQL proof (actual bulk RPC): exact replay, separate new request, parse/role/site guards, atomic rollback, no payment or cash movement');
await db.close();
