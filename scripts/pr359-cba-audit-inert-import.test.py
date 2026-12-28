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


if __name__ == "__main__":
    unittest.main()
