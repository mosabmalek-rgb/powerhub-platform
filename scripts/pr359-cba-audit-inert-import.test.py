import hashlib
import runpy
import unittest
from pathlib import Path

AUDIT = runpy.run_path(str(Path(__file__).with_name("pr359-cba-audit-inert-import.py")))
census = AUDIT["census"]
prelude = ("".join(f"{s};\n" for s in sorted(AUDIT["STMT_SETTINGS"]))
           + "SELECT pg_catalog.set_config('search_path', '', false);\n")


def fixture(body):
    a = ("\\restrict SyntheticKey\n" + prelude + body + "\n\\unrestrict SyntheticKey\n").encode()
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


if __name__ == "__main__":
    unittest.main()
