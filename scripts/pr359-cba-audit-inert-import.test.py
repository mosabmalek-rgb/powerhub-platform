import hashlib
import runpy
import unittest
from pathlib import Path

AUDIT = runpy.run_path(str(Path(__file__).with_name("pr359-cba-audit-inert-import.py")))
census = AUDIT["census"]
prelude = ("".join(f"{s};\n" for s in sorted(AUDIT["STMT_SETTINGS"]))
           + "SELECT pg_catalog.set_config('search_path', '', false);\n")


def sample(body):
    return ("\\restrict SyntheticKey\n" + prelude + body + "\n\\unrestrict SyntheticKey\n").encode()


def fixture(body):
    a = sample(body)
    return census(a, hashlib.sha256(a).hexdigest())


def rollback_sample(body):
    header = ("--\n-- PostgreSQL database dump\n--\n\n\\restrict SyntheticKey\n\n"
              "-- Dumped from database version 17.12\n-- Dumped by pg_dump version 17.12\n\n")
    first = [f"SET {name} = 0" for name, _ in AUDIT["ROLLBACK_TIMEOUTS"]]
    settings = first + sorted(AUDIT["STMT_SETTINGS"] - set(first))
    return (header + "".join(s + ";\n" for s in settings)
            + "SELECT pg_catalog.set_config('search_path', '', false);\n"
            + body + "\n\\unrestrict SyntheticKey\n").encode()


class TestInertImport(unittest.TestCase):
    def test_function_body_is_defined_not_invoked(self):
        result = fixture("CREATE FUNCTION public.f() RETURNS integer LANGUAGE sql AS $sql$SELECT 1; SELECT 2;$sql$;")
        self.assertEqual(result["counts"]["create_function"], 1)
        self.assertFalse(result["hosted_import_authorized"])

    def test_reject_non_archive_execution(self):
        for stmt in [
            "SELECT 1;",
            "INSERT INTO public.example VALUES (1);",
            "CREATE TABLE public.example AS SELECT 1;",
            "ALTER SYSTEM SET statement_timeout=0;",
            "CREATE EXTENSION pg_cron;",
            "CREATE EVENT TRIGGER e ON ddl_command_end EXECUTE FUNCTION public.example();",
            "CREATE TRIGGER example AFTER INSERT ON public.example FOR EACH ROW EXECUTE FUNCTION net.example();",
            "ALTER TABLE public.example DROP COLUMN data;",
            "\\echo unexpected",
        ]:
            with self.subTest(stmt=stmt), self.assertRaises(ValueError):
                fixture(stmt)

    def test_independent_checksum_required(self):
        a = b"not authenticated"
        with self.assertRaisesRegex(ValueError,"checksum"):
            census(a,"0"*64)


    def test_repaired_frame_accepts_reviewed_body_change(self):
        base = sample("CREATE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$SELECT 1;$$;")
        repaired = sample("CREATE FUNCTION public.f() RETURNS int LANGUAGE sql AS $$SELECT 2;$$;")
        result = AUDIT["compare_repaired_frame"](base, hashlib.sha256(base).hexdigest(),
                                                repaired, hashlib.sha256(repaired).hexdigest())
        self.assertTrue(result["ordered_classes_equal"])
        self.assertFalse(result["release_authorized"])

    def test_repaired_frame_refuses_new_reordered_or_unverified_commands(self):
        statements = ("CREATE TABLE public.t (x int);", "CREATE SEQUENCE public.s;")
        base = sample(" ".join(statements))
        check = AUDIT["compare_repaired_frame"]
        for repaired, expected in [
            (sample(" ".join(reversed(statements))), "frame differs"),
            (sample(" ".join(statements) + " CREATE SEQUENCE public.extra;"), "frame differs"),
            (sample("INSERT INTO public.t VALUES (1);"), "unexpected top-level command"),
        ]:
            with self.subTest(repaired=repaired), self.assertRaisesRegex(ValueError, expected):
                check(base, hashlib.sha256(base).hexdigest(), repaired, hashlib.sha256(repaired).hexdigest())
        with self.assertRaisesRegex(ValueError, "checksum"):
            check(base, hashlib.sha256(base).hexdigest(), base, "0"*64)

    def test_bounded_rollback_changes_only_exact_prelude(self):
        body = "CREATE FUNCTION public.f() RETURNS void LANGUAGE sql AS $sql$\nSET statement_timeout = 0;\n$sql$;"
        src = rollback_sample(body)
        bounded, report = AUDIT["bounded_rollback_draft"](src, hashlib.sha256(src).hexdigest())
        self.assertIn(body.encode(), bounded)
        self.assertTrue(report["only_four_prelude_settings_changed"])
        self.assertFalse(report["hosted_import_authorized"])
        self.assertFalse(report["release_authorized"])
        self.assertEqual(report["bounded_sha256"], hashlib.sha256(bounded).hexdigest())
        for name, value in AUDIT["ROLLBACK_TIMEOUTS"]:
            self.assertIn(f"SET {name} = '{value}';\n".encode(), bounded)

    def test_bounded_rollback_rejects_different_or_unsafe_top_level_stream(self):
        src = rollback_sample("CREATE TABLE public.a (x int);")
        variants = [src.replace(b"17.12", b"17.11", 1),
                    src.replace(b"SET statement_timeout = 0;\nSET lock_timeout = 0;",
                                b"SET lock_timeout = 0;\nSET statement_timeout = 0;"),
                    src.replace(b"CREATE TABLE", b"COMMIT;\nCREATE TABLE"),
                    src.replace(b"SET lock_timeout = 0;", b"SET statement_timeout = 0;")]
        for altered in variants:
            with self.subTest(altered=altered[:100]), self.assertRaises(ValueError):
                AUDIT["bounded_rollback_draft"](altered, hashlib.sha256(altered).hexdigest())
        with self.assertRaisesRegex(ValueError, "checksum"):
            AUDIT["bounded_rollback_draft"](src, "0"*64)


if __name__ == "__main__":
    unittest.main()
