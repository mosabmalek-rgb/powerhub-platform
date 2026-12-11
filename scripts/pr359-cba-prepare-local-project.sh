#!/usr/bin/env bash
# Shared preparation of fresh, unlinked local projects only.
set -euo pipefail
[[ $# -eq 1 && "$1" =~ ^pr359-cba-(local-schema|independent-restore)$ ]]
[[ "${GITHUB_ACTIONS:-}" == true && -n "${RUNNER_TEMP:-}" ]] || exit 2
case "${GITHUB_REF:-}:$1" in
  refs/heads/test/cba-runtime-integration-20261207:pr359-cba-local-schema|refs/heads/test/cba-runtime-integration-20261207:pr359-cba-independent-restore|refs/heads/fix/cba-historical-source-repair-20261211:pr359-cba-local-schema) ;;
  *) exit 2 ;;
esac
LOCAL_PROJECT="$RUNNER_TEMP/$1"
echo "LOCAL_PROJECT=$LOCAL_PROJECT" >> "$GITHUB_ENV"
mkdir "$LOCAL_PROJECT"
cd "$LOCAL_PROJECT"
supabase --version
supabase init
# CLI 3.4+ initializes JSONC by default. Convert the generated local
# configuration using the CLI rather than silently using defaults.
if test -f supabase/config.jsonc || test -f supabase/config.json; then
  supabase config convert --to toml
fi
test -f supabase/config.toml
test ! -e supabase/.temp/project-ref
test ! -e supabase/config.jsonc
test ! -e supabase/config.json
mkdir -p supabase/migrations
sed -i "s/^project_id = .*/project_id = \"$1\"/" supabase/config.toml
grep -Fxq "project_id = \"$1\"" supabase/config.toml
# The runner has exhibited collisions on both 54324 (mail) and
# 54322 (database). Allocate unique available host ports for
# these two; preflight other explicitly configured service ports.
# Preserve all non-port settings and the unlinked project identity.
python3 - <<'PY'
import copy, pathlib, re, socket, tomllib
p = pathlib.Path("supabase/config.toml")
original = p.read_text()
cfg = tomllib.loads(original)
sections = [k for k in ("local_smtp", "inbucket", "mail", "mailpit")
            if isinstance(cfg.get(k), dict) and cfg[k].get("port") == 54324]
assert len(sections) == 1, "CB_A_LOCAL_MAIL_CONFIG_UNEXPECTED"
assert cfg["db"]["port"] == 54322, "CB_A_LOCAL_DB_CONFIG_UNEXPECTED"
required = {("db", "port"), (sections[0], "port")}
optional = [
    ("api", "port"), ("studio", "port"), ("analytics", "port"),
    ("db", "shadow_port"), ("db.pooler", "port"),
    ("edge_runtime", "inspector_port"),
]
expected = copy.deepcopy(cfg)
changed = original
reservations = []
allocated = {}
try:
    for section, key in sorted(required) + optional:
        source = cfg
        target = expected
        for part in section.split("."):
            source = source.get(part, {})
            target = target.get(part, {})
        if key not in source:
            assert (section, key) not in required
            continue
        old = source[key]
        assert type(old) is int and 1 <= old <= 65535
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        reservations.append(sock)
        if (section, key) in required:
            sock.bind(("0.0.0.0", 0))
        else:
            try:
                sock.bind(("0.0.0.0", old))
            except OSError as exc:
                import errno
                if exc.errno != errno.EADDRINUSE:
                    raise
                sock.bind(("0.0.0.0", 0))
        port = sock.getsockname()[1]
        assert port not in allocated.values(), "CB_A_LOCAL_PORT_DUPLICATE"
        allocated[(section, key)] = port
        if port == old:
            assert (section, key) not in required
            continue
        # Replace exactly one active key inside the exact TOML
        # section (including dotted sections), never comments.
        pattern = rf"(?ms)(^\[{re.escape(section)}\][^\n]*\n)(.*?)(?=^\[|\Z)"
        def rewrite(match):
            body, count = re.subn(
                rf"(?m)(^[ \t]*{re.escape(key)}[ \t]*=[ \t]*){old}(?=[ \t]*(?:#[^\n]*)?$)",
                lambda m: m.group(1) + str(port), match.group(2))
            assert count == 1, "CB_A_LOCAL_PORT_KEY_REWRITE_MISMATCH"
            return match.group(1) + body
        changed, count = re.subn(pattern, rewrite, changed)
        assert count == 1, "CB_A_LOCAL_PORT_SECTION_REWRITE_MISMATCH"
        target[key] = port
        print(f"CB_A_LOCAL_PORT_ALLOCATED {section}.{key}={port} previous={old}")
    assert required <= allocated.keys()
    assert tomllib.loads(changed) == expected, "CB_A_LOCAL_CONFIG_UNEXPECTED_CHANGE"
    p.write_text(changed)
finally:
    for sock in reservations:
        sock.close()
PY
