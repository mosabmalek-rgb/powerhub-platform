"""Disposable onboarding proof using the existing loopback PostgREST fixture."""
from datetime import datetime, timedelta, timezone
import subprocess
from urllib.parse import urlsplit
from uuid import UUID, uuid4


def prove_provisioning(base, rpc, clone_psql, create_disposable_reader):
    target = urlsplit(base)
    assert target.scheme == "http" and target.hostname == "127.0.0.1"
    assert target.port and not any((target.path, target.query, target.fragment,
                                   target.username, target.password))
    assert clone_psql[0] == "docker" and "pr359_runtime_integration_test" in clone_psql

    def sql(statement):
        return subprocess.check_output(clone_psql, input=statement, text=True, timeout=15).strip()

    assert sql("""SELECT current_database()='pr359_runtime_integration_test'
      AND current_user='postgres' AND NOT pg_is_in_recovery()
      AND current_setting('cron.launch_active_jobs',true)='off'""") == "t"
    owner_email = "cba-postgrest-provision-owner@example.invalid"
    actor_email = "cba-postgrest-provision-actor@example.invalid"
    owner, _ = create_disposable_reader(owner_email)
    actor_subject, _ = create_disposable_reader(actor_email)
    owner, actor_subject = str(UUID(owner)), str(UUID(actor_subject))
    assert owner != actor_subject
    actor_row = sql(f"""BEGIN;
     INSERT INTO auth.users(id,email,aud,role) VALUES
       ('{owner}','{owner_email}','authenticated','authenticated'),
       ('{actor_subject}','{actor_email}','authenticated','authenticated');
     INSERT INTO public.users(auth_user_id,role,platform_role,account_status)
       VALUES ('{actor_subject}','admin','platform_admin','active') RETURNING id;
     COMMIT;""")
    actor = int(actor_row)
    assert 0 < actor < 2**53
    op = str(uuid4())
    fingerprint = "c" * 64
    begin_args = dict(p_actor_user_id=actor, p_client_operation_id=op,
                      p_owner_email=owner_email, p_request_fingerprint=fingerprint)
    complete_args = dict(
        p_actor_user_id=actor, p_client_operation_id=op, p_auth_user_id=owner,
        p_tenant_name="CB-A PostgREST Provisioning", p_slug="cba-postgrest-provisioning",
        p_company_name="CB-A PostgREST Provisioning", p_owner_name="Synthetic Owner",
        p_identity_ciphertext="fixture-only", p_identity_iv="fixture-only",
        p_identity_last4="0022", p_owner_phone="0000000922", p_owner_whatsapp=None,
        p_owner_email=owner_email, p_site_name="Fixture Site", p_site_code="CBA-PGREST-01",
        p_subscription_duration=1, p_package_code="advanced", p_billing_cycle="monthly",
        p_subscription_status="active", p_trial_duration_days=8,
        p_ends_at=(datetime.now(timezone.utc) + timedelta(days=30)).isoformat(),
    )
    functions = {
        "begin": "powerhub_admin_begin_generator_owner_provisioning",
        "attach": "powerhub_admin_attach_generator_owner_provisioning_auth",
        "complete": "powerhub_admin_complete_generator_owner_provisioning",
    }

    def invoke(action, args, role="service_role"):
        return rpc(base, functions[action], args, role)

    for role in (None, "authenticated"):
        status, body = invoke("complete", complete_args, role)
        assert status in (401, 403, 404) and body.get("code") in ("42501", "PGRST202"), (status, body.get("code"))
    status, body = invoke("begin", begin_args)
    assert status == 200 and len(body) == 1 and body[0]["can_create_auth"] is True
    status, body = invoke("attach", dict(p_actor_user_id=actor, p_client_operation_id=op,
                                         p_auth_user_id=owner, p_request_fingerprint=fingerprint))
    assert status == 200 and len(body) == 1 and body[0]["attached"] is True
    status, body = invoke("complete", complete_args)
    assert status == 200, ("complete", status, body.get("code") if isinstance(body, dict) else None)
    assert len(body) == 1 and body[0]["success"] is True and body[0]["replayed"] is False
    result = body[0]
    fields = ("tenant_id", "owner_user_id", "site_id", "subscription_id")
    assert all(type(result[k]) is int and 0 < result[k] < 2**53 for k in fields)
    tenant, user, site, subscription = (result[k] for k in fields)
    status, body = invoke("begin", begin_args)
    assert status == 200 and len(body) == 1 and body[0]["replayed"] is True
    assert [body[0][k] for k in fields] == [result[k] for k in fields]
    assert sql(f"""SELECT concat_ws('|',
      (SELECT count(*) FROM public.tenants WHERE id={tenant} AND package_code='advanced'),
      (SELECT count(*) FROM public.tenant_subscriptions WHERE tenant_id={tenant} AND id={subscription} AND package_code='advanced'),
      (SELECT count(*) FROM public.tenant_members WHERE tenant_id={tenant} AND user_id={user} AND role='owner'),
      (SELECT count(*) FROM public.sites WHERE tenant_id={tenant} AND id={site}),
      (SELECT count(*) FROM public.audit_logs WHERE tenant_id={tenant} AND action='platform_admin_create_generator_owner_subscription'),
      (SELECT count(*) FROM public.notification_messages WHERE tenant_id={tenant})
    )""") == "1|1|1|1|1|0"
    print("PR359_CBA_FIRST_COMPANY_POSTGREST_PASS package_on_both=true auth_subject_fixture=true exact_replay=true public_roles_denied=true notifications=0 hosted=false")
