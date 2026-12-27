"""Independent readers against a synthetic local PostgreSQL seal. Never a migration."""
from pathlib import Path
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor, TimeoutError

if len(sys.argv) < 3 or sys.argv[1] != "--":
    raise SystemExit("Pass the disposable psql command after --.")

psql = sys.argv[2:]
fixture = Path(__file__).with_name("pr359-cba-clean-epoch-boundary-fixture.sql")
guard = """SET statement_timeout = '5s'; SET lock_timeout = '4s';
DO $$ BEGIN
 IF current_database() <> 'ph_cba_epoch_fixture'
 OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1' THEN
  RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_DATABASE_REQUIRED';
 END IF;
END $$;
"""
check = "SELECT cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('b',40),repeat('d',64));"
runtime = "SET ROLE cba_epoch_fixture_runtime;\n"
activate = "UPDATE cba_epoch_fixture.seal SET mode='clean' WHERE singleton AND mode='prepared' RETURNING mode;"
install = fixture.read_text(encoding="utf-8")

def once(sql, *, arguments=()):
    return subprocess.run(
        [*psql, *arguments], input=guard+sql, text=True, stdout=subprocess.PIPE,
        timeout=15, check=True
    ).stdout.strip()

def expect(actual, expected):
    if actual != expected:
        raise RuntimeError(f"Unexpected fixture result: {actual!r}; expected {expected!r}")

def issue(pool, child, sql, result=None):
    child.stdin.write(sql+"\n")
    child.stdin.flush()
    if result is not None:
        try:
            actual = pool.submit(child.stdout.readline).result(timeout=8).strip()
        except TimeoutError as exc:
            child.kill()
            raise RuntimeError("Timed out waiting for an independent PostgreSQL session") from exc
        expect(actual, result)

once(install, arguments=("-v", "commit_prepared_for_visibility_fixture=1"))
children = []
try:
    with ThreadPoolExecutor(max_workers=1) as pool:
        for _ in range(3):
            child = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            children.append(child)
            issue(pool, child, guard)
        installer, old_snapshot, current_reader = children
        issue(pool, old_snapshot, runtime+"BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"+check, "f")
        issue(pool, current_reader, runtime+check, "f")

        # A prepared seal is not visible as clean while a failed install is open,
        # and remains prepared after the install transaction is rolled back.
        issue(pool, installer, "BEGIN;\n"+activate, "clean")
        issue(pool, current_reader, check, "f")
        issue(pool, installer, "ROLLBACK; SELECT 'rolled back';", "rolled back")
        issue(pool, current_reader, check, "f")

        issue(pool, installer, "BEGIN;\n"+activate, "clean")
        issue(pool, current_reader, check, "f")
        issue(pool, installer, "COMMIT; SELECT 'committed';", "committed")
        issue(pool, current_reader, check, "t")
        # A transaction started before commit must not infer readiness from the
        # new tuple until it has ended and acquired a new snapshot.
        issue(pool, old_snapshot, check, "f")
        issue(pool, old_snapshot, "COMMIT;\n"+check, "t")
        expect(once(runtime+check), "t")
        expect(once(runtime+check.replace("repeat('b',40)", "repeat('e',40)")), "f")
finally:
    for child in children:
        child.stdin.close()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
        child.stdout.close()
    once("BEGIN; DROP SCHEMA cba_epoch_fixture CASCADE; "
         "DROP ROLE cba_epoch_fixture_runtime,cba_epoch_fixture_browser; COMMIT;")
expect(once("SELECT to_regnamespace('cba_epoch_fixture') IS NULL AND NOT EXISTS ("
            "SELECT FROM pg_roles WHERE rolname IN ('cba_epoch_fixture_runtime','cba_epoch_fixture_browser'));"), "t")
print("CB_A_CLEAN_EPOCH_VISIBILITY_PASS prepared_denied=true rollback_denied=true "
      "post_commit_only=true stale_snapshot_denied=true wrong_revision_denied=true hosted_install=false")
