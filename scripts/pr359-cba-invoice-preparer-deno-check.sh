#!/usr/bin/env bash
# Official reviewed version and archive digest from primary release asset list:
# https://github.com/denoland/deno/releases/expanded_assets/v2.9.9
set -euo pipefail
[[ "$(uname -s)" = Linux && "$(uname -m)" = x86_64 ]]
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/cache" "$temp/home"
archive=deno-x86_64-unknown-linux-gnu.zip
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --connect-timeout 15 --max-time 90 \
  --output "$temp/$archive" "https://github.com/denoland/deno/releases/download/v2.9.9/$archive"
printf '%s  %s\n' '96d071a7efe3104f3aab665ea4cfd7be8268a9b0e1ecdb4648b0108da91dd909' "$temp/$archive" | sha256sum --check --status
unzip -q "$temp/$archive" deno -d "$temp"
test -x "$temp/deno"
# No project config, lock, dependencies, credentials or remote imports.
deno_local() { env -i PATH=/usr/bin:/bin HOME="$temp/home" DENO_DIR="$temp/cache" DENO_NO_UPDATE_CHECK=1 "$temp/deno" "$@"; }
test "$(deno_local --version | head -n1 | cut -d' ' -f2)" = 2.9.9
flags=(--no-config --no-lock --no-npm --no-remote --cached-only --deny-import)
deno_local check "${flags[@]}" scripts/pr359-cba-invoice-preparer-deno-check.ts
deno_local run "${flags[@]}" --no-prompt --deny-net --deny-read --deny-write --deny-env --deny-run --deny-ffi --deny-sys scripts/pr359-cba-invoice-preparer-deno-check.ts
