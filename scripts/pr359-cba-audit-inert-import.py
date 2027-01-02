"""Fail-closed, source-only census of the exact independently restored pg_dump.
This is not a PostgreSQL validator, a substitute for provider event-trigger
review, or permission to import. Never sends input to PostgreSQL.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re

DOLLAR = re.compile(r"\$(?:[A-Za-z_][A-Za-z_\d]*)?\$")
WORD = re.compile(r"[A-Za-z_][A-Za-z_0-9$]*")
RESTRICT = re.compile(r"\\(unrestrict|restrict) ([A-Za-z0-9]+)[ \t]*(?:\n|$)")
SETTINGS = {
    "statement_timeout": "0", "lock_timeout": "0", "idle_in_transaction_session_timeout": "0",
    "transaction_timeout": "0", "client_encoding": "'UTF8'", "standard_conforming_strings": "on",
    "check_function_bodies": "false", "xmloption": "content", "client_min_messages": "warning",
    "row_security": "on", "default_tablespace": "''", "default_table_access_method": "heap",
}
STMT_SETTINGS = {f"SET {k} = {v}" for k, v in SETTINGS.items()}
STRUCTURES = {"schema", "table", "sequence", "function", "index", "trigger", "policy"}


def tokenize(sql):
    """Split only at outer semicolons; retain identifiers but mask literal/body values."""
    buf, pos, controls = [], 0, []
    while pos < len(sql):
        ch = sql[pos]
        if ch.isspace():
            pos += 1
            continue
        if sql.startswith("--", pos):
            end = sql.find("\n", pos)
            pos = len(sql) if end < 0 else end + 1
            continue
        if sql.startswith("/*", pos):
            raise ValueError("unexpected block comment in reviewed dump format")
        if ch == "\\":
            m = RESTRICT.match(sql, pos)
            if buf or not m or (pos and sql[pos-1] != "\n"):
                raise ValueError("unexpected psql meta-command")
            controls.append(m.groups())
            if len(controls) == 1 and controls[0][0] != "restrict":
                raise ValueError("restriction header missing")
            if len(controls) > 2 or (len(controls) == 2 and controls[1] != ("unrestrict", controls[0][1])):
                raise ValueError("restriction footer mismatch")
            pos = m.end()
            continue
        if len(controls) != 1:
            raise ValueError("SQL outside paired restriction envelope")
        if ch == ";":
            if not buf:
                raise ValueError("unexpected empty top-level statement")
            yield buf
            buf = []
            pos += 1
            continue
        if ch == "$" and (m := DOLLAR.match(sql, pos)):
            end = sql.find(m[0], m.end())
            if end < 0:
                raise ValueError("unterminated dollar-quoted body")
            buf.append(("literal", "<body>"))
            pos = end+len(m[0])
            continue
        escaped = ch in "eE" and sql[pos+1:pos+2] == "'"
        if ch in "'\"" or escaped:
            start = pos
            if escaped:
                pos += 1
            delim = sql[pos]
            pos += 1
            while pos < len(sql):
                if escaped and sql[pos] == "\\":
                    pos += 2
                elif sql[pos] == delim:
                    pos += 1
                    if pos < len(sql) and sql[pos] == delim:
                        pos += 1
                    else:
                        break
                else:
                    pos += 1
            else:
                raise ValueError("unterminated quoted value")
            raw = sql[start:pos]
            if delim == '"':
                buf.append(("identifier", raw[1:-1].replace('""','"')))
            else:
                buf.append(("string", raw))
            continue
        m = WORD.match(sql, pos)
        if m:
            buf.append(("identifier", m[0]))
            pos = m.end()
        else:
            buf.append(("symbol", ch))
            pos += 1
    if buf or len(controls) != 2:
        raise ValueError("unfinished dump or missing restriction footer")


def classify(tokens):
    words = [v.lower() for k,v in tokens if k == "identifier"]
    if len(words) < 2:
        raise ValueError("unexpected statement")
    if words[0] == "set":
        rendered = " ".join(v for _,v in tokens)
        if rendered not in STMT_SETTINGS:
            raise ValueError("non-reviewed SET")
        return "set"
    if words[0] == "select":
        if [v for _,v in tokens] != ["SELECT","pg_catalog",".","set_config","(","'search_path'",",","''",",","false",")"]:
            raise ValueError("non-reviewed top-level SELECT")
        return "disposable_dump_search_path"
    if any(tokens[i][0]=="identifier" and tokens[i][1].lower() in {"cron","net"} and tokens[i+1]==("symbol",".")
           for i in range(len(tokens)-1)):
        raise ValueError("top-level dependency targets worker schema")
    if words[0] in {"grant","revoke"}:
        if "on" not in words or not ({"function","table","schema","sequence"}&set(words)):
            raise ValueError("non-reviewed grant form")
        return words[0]
    if words[0]=="alter":
        if words[1:3]==["default","privileges"] and "on" in words:
            return "alter_default_privileges"
        if words==["alter","schema","public","owner","to","pg_database_owner"]:
            return "alter_schema_owner"
        if words[1] in {"schema","table","sequence","function"} and words[-3:]==["owner","to","postgres"]:
            return "alter_"+words[1]+"_owner"
        if words[1]=="table":
            joined=" ".join(words)
            if re.search(r"\badd constraint\b", joined):
                return "alter_table_constraint"
            if re.search(r"\b(?:enable|force) row level security$", joined):
                return "alter_table_row_security"
            if re.search(r"\balter column [a-z_0-9]+ add generated (?:always|by default) as identity\b", joined):
                return "alter_table_identity"
            if words in [
                ["alter","table","only","public",table,"drop","column","__cba_restore_dropped_slot"]
                for table in ("tenants","tenant_subscriptions")]:
                return "alter_table_restore_dropped_slot"
    if words[0]=="create":
        kind=words[2] if words[1:3] in (["unique","index"],["constraint","trigger"]) else words[1]
        if kind in STRUCTURES and not (kind=="table" and re.search(r"\bas\s+(?:with|select|table|values|execute)\b"," ".join(words))):
            if kind=="schema" and words[2:] not in [["public"],["private"],["powerhub_private"],["if","not","exists","public"]]:
                raise ValueError("unexpected application schema")
            return "create_"+kind
    raise ValueError("unexpected top-level command: "+" ".join(words[:3]))


def census(content, expected):
    if hashlib.sha256(content).hexdigest() != expected:
        raise ValueError("archive checksum does not match separate expected digest")
    counts = Counter()
    for i, tokens in enumerate(tokenize(content.decode("utf-8")), 1):
        try:
            counts[classify(tokens)] += 1
        except ValueError as e:
            raise ValueError(f"statement {i}: {e}") from None
    if counts["disposable_dump_search_path"] != 1 or counts["set"] != len(STMT_SETTINGS):
        raise ValueError("dump prelude not exact")
    return {"format":"powerhub-cba-inert-import-static-evidence-v1","source_sha256":expected,
            "total_top_level_statements":sum(counts.values()),"counts":dict(counts),
            "worker_or_provider_runtime_verified":False,"hosted_import_authorized":False,"release_authorized":False}


def compare_repaired_frame(original, original_sha, repaired, repaired_sha):
    """Check the two reviewed byte streams; this does not inspect routine bodies."""
    before = census(original, original_sha)
    after = census(repaired, repaired_sha)
    original_shape = [classify(tokens) for tokens in tokenize(original.decode("utf-8"))]
    repaired_shape = [classify(tokens) for tokens in tokenize(repaired.decode("utf-8"))]
    if not all(before[k] == after[k] for k in before if k != "source_sha256") or original_shape != repaired_shape:
        raise ValueError("repaired top-level command frame differs from archive")
    return {"archive_sha256": original_sha, "draft_sha256": repaired_sha,
            "total_top_level_statements": len(repaired_shape), "ordered_classes_equal": True,
            "hosted_import_authorized": False, "release_authorized": False}


# A separate disposable rollback experiment must not inherit the dump's
# unlimited server timeouts. Change only the four exact prelude statements;
# no routine body, ACL, or DDL is rewritten. This is not a hosted installer.
ROLLBACK_TIMEOUTS = (("statement_timeout", "120s"), ("lock_timeout", "5s"),
                     ("idle_in_transaction_session_timeout", "60s"),
                     ("transaction_timeout", "180s"))


def bounded_rollback_draft(raw, expected):
    evidence = census(raw, expected)
    old = "".join(f"SET {name} = 0;\n" for name, _ in ROLLBACK_TIMEOUTS).encode()
    new = "".join(f"SET {name} = '{value}';\n" for name, value in ROLLBACK_TIMEOUTS).encode()
    # The actual reviewed pg_dump prelude is contiguous and consists of the
    # first four statements. Never search/replace an embedded routine body.
    statements = list(tokenize(raw.decode("utf-8")))
    original = [f"SET {name} = 0" for name, _ in ROLLBACK_TIMEOUTS]
    rendered = [" ".join(v for _, v in t) for t in statements]
    if rendered[:4] != original or any(rendered.count(s) != 1 for s in original):
        raise ValueError("rollback timeout prelude differs from reviewed dump")
    header = re.compile(rb"\A--\n-- PostgreSQL database dump\n--\n\n\\restrict [A-Za-z0-9]+\n\n-- Dumped from database version 17\.12\n-- Dumped by pg_dump version 17\.12\n\n")
    m = header.match(raw)
    if not m or not raw[m.end():].startswith(old):
        raise ValueError("rollback dump header/prelude differs")
    start = m.end()
    bounded = raw[:start] + new + raw[start+len(old):]
    if bounded[:start] + old + bounded[start+len(new):] != raw:
        raise ValueError("rollback prelude replacement is not byte-reversible")
    return bounded, {"format":"powerhub-cba-disposable-rollback-prelude-v1",
                     "draft_sha256":expected,
                     "bounded_sha256":hashlib.sha256(bounded).hexdigest(),
                     "statements":evidence["total_top_level_statements"],
                     "only_four_prelude_settings_changed":True,
                     "hosted_import_authorized":False,"release_authorized":False}


if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("archive",type=Path)
    p.add_argument("expected_sha")
    p.add_argument("--repaired", nargs=2, metavar=("PATH", "EXPECTED_SHA"))
    p.add_argument("--bounded-rollback-output", type=Path)
    a=p.parse_args()
    try:
        original = a.archive.read_bytes()
        if a.bounded_rollback_output:
            if a.repaired:
                raise ValueError("choose only one audit operation")
            bounded, result = bounded_rollback_draft(original, a.expected_sha)
            with a.bounded_rollback_output.open("xb") as output:
                output.write(bounded)
        else:
            result = (compare_repaired_frame(original, a.expected_sha, Path(a.repaired[0]).read_bytes(), a.repaired[1])
                      if a.repaired else census(original, a.expected_sha))
        print(json.dumps(result, sort_keys=True))
    except ValueError as e:
        p.exit(1,str(e)+"\n")
