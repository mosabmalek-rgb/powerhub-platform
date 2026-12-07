#!/usr/bin/env bash
# Actual simultaneous transactions; same-conversation serialization candidate.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${PGPASSWORD:-}" == postgres && "$#" == 0 ]] || exit 2
db=pr359_chat_send_characterization
tmp="$(mktemp -d)"
a_pid=''; b_pid=''
cleanup() {
  for pid in "$a_pid" "$b_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT
run_sql() {
 psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d "$db" -v ON_ERROR_STOP=1
}
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'pr359_chat_send_characterization'
 OR to_regprocedure('private.fixture_expect_error(text,text)') IS NULL
 OR (SELECT count(*) FROM public.chat_messages WHERE id<100)<>2
 THEN RAISE EXCEPTION 'disposable chat send fixture required'; END IF;
END $guard$;
SQL
before="$(printf '%s\n' "SELECT coalesce(sum(attempts),0) FROM private.chat_rate_limit_buckets;" | run_sql)"
effects="$(printf '%s\n' "SELECT count(*) FROM private.fixture_effects;" | run_sql)"
sql="SELECT (private.chat_send_message(1,'concurrent','00000000-0000-4000-8000-000000000021',100)).id;"
coproc WRITER { run_sql 2>"$tmp/a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_send_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$sql" >&"$a_in"
IFS= read -r -t 20 id <&"$a_out"
[[ "$id" =~ ^[1-9][0-9]*$ ]] || exit 1
{
 printf '%s\n' "SET application_name='pr359_send_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$sql" 'COMMIT;'
} | run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_send_b' AND a.application_name='pr359_send_a' AND b.wait_event_type='Lock';
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/b.err" >&2; exit 1; }
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/b.out")" == "$id" ]] || { cat "$tmp/b.out" >&2; exit 1; }
run_sql <<SQL
DO \$verify\$
BEGIN
 IF (SELECT count(*) FROM public.chat_messages WHERE conversation_id=1 AND client_message_id='00000000-0000-4000-8000-000000000021')<>1
 OR (SELECT id FROM public.chat_messages WHERE conversation_id=1 AND client_message_id='00000000-0000-4000-8000-000000000021')<>$id
 OR (SELECT coalesce(sum(attempts),0) FROM private.chat_rate_limit_buckets)<>$before+2
 OR (SELECT count(*) FROM private.fixture_effects)<>$effects+1
 THEN RAISE EXCEPTION 'concurrent replay repeated side effects or did not return same row'; END IF;
END \$verify\$;
SQL
echo PR359_CHAT_SEND_CONCURRENT_EXACT_REPLAY_PASS

# Different request semantics under the same UUID must not return another
# visibility's message. A rolled-back first transaction must leave no effects.
run_mixed_case() {
 local mode="$1" key="$2" before effects id blocked=0 n second
 before="$(printf '%s\n' "SELECT coalesce(sum(attempts),0) FROM private.chat_rate_limit_buckets;" | run_sql)"
 effects="$(printf '%s\n' "SELECT count(*) FROM private.fixture_effects;" | run_sql)"
 coproc WRITER { run_sql 2>"$tmp/a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_send_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' \
  "SELECT (private.chat_send_message(1,'mixed','$key',100)).id;" >&"$a_in"
 IFS= read -r -t 20 id <&"$a_out"
 [[ "$id" =~ ^[1-9][0-9]*$ ]] || exit 1
 if [[ "$mode" == commit ]]; then
  second="SELECT private.fixture_expect_error('SELECT private.chat_send_internal_note(1,''mixed'',''$key'')','IDEMPOTENCY_CONFLICT');"
 else
  second="SELECT (private.chat_send_internal_note(1,'mixed','$key')).id;"
 fi
 {
  printf '%s\n' "SET application_name='pr359_send_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$second" 'COMMIT;'
 } | run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_send_b' AND a.application_name='pr359_send_a' AND b.wait_event_type='Lock';
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/b.err" >&2; exit 1; }
 if [[ "$mode" == commit ]]; then
  printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
 else
  printf '%s\n' 'ROLLBACK;' '\q' >&"$a_in"
 fi
 if ! wait "$a_pid"; then cat "$tmp/a.err" >&2; exit 1; fi
 a_pid=''
 if ! wait "$b_pid"; then cat "$tmp/b.err" >&2; exit 1; fi
 b_pid=''
 if [[ "$mode" == commit ]]; then
  [[ -z "$(cat "$tmp/b.out")" ]] || exit 1
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.chat_messages WHERE conversation_id=1 AND client_message_id='$key' AND visibility='public' AND id=$id)<>1
 OR (SELECT count(*) FROM public.chat_messages WHERE conversation_id=1 AND client_message_id='$key')<>1
 OR (SELECT coalesce(sum(attempts),0) FROM private.chat_rate_limit_buckets)<>$before+2
 OR (SELECT count(*) FROM private.fixture_effects)<>$effects+1
 THEN RAISE EXCEPTION 'mixed commit visibility/effects mismatch'; END IF;
END \$verify\$;
SQL
  echo PR359_CHAT_SEND_CONCURRENT_VISIBILITY_CONFLICT_PASS
 else
  local replacement
  replacement="$(cat "$tmp/b.out")"
  [[ "$replacement" =~ ^[1-9][0-9]*$ && "$replacement" != "$id" ]] || exit 1
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.chat_messages WHERE conversation_id=1 AND client_message_id='$key' AND visibility='internal' AND id=$replacement)<>1
 OR (SELECT count(*) FROM public.chat_messages WHERE conversation_id=1 AND client_message_id='$key')<>1
 OR EXISTS(SELECT 1 FROM public.chat_messages WHERE id=$id)
 OR (SELECT coalesce(sum(attempts),0) FROM private.chat_rate_limit_buckets)<>$before
 OR (SELECT count(*) FROM private.fixture_effects)<>$effects+1
 THEN RAISE EXCEPTION 'mixed rollback leaked message/rate/effects'; END IF;
END \$verify\$;
SQL
  echo PR359_CHAT_SEND_CONCURRENT_ROLLBACK_RECOVERY_PASS
 fi
}
run_mixed_case commit 00000000-0000-4000-8000-000000000022
run_mixed_case rollback 00000000-0000-4000-8000-000000000023
echo PR359_CHAT_SEND_FIXTURE_ONLY_NO_HOSTED_AUTHORIZATION

# Disposable assignment/transition extension: captured bodies, synthetic helpers.
run_sql <<'ASSIGNMENT_SETUP_SQL'
DO $guard$ BEGIN
 IF current_database()<>'pr359_chat_send_characterization' OR to_regprocedure('private.fixture_expect_error(text,text)') IS NULL THEN RAISE EXCEPTION 'disposable fixture required'; END IF;
END $guard$;
BEGIN;
ALTER TABLE public.chat_conversations ADD COLUMN assigned_user_id bigint, ADD COLUMN ticket_number text, ADD COLUMN subject text;
ALTER TABLE public.chat_support_settings ADD COLUMN auto_close_after_minutes integer;
CREATE TABLE public.users(id bigint PRIMARY KEY,platform_role text,account_status text);
CREATE TABLE private.platform_capability_policies(platform_role text,capability text,is_allowed boolean);
INSERT INTO public.users VALUES(10,'support','active'),(11,'support','active'),(12,'support','disabled'),(20,'customer','active');
INSERT INTO private.platform_capability_policies VALUES('support','manageSupportChat',true);
CREATE TABLE public.chat_support_assignments(id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, conversation_id bigint NOT NULL REFERENCES public.chat_conversations(id),tenant_id bigint NOT NULL,assigned_user_id bigint NOT NULL,assigned_by_user_id bigint NOT NULL,status text NOT NULL,assigned_at timestamptz,accepted_at timestamptz,released_at timestamptz,updated_at timestamptz);
CREATE UNIQUE INDEX chat_support_assignments_one_open_per_conversation_idx ON public.chat_support_assignments(conversation_id) WHERE status IN ('pending','active');
CREATE TABLE public.chat_participants(conversation_id bigint NOT NULL REFERENCES public.chat_conversations(id),tenant_id bigint NOT NULL,user_id bigint NOT NULL,participant_role text NOT NULL,left_at timestamptz,updated_at timestamptz,UNIQUE(conversation_id,user_id));
CREATE TABLE public.chat_inbox_notifications(user_id bigint,tenant_id bigint,conversation_id bigint,message_id bigint,notification_type text,title text,body text,UNIQUE(user_id,message_id,notification_type));
CREATE TABLE public.tenant_members(tenant_id bigint,user_id bigint,is_active boolean,membership_status text,expires_at timestamptz);
CREATE FUNCTION private.chat_feature_enabled_for_tenant(bigint,text) RETURNS boolean LANGUAGE sql AS $fixture$ SELECT $1=1 $fixture$;
INSERT INTO public.chat_conversations(id,tenant_id,conversation_type,status) SELECT i,1,'support','SUPPORT_ACTIVE' FROM generate_series(301,309) i;
-- Captured staging SHA256 6f5e61b10bf8f1a38368e1d5b7c5fb5f1c1fd7a111752e6d253bec08583d67e5
CREATE OR REPLACE FUNCTION private.chat_assign_support(p_conversation_id bigint, p_assigned_user_id bigint)
 RETURNS chat_support_assignments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor bigint;
  v_conversation public.chat_conversations;
  v_old_assignee bigint;
  v_assignment public.chat_support_assignments;
begin
  v_actor := private.chat_current_user_id();
  if v_actor is null then raise exception 'UNAUTHORIZED'; end if;
  if not private.powerhub_has_platform_capability('manageSupportChat') then raise exception 'FORBIDDEN'; end if;

  select * into v_conversation from public.chat_conversations where id=p_conversation_id;
  if not found then raise exception 'NOT_FOUND'; end if;
  if v_conversation.conversation_type <> 'support' then raise exception 'NOT_SUPPORT_CONVERSATION'; end if;
  if not exists(select 1 from private.chat_support_user_ids() support_user_id where support_user_id=p_assigned_user_id) then raise exception 'INVALID_SUPPORT_ASSIGNEE'; end if;

  select assigned_user_id into v_old_assignee
  from public.chat_support_assignments
  where conversation_id=p_conversation_id and status in ('pending','active')
  order by assigned_at desc
  limit 1;

  update public.chat_support_assignments
  set status='released',released_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and status in ('pending','active');

  update public.chat_participants
  set left_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and participant_role='support' and left_at is null;

  insert into public.chat_support_assignments(
    conversation_id,tenant_id,assigned_user_id,assigned_by_user_id,status,assigned_at,accepted_at
  ) values (
    v_conversation.id,v_conversation.tenant_id,p_assigned_user_id,v_actor,'active',now(),now()
  )
  returning * into v_assignment;

  insert into public.chat_participants(conversation_id,tenant_id,user_id,participant_role)
  values(v_conversation.id,v_conversation.tenant_id,p_assigned_user_id,'support')
  on conflict (conversation_id,user_id) do update
    set participant_role='support',left_at=null,updated_at=now();

  update public.chat_conversations
  set status=case when status in ('SUPPORT_PENDING','WAITING_USER','RESOLVED','CLOSED') then 'SUPPORT_ACTIVE' else status end,
      assigned_user_id=p_assigned_user_id,
      resolved_at=null,
      closed_at=null,
      auto_close_at=null,
      closed_by_user_id=null,
      close_reason=null,
      updated_at=now()
  where id=p_conversation_id
  returning * into v_conversation;

  perform private.chat_apply_sla(p_conversation_id);

  perform private.chat_log_ticket_event(
    p_conversation_id,
    case when v_old_assignee is null then 'assigned' else 'reassigned' end,
    jsonb_build_object('assigned_user_id',p_assigned_user_id,'previous_assignee_id',v_old_assignee),
    null,null,null,null,v_actor
  );

  insert into public.chat_inbox_notifications(
    user_id,tenant_id,conversation_id,message_id,notification_type,title,body
  ) values(
    p_assigned_user_id,v_conversation.tenant_id,v_conversation.id,null,'support_update',
    case when v_old_assignee is null then 'تم إسناد تذكرة دعم إليك' else 'تم إعادة إسناد تذكرة دعم إليك' end,
    coalesce(v_conversation.ticket_number,'محادثة دعم') || ' — ' || coalesce(v_conversation.subject,'بدون عنوان')
  );

  return v_assignment;
end;
$function$;

-- Captured staging SHA256 4dc32b82090f255c4387e76fd65ecb82d8cad0cbd44cb8eba86a8081b2e66445
CREATE OR REPLACE FUNCTION private.chat_release_support(p_conversation_id bigint)
 RETURNS chat_support_assignments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor bigint;
  v_assignment public.chat_support_assignments;
  v_conversation public.chat_conversations;
begin
  v_actor := private.chat_current_user_id();
  if v_actor is null then raise exception 'UNAUTHORIZED'; end if;
  if not private.powerhub_has_platform_capability('manageSupportChat') then raise exception 'FORBIDDEN'; end if;

  select * into v_conversation
  from public.chat_conversations
  where id=p_conversation_id;
  if not found then raise exception 'NOT_FOUND'; end if;
  if v_conversation.conversation_type <> 'support' then
    raise exception 'NOT_SUPPORT_CONVERSATION';
  end if;

  update public.chat_support_assignments
  set status='released',released_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and status in ('pending','active')
  returning * into v_assignment;

  if not found then raise exception 'NOT_FOUND'; end if;

  update public.chat_participants
  set left_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and participant_role='support' and left_at is null;

  update public.chat_conversations
  set assigned_user_id=null,
      status=case when status in ('SUPPORT_ACTIVE','WAITING_USER') then 'SUPPORT_PENDING' else status end,
      updated_at=now()
  where id=p_conversation_id
  returning * into v_conversation;

  perform private.chat_log_ticket_event(p_conversation_id,'released',jsonb_build_object('released_user_id',v_assignment.assigned_user_id),null,null,null,null,v_actor);
  return v_assignment;
end;
$function$;

-- Captured staging SHA256 d81bf447b86f9bd4a0b88d84ef49c132149cba43a7e5f56e7c2f64345a89612d
CREATE OR REPLACE FUNCTION private.chat_support_user_ids()
 RETURNS SETOF bigint
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select u.id
  from public.users u
  join private.platform_capability_policies p
    on p.platform_role = u.platform_role
   and p.capability = 'manageSupportChat'
   and p.is_allowed = true
  where u.account_status = 'active';
$function$;

-- Captured staging SHA256 2707c406e0099a5b9b09b8e7d226f8dbf15b364c7520217b556dd6447c248f80
CREATE OR REPLACE FUNCTION private.chat_transition_conversation(p_conversation_id bigint, p_next_status text)
 RETURNS chat_conversations
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id bigint;
  v_conversation public.chat_conversations;
  v_is_support boolean;
  v_is_participant boolean;
  v_old_status text;
  v_auto_close integer;
begin
  v_user_id := private.chat_current_user_id();
  if v_user_id is null then raise exception 'UNAUTHORIZED'; end if;

  select * into v_conversation
  from public.chat_conversations
  where id = p_conversation_id;

  if not found then raise exception 'NOT_FOUND'; end if;

  v_is_support := private.powerhub_has_platform_capability('manageSupportChat');

  if v_is_support and v_conversation.conversation_type <> 'support' then
    raise exception 'NOT_SUPPORT_CONVERSATION';
  end if;

  v_is_participant := exists(
    select 1
    from public.chat_participants cp
    join public.tenant_members tm
      on tm.tenant_id = v_conversation.tenant_id
     and tm.user_id = cp.user_id
    where cp.conversation_id = v_conversation.id
      and cp.user_id = v_user_id
      and cp.left_at is null
      and tm.is_active = true
      and tm.membership_status = 'active'
      and (tm.expires_at is null or tm.expires_at > now())
  );

  if not v_is_support and not v_is_participant then
    raise exception 'FORBIDDEN';
  end if;

  -- Enforce the entitlement for the conversation being mutated. The extra
  -- Support Chat check is required when a participant escalates an Assistant
  -- conversation into the Support Center, because the source conversation
  -- itself is governed by the Assistant entitlement.
  if not v_is_support
     and not private.chat_feature_enabled_for_tenant(
       v_conversation.tenant_id,
       v_conversation.conversation_type
     ) then
    raise exception 'CHAT_FEATURE_DISABLED' using errcode = 'P0001';
  end if;

  if not v_is_support
     and p_next_status in ('SUPPORT_PENDING', 'SUPPORT_ACTIVE')
     and not private.chat_feature_enabled_for_tenant(v_conversation.tenant_id, 'support') then
    raise exception 'CHAT_FEATURE_DISABLED' using errcode = 'P0001';
  end if;

  v_old_status := v_conversation.status;

  if v_is_support then
    if not (
      (v_conversation.status = 'SUPPORT_PENDING' and p_next_status = 'SUPPORT_ACTIVE') or
      (v_conversation.status = 'SUPPORT_ACTIVE' and p_next_status in ('WAITING_USER', 'RESOLVED', 'CLOSED')) or
      (v_conversation.status = 'WAITING_USER' and p_next_status in ('SUPPORT_ACTIVE', 'RESOLVED', 'CLOSED')) or
      (v_conversation.status = 'RESOLVED' and p_next_status in ('CLOSED', 'SUPPORT_ACTIVE')) or
      (v_conversation.status = 'CLOSED' and p_next_status = 'SUPPORT_ACTIVE')
    ) then
      raise exception 'INVALID_STATUS_TRANSITION';
    end if;
  else
    if not (
      (v_conversation.status = 'AI_ACTIVE' and p_next_status = 'SUPPORT_PENDING')
      or (v_conversation.status = 'WAITING_USER' and p_next_status = 'SUPPORT_ACTIVE')
      or (v_conversation.status = 'RESOLVED' and p_next_status = 'SUPPORT_ACTIVE')
    ) then
      raise exception 'INVALID_STATUS_TRANSITION';
    end if;
  end if;

  select auto_close_after_minutes
    into v_auto_close
  from public.chat_support_settings
  where id = true;

  update public.chat_conversations
  set status = p_next_status,
      resolved_at = case
        when p_next_status = 'RESOLVED' and resolved_at is null then now()
        when p_next_status = 'SUPPORT_ACTIVE' then null
        else resolved_at
      end,
      closed_at = case
        when p_next_status = 'CLOSED' then coalesce(closed_at, now())
        when p_next_status <> 'CLOSED' then null
        else closed_at
      end,
      auto_close_at = case
        when p_next_status = 'RESOLVED' then now() + (coalesce(v_auto_close, 2880) * interval '1 minute')
        when p_next_status = 'CLOSED' then null
        when p_next_status = 'SUPPORT_ACTIVE' then null
        else auto_close_at
      end,
      closed_by_user_id = case
        when p_next_status = 'CLOSED' then v_user_id
        when p_next_status <> 'CLOSED' then null
        else closed_by_user_id
      end,
      close_reason = case
        when p_next_status = 'CLOSED' then coalesce(close_reason, 'support_resolved')
        when p_next_status <> 'CLOSED' then null
        else close_reason
      end,
      reopened_at = case
        when p_next_status = 'SUPPORT_ACTIVE' and v_old_status in ('RESOLVED', 'CLOSED') then now()
        else reopened_at
      end,
      updated_at = now()
  where id = p_conversation_id
  returning * into v_conversation;

  if p_next_status in ('SUPPORT_ACTIVE', 'WAITING_USER') then
    perform private.chat_apply_sla(p_conversation_id);
  end if;

  perform private.chat_log_ticket_event(
    p_conversation_id,
    case
      when p_next_status = 'RESOLVED' then 'resolved'
      when p_next_status = 'CLOSED' then 'closed'
      when p_next_status = 'SUPPORT_ACTIVE' and v_old_status in ('RESOLVED', 'CLOSED') then 'reopened'
      else 'status_changed'
    end,
    jsonb_build_object('status', p_next_status),
    v_old_status,
    p_next_status,
    null,
    null,
    v_user_id
  );

  return v_conversation;
end;
$function$;

CREATE FUNCTION private.fixture_expect_assignment_unique(p_id bigint,p_user bigint) RETURNS text LANGUAGE plpgsql AS $fixture$
BEGIN
 BEGIN PERFORM private.chat_assign_support(p_id,p_user);
 EXCEPTION WHEN unique_violation THEN RETURN 'unique_conflict'; END;
 RAISE EXCEPTION 'expected historical unique violation';
END $fixture$;
DO $verify$ DECLARE a public.chat_support_assignments; b public.chat_support_assignments;
BEGIN
 a:=private.chat_assign_support(301,10); b:=private.chat_assign_support(301,10);
 IF a.id=b.id OR (SELECT count(*) FROM public.chat_support_assignments WHERE conversation_id=301)<>2 OR (SELECT count(*) FROM public.chat_inbox_notifications WHERE conversation_id=301)<>2 THEN RAISE EXCEPTION 'expected historical repeated effects not reproduced'; END IF;
END $verify$;
COMMIT;
SELECT 'PR359_CHAT_ASSIGNMENT_REPEAT_EFFECTS_CHARACTERIZED';
ASSIGNMENT_SETUP_SQL

assignment_pair() {
 local first="$1" second="$2" finish="$3" blocked=0 n
 coproc WRITER { run_sql 2>"$tmp/a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_assignment_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$first" >&"$a_in"
 IFS= read -r -t 20 assignment_a <&"$a_out"
 [[ -n "$assignment_a" ]] || exit 1
 {
 printf '%s\n' "SET application_name='pr359_assignment_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$second" 'COMMIT;'
 } | run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_assignment_b' AND a.application_name='pr359_assignment_a' AND b.wait_event_type='Lock';
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/a.err" "$tmp/b.err" >&2; exit 1; }
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/a.err" >&2; exit 1; fi
 a_pid=''
 if ! wait "$b_pid"; then cat "$tmp/b.err" >&2; exit 1; fi
 b_pid=''
 assignment_b="$(cat "$tmp/b.out")"
}
assert_assignment_sql() {
 local check="$1"
 [[ "$(printf '%s\n' "$check" | run_sql)" == t ]] || { echo "assignment invariant failed: $check" >&2; exit 1; }
}

assignment_pair "SELECT (private.chat_assign_support(302,10)).id;" "SELECT private.fixture_expect_assignment_unique(302,11);" COMMIT
[[ "$assignment_b" == unique_conflict ]]
assert_assignment_sql "SELECT (SELECT count(*) FROM public.chat_support_assignments WHERE conversation_id=302)=1 AND EXISTS(SELECT 1 FROM public.chat_conversations WHERE id=302 AND assigned_user_id=10) AND (SELECT count(*) FROM public.chat_inbox_notifications WHERE conversation_id=302)=1;"
echo PR359_CHAT_ASSIGNMENT_UNIQUE_RACE_CHARACTERIZED

assignment_pair "SELECT (private.chat_transition_conversation(303,'RESOLVED')).status;" "SELECT (private.chat_transition_conversation(303,'WAITING_USER')).status;" COMMIT
[[ "$assignment_a" == RESOLVED && "$assignment_b" == WAITING_USER ]]
assert_assignment_sql "SELECT EXISTS(SELECT 1 FROM public.chat_conversations WHERE id=303 AND status='WAITING_USER' AND resolved_at IS NOT NULL AND auto_close_at IS NOT NULL);"
echo PR359_CHAT_STALE_TRANSITION_CHARACTERIZED

run_sql <<'ASSIGNMENT_CANDIDATE_SQL'
BEGIN;
-- Candidate derived from 6f5e61b10bf8f1a38368e1d5b7c5fb5f1c1fd7a111752e6d253bec08583d67e5
CREATE OR REPLACE FUNCTION private.chat_assign_support(p_conversation_id bigint, p_assigned_user_id bigint)
 RETURNS chat_support_assignments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor bigint;
  v_conversation public.chat_conversations;
  v_old_assignee bigint;
  v_assignment public.chat_support_assignments;
begin
  v_actor := private.chat_current_user_id();
  if v_actor is null then raise exception 'UNAUTHORIZED'; end if;
  if not private.powerhub_has_platform_capability('manageSupportChat') then raise exception 'FORBIDDEN'; end if;

  select * into v_conversation from public.chat_conversations where id=p_conversation_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if not private.powerhub_has_platform_capability('manageSupportChat') then raise exception 'FORBIDDEN'; end if;
  if v_conversation.conversation_type <> 'support' then raise exception 'NOT_SUPPORT_CONVERSATION'; end if;
  if not exists(select 1 from private.chat_support_user_ids() support_user_id where support_user_id=p_assigned_user_id) then raise exception 'INVALID_SUPPORT_ASSIGNEE'; end if;

  -- Proposed same-active-assignee no-op; not general request idempotency.
  select * into v_assignment from public.chat_support_assignments
  where conversation_id=p_conversation_id and tenant_id=v_conversation.tenant_id and status='active' and assigned_user_id=p_assigned_user_id;
  if found and v_conversation.assigned_user_id=p_assigned_user_id and v_conversation.status='SUPPORT_ACTIVE'
     and v_conversation.resolved_at is null and v_conversation.closed_at is null and v_conversation.auto_close_at is null
     and v_conversation.closed_by_user_id is null and v_conversation.close_reason is null
     and (select count(*) from public.chat_participants where conversation_id=p_conversation_id and participant_role='support' and left_at is null)=1
     and exists(select 1 from public.chat_participants where conversation_id=p_conversation_id and tenant_id=v_conversation.tenant_id and user_id=p_assigned_user_id and participant_role='support' and left_at is null)
  then return v_assignment; end if;
  select assigned_user_id into v_old_assignee
  from public.chat_support_assignments
  where conversation_id=p_conversation_id and status in ('pending','active')
  order by assigned_at desc
  limit 1;

  update public.chat_support_assignments
  set status='released',released_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and status in ('pending','active');

  update public.chat_participants
  set left_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and participant_role='support' and left_at is null;

  insert into public.chat_support_assignments(
    conversation_id,tenant_id,assigned_user_id,assigned_by_user_id,status,assigned_at,accepted_at
  ) values (
    v_conversation.id,v_conversation.tenant_id,p_assigned_user_id,v_actor,'active',now(),now()
  )
  returning * into v_assignment;

  insert into public.chat_participants(conversation_id,tenant_id,user_id,participant_role)
  values(v_conversation.id,v_conversation.tenant_id,p_assigned_user_id,'support')
  on conflict (conversation_id,user_id) do update
    set participant_role='support',left_at=null,updated_at=now();

  update public.chat_conversations
  set status=case when status in ('SUPPORT_PENDING','WAITING_USER','RESOLVED','CLOSED') then 'SUPPORT_ACTIVE' else status end,
      assigned_user_id=p_assigned_user_id,
      resolved_at=null,
      closed_at=null,
      auto_close_at=null,
      closed_by_user_id=null,
      close_reason=null,
      updated_at=now()
  where id=p_conversation_id
  returning * into v_conversation;

  perform private.chat_apply_sla(p_conversation_id);

  perform private.chat_log_ticket_event(
    p_conversation_id,
    case when v_old_assignee is null then 'assigned' else 'reassigned' end,
    jsonb_build_object('assigned_user_id',p_assigned_user_id,'previous_assignee_id',v_old_assignee),
    null,null,null,null,v_actor
  );

  insert into public.chat_inbox_notifications(
    user_id,tenant_id,conversation_id,message_id,notification_type,title,body
  ) values(
    p_assigned_user_id,v_conversation.tenant_id,v_conversation.id,null,'support_update',
    case when v_old_assignee is null then 'تم إسناد تذكرة دعم إليك' else 'تم إعادة إسناد تذكرة دعم إليك' end,
    coalesce(v_conversation.ticket_number,'محادثة دعم') || ' — ' || coalesce(v_conversation.subject,'بدون عنوان')
  );

  return v_assignment;
end;
$function$;

-- Candidate derived from 4dc32b82090f255c4387e76fd65ecb82d8cad0cbd44cb8eba86a8081b2e66445
CREATE OR REPLACE FUNCTION private.chat_release_support(p_conversation_id bigint)
 RETURNS chat_support_assignments
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor bigint;
  v_assignment public.chat_support_assignments;
  v_conversation public.chat_conversations;
begin
  v_actor := private.chat_current_user_id();
  if v_actor is null then raise exception 'UNAUTHORIZED'; end if;
  if not private.powerhub_has_platform_capability('manageSupportChat') then raise exception 'FORBIDDEN'; end if;

  select * into v_conversation
  from public.chat_conversations
  where id=p_conversation_id for update;
  if not found then raise exception 'NOT_FOUND'; end if;
  if not private.powerhub_has_platform_capability('manageSupportChat') then raise exception 'FORBIDDEN'; end if;
  if v_conversation.conversation_type <> 'support' then
    raise exception 'NOT_SUPPORT_CONVERSATION';
  end if;

  update public.chat_support_assignments
  set status='released',released_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and status in ('pending','active')
  returning * into v_assignment;

  if not found then raise exception 'NOT_FOUND'; end if;

  update public.chat_participants
  set left_at=now(),updated_at=now()
  where conversation_id=p_conversation_id and participant_role='support' and left_at is null;

  update public.chat_conversations
  set assigned_user_id=null,
      status=case when status in ('SUPPORT_ACTIVE','WAITING_USER') then 'SUPPORT_PENDING' else status end,
      updated_at=now()
  where id=p_conversation_id
  returning * into v_conversation;

  perform private.chat_log_ticket_event(p_conversation_id,'released',jsonb_build_object('released_user_id',v_assignment.assigned_user_id),null,null,null,null,v_actor);
  return v_assignment;
end;
$function$;

-- Candidate derived from 2707c406e0099a5b9b09b8e7d226f8dbf15b364c7520217b556dd6447c248f80
CREATE OR REPLACE FUNCTION private.chat_transition_conversation(p_conversation_id bigint, p_next_status text)
 RETURNS chat_conversations
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id bigint;
  v_conversation public.chat_conversations;
  v_is_support boolean;
  v_is_participant boolean;
  v_old_status text;
  v_auto_close integer;
begin
  v_user_id := private.chat_current_user_id();
  if v_user_id is null then raise exception 'UNAUTHORIZED'; end if;

  select * into v_conversation
  from public.chat_conversations
  where id = p_conversation_id for update;

  if not found then raise exception 'NOT_FOUND'; end if;

  v_is_support := private.powerhub_has_platform_capability('manageSupportChat');

  if v_is_support and v_conversation.conversation_type <> 'support' then
    raise exception 'NOT_SUPPORT_CONVERSATION';
  end if;

  v_is_participant := exists(
    select 1
    from public.chat_participants cp
    join public.tenant_members tm
      on tm.tenant_id = v_conversation.tenant_id
     and tm.user_id = cp.user_id
    where cp.conversation_id = v_conversation.id
      and cp.user_id = v_user_id
      and cp.left_at is null
      and tm.is_active = true
      and tm.membership_status = 'active'
      and (tm.expires_at is null or tm.expires_at > now())
  );

  if not v_is_support and not v_is_participant then
    raise exception 'FORBIDDEN';
  end if;

  -- Enforce the entitlement for the conversation being mutated. The extra
  -- Support Chat check is required when a participant escalates an Assistant
  -- conversation into the Support Center, because the source conversation
  -- itself is governed by the Assistant entitlement.
  if not v_is_support
     and not private.chat_feature_enabled_for_tenant(
       v_conversation.tenant_id,
       v_conversation.conversation_type
     ) then
    raise exception 'CHAT_FEATURE_DISABLED' using errcode = 'P0001';
  end if;

  if not v_is_support
     and p_next_status in ('SUPPORT_PENDING', 'SUPPORT_ACTIVE')
     and not private.chat_feature_enabled_for_tenant(v_conversation.tenant_id, 'support') then
    raise exception 'CHAT_FEATURE_DISABLED' using errcode = 'P0001';
  end if;

  v_old_status := v_conversation.status;

  if v_is_support then
    if not (
      (v_conversation.status = 'SUPPORT_PENDING' and p_next_status = 'SUPPORT_ACTIVE') or
      (v_conversation.status = 'SUPPORT_ACTIVE' and p_next_status in ('WAITING_USER', 'RESOLVED', 'CLOSED')) or
      (v_conversation.status = 'WAITING_USER' and p_next_status in ('SUPPORT_ACTIVE', 'RESOLVED', 'CLOSED')) or
      (v_conversation.status = 'RESOLVED' and p_next_status in ('CLOSED', 'SUPPORT_ACTIVE')) or
      (v_conversation.status = 'CLOSED' and p_next_status = 'SUPPORT_ACTIVE')
    ) then
      raise exception 'INVALID_STATUS_TRANSITION';
    end if;
  else
    if not (
      (v_conversation.status = 'AI_ACTIVE' and p_next_status = 'SUPPORT_PENDING')
      or (v_conversation.status = 'WAITING_USER' and p_next_status = 'SUPPORT_ACTIVE')
      or (v_conversation.status = 'RESOLVED' and p_next_status = 'SUPPORT_ACTIVE')
    ) then
      raise exception 'INVALID_STATUS_TRANSITION';
    end if;
  end if;

  select auto_close_after_minutes
    into v_auto_close
  from public.chat_support_settings
  where id = true;

  update public.chat_conversations
  set status = p_next_status,
      resolved_at = case
        when p_next_status = 'RESOLVED' and resolved_at is null then now()
        when p_next_status = 'SUPPORT_ACTIVE' then null
        else resolved_at
      end,
      closed_at = case
        when p_next_status = 'CLOSED' then coalesce(closed_at, now())
        when p_next_status <> 'CLOSED' then null
        else closed_at
      end,
      auto_close_at = case
        when p_next_status = 'RESOLVED' then now() + (coalesce(v_auto_close, 2880) * interval '1 minute')
        when p_next_status = 'CLOSED' then null
        when p_next_status = 'SUPPORT_ACTIVE' then null
        else auto_close_at
      end,
      closed_by_user_id = case
        when p_next_status = 'CLOSED' then v_user_id
        when p_next_status <> 'CLOSED' then null
        else closed_by_user_id
      end,
      close_reason = case
        when p_next_status = 'CLOSED' then coalesce(close_reason, 'support_resolved')
        when p_next_status <> 'CLOSED' then null
        else close_reason
      end,
      reopened_at = case
        when p_next_status = 'SUPPORT_ACTIVE' and v_old_status in ('RESOLVED', 'CLOSED') then now()
        else reopened_at
      end,
      updated_at = now()
  where id = p_conversation_id
  returning * into v_conversation;

  if p_next_status in ('SUPPORT_ACTIVE', 'WAITING_USER') then
    perform private.chat_apply_sla(p_conversation_id);
  end if;

  perform private.chat_log_ticket_event(
    p_conversation_id,
    case
      when p_next_status = 'RESOLVED' then 'resolved'
      when p_next_status = 'CLOSED' then 'closed'
      when p_next_status = 'SUPPORT_ACTIVE' and v_old_status in ('RESOLVED', 'CLOSED') then 'reopened'
      else 'status_changed'
    end,
    jsonb_build_object('status', p_next_status),
    v_old_status,
    p_next_status,
    null,
    null,
    v_user_id
  );

  return v_conversation;
end;
$function$;
COMMIT;
ASSIGNMENT_CANDIDATE_SQL

assignment_pair "SELECT (private.chat_assign_support(304,10)).id;" "SELECT (private.chat_assign_support(304,10)).id;" COMMIT
[[ "$assignment_a" == "$assignment_b" ]]
assert_assignment_sql "SELECT (SELECT count(*) FROM public.chat_support_assignments WHERE conversation_id=304)=1 AND (SELECT count(*) FROM public.chat_inbox_notifications WHERE conversation_id=304)=1 AND (SELECT count(*) FROM private.fixture_effects WHERE conversation_id=304)=2 AND (SELECT count(*) FROM public.chat_participants WHERE conversation_id=304 AND user_id=10 AND left_at IS NULL)=1;"
echo PR359_CHAT_ASSIGNMENT_SAME_ASSIGNEE_CANDIDATE_PASS

assignment_pair "SELECT (private.chat_assign_support(305,10)).id;" "SELECT (private.chat_assign_support(305,11)).id;" COMMIT
[[ "$assignment_a" != "$assignment_b" ]]
assert_assignment_sql "SELECT (SELECT count(*) FROM public.chat_support_assignments WHERE conversation_id=305)=2 AND EXISTS(SELECT 1 FROM public.chat_support_assignments WHERE conversation_id=305 AND status='released' AND assigned_user_id=10) AND EXISTS(SELECT 1 FROM public.chat_support_assignments WHERE conversation_id=305 AND status='active' AND assigned_user_id=11) AND EXISTS(SELECT 1 FROM public.chat_conversations WHERE id=305 AND assigned_user_id=11) AND (SELECT count(*) FROM public.chat_participants WHERE conversation_id=305 AND left_at IS NULL)=1 AND EXISTS(SELECT 1 FROM public.chat_participants WHERE conversation_id=305 AND left_at IS NULL AND user_id=11) AND (SELECT count(*) FROM public.chat_inbox_notifications WHERE conversation_id=305)=2;"
echo PR359_CHAT_ASSIGNMENT_DIFFERENT_ASSIGNEE_CANDIDATE_PASS

assignment_pair "SELECT (private.chat_assign_support(306,10)).id;" "SELECT (private.chat_release_support(306)).id;" COMMIT
[[ "$assignment_a" == "$assignment_b" ]]
assert_assignment_sql "SELECT NOT EXISTS(SELECT 1 FROM public.chat_support_assignments WHERE conversation_id=306 AND status IN ('pending','active')) AND NOT EXISTS(SELECT 1 FROM public.chat_participants WHERE conversation_id=306 AND left_at IS NULL) AND EXISTS(SELECT 1 FROM public.chat_conversations WHERE id=306 AND assigned_user_id IS NULL AND status='SUPPORT_PENDING') AND (SELECT count(*) FROM private.fixture_effects WHERE conversation_id=306 AND kind='released')=1;"
echo PR359_CHAT_ASSIGNMENT_RELEASE_CANDIDATE_PASS

assignment_pair "SELECT (private.chat_assign_support(307,10)).id;" "SELECT (private.chat_assign_support(307,11)).id;" ROLLBACK
[[ "$assignment_a" != "$assignment_b" ]]
assert_assignment_sql "SELECT (SELECT count(*) FROM public.chat_support_assignments WHERE conversation_id=307)=1 AND EXISTS(SELECT 1 FROM public.chat_support_assignments WHERE conversation_id=307 AND assigned_user_id=11 AND status='active') AND (SELECT count(*) FROM public.chat_inbox_notifications WHERE conversation_id=307)=1 AND (SELECT count(*) FROM private.fixture_effects WHERE conversation_id=307)=2 AND NOT EXISTS(SELECT 1 FROM public.chat_participants WHERE conversation_id=307 AND user_id=10);"
echo PR359_CHAT_ASSIGNMENT_ROLLBACK_CANDIDATE_PASS

assignment_pair "SELECT (private.chat_transition_conversation(308,'RESOLVED')).status;" "DO \$v\$ BEGIN PERFORM private.fixture_expect_error('SELECT private.chat_transition_conversation(308,''WAITING_USER'')','INVALID_STATUS_TRANSITION'); END \$v\$; SELECT 'rejected';" COMMIT
[[ "$assignment_a" == RESOLVED && "$assignment_b" == rejected ]]
assert_assignment_sql "SELECT EXISTS(SELECT 1 FROM public.chat_conversations WHERE id=308 AND status='RESOLVED' AND resolved_at IS NOT NULL AND auto_close_at IS NOT NULL) AND (SELECT count(*) FROM private.fixture_effects WHERE conversation_id=308 AND kind='resolved')=1 AND (SELECT count(*) FROM private.fixture_effects WHERE conversation_id=308)=1;"
echo PR359_CHAT_TRANSITION_STALE_STATUS_CANDIDATE_PASS

assignment_pair "SELECT (private.chat_assign_support(309,10)).id;" "SELECT (private.chat_send_internal_note(309,'assignment mixed','00000000-0000-4000-8000-000000000031')).id;" COMMIT
assert_assignment_sql "SELECT (SELECT count(*) FROM public.chat_messages WHERE conversation_id=309 AND visibility='internal' AND client_message_id='00000000-0000-4000-8000-000000000031')=1 AND EXISTS(SELECT 1 FROM public.chat_conversations WHERE id=309 AND assigned_user_id=10 AND status='SUPPORT_ACTIVE') AND (SELECT count(*) FROM private.fixture_effects WHERE conversation_id=309)=3;"
run_sql <<'SQL'
DO $verify$ BEGIN
 PERFORM private.fixture_expect_error('SELECT private.chat_assign_support(309,12)','INVALID_SUPPORT_ASSIGNEE');
 PERFORM set_config('fixture.actor','20',true);
 PERFORM private.fixture_expect_error('SELECT private.chat_assign_support(309,11)','FORBIDDEN');
 PERFORM private.fixture_expect_error('SELECT private.chat_release_support(309)','FORBIDDEN');
 IF (SELECT count(*) FROM public.chat_support_assignments WHERE conversation_id=309)<>1 OR (SELECT count(*) FROM public.chat_inbox_notifications WHERE conversation_id=309)<>1 THEN RAISE EXCEPTION 'rejected assignment changed fixture state'; END IF;
END $verify$;
SQL
echo PR359_CHAT_ASSIGNMENT_SEND_AND_ELIGIBILITY_CANDIDATE_PASS
echo PR359_CHAT_ASSIGNMENT_FIXTURE_ONLY_NO_HOSTED_AUTHORIZATION
