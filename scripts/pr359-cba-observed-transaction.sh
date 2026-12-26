#!/usr/bin/env bash
# Keep psql's stdin open after the first writer finishes its SQL. The host
# observer releases the transaction only after it sees the competing backend
# blocked by this exact writer. No extra database locks, roles or tables.
cba_hold_until_observed() {
  local gate_dir="$1" outcome="${2:-COMMIT}"
  shift
  if (( $# )); then shift; fi
  case "$outcome" in COMMIT|ROLLBACK) ;; *) return 2 ;; esac
  {
    cat || return 1
    local deadline=$((SECONDS+30))
    while [[ ! -e "$gate_dir/release" && ! -e "$gate_dir/abort" && "$SECONDS" -lt "$deadline" ]]; do sleep .05; done
    if [[ -f "$gate_dir/release" && ! -e "$gate_dir/abort" ]]; then
      printf '%s;\n' "$outcome"
    else
      printf 'ROLLBACK;\n'
      echo PR359_CBA_TEST_RELEASE_NOT_OBSERVED >&2
      return 1
    fi
  } | sql -qAt "$@"
}
