-- Read-only pg_get_functiondef observation: powerhub-staging-dr, 2026-12-08.
-- Present-day catalog, NOT original historical definitions or ordering proof.
-- Only the two missing function bodies; no trigger DDL, no hosted execution.
-- Observed owner postgres and ACL postgres=X/postgres,service_role=X/postgres.
-- Observed trigger definitions (NOT installed by this candidate):
-- CREATE TRIGGER trg_powerhub_trial_duration BEFORE INSERT OR UPDATE OF status, started_at, ends_at, trial_duration_days ON public.tenant_subscriptions FOR EACH ROW EXECUTE FUNCTION powerhub_apply_trial_duration()
-- CREATE TRIGGER trg_powerhub_owner_subscription_main_site AFTER INSERT ON public.tenant_subscriptions FOR EACH ROW EXECUTE FUNCTION powerhub_ensure_owner_main_site()
DO $guard$
BEGIN
 IF current_database()<>'postgres' OR current_user<>'postgres'
    OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>4
    OR to_regprocedure('public.powerhub_apply_trial_duration()') IS NOT NULL
    OR to_regprocedure('public.powerhub_ensure_owner_main_site()') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_LEGACY_HELPER_CANDIDATE_WRONG_PREFIX'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
   AND tgname='trg_powerhub_trial_duration' AND tgfoid='public.powerhub_apply_trial_duration_8_days()'::regprocedure
   AND tgenabled IN ('O','A'))
 THEN RAISE EXCEPTION 'CB_A_LEGACY_HELPER_CANDIDATE_TRIAL_TRIGGER_DRIFT'; END IF;
END $guard$;
CREATE OR REPLACE FUNCTION public.powerhub_apply_trial_duration()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE v_days integer;
BEGIN
  IF NEW.status='trial' THEN
    IF NEW.started_at IS NULL THEN NEW.started_at:=coalesce(OLD.started_at,now()); END IF;
    IF TG_OP='UPDATE' AND NEW.ends_at IS DISTINCT FROM OLD.ends_at
       AND NEW.trial_duration_days IS NOT DISTINCT FROM OLD.trial_duration_days THEN
      IF NEW.ends_at<=NEW.started_at THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='تاريخ انتهاء التجربة يجب أن يكون بعد تاريخ البدء.';
      END IF;
      v_days:=greatest(1,ceil(extract(epoch FROM (NEW.ends_at-NEW.started_at))/86400.0)::integer);
      NEW.trial_duration_days:=v_days;
    ELSE
      NEW.trial_duration_days:=greatest(1,coalesce(NEW.trial_duration_days,8));
      NEW.ends_at:=NEW.started_at+make_interval(days=>NEW.trial_duration_days);
    END IF;
    NEW.auto_renew:=false;
  END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.powerhub_ensure_owner_main_site()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$ declare v_site_id bigint; v_owner_user_id bigint; begin select id into v_site_id from public.sites where tenant_id = new.tenant_id order by case when name = 'الفرع الرئيسي' then 0 else 1 end, id limit 1; if v_site_id is null then select user_id into v_owner_user_id from public.tenant_members where tenant_id = new.tenant_id and role = 'owner' and is_active = true order by id limit 1; insert into public.sites (tenant_id, name, code, status) values (new.tenant_id, 'الفرع الرئيسي', 'SITE-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)), 'active') returning id into v_site_id; if v_owner_user_id is not null then insert into public.staff_profiles (tenant_id, site_id, user_id, role, is_active) values (new.tenant_id, v_site_id, v_owner_user_id, 'owner', true) on conflict do nothing; end if; else select user_id into v_owner_user_id from public.tenant_members where tenant_id = new.tenant_id and role = 'owner' and is_active = true order by id limit 1; if v_owner_user_id is not null then insert into public.staff_profiles (tenant_id, site_id, user_id, role, is_active) values (new.tenant_id, v_site_id, v_owner_user_id, 'owner', true) on conflict do nothing; end if; end if; return new; end; $function$;
