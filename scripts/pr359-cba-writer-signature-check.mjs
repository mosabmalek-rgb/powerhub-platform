import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const read = file => readFileSync(new URL("../" + file, import.meta.url), "utf8");
const draft = read("docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql");
const writers = [
  ["powerhub_create_subscriber_with_offline_number", "20261024120000_powerhub_offline_number_range_foundation.sql"],
  ["powerhub_change_subscriber_lifecycle", "20261007143000_powerhub_subscriber_lifecycle_archive_retention.sql"],
];
for (const [name, file] of writers) {
  const source = read("supabase/migrations/" + file);
  const declaration = source.match(new RegExp("create or replace function public\\." + name + "\\(([^)]*)\\)", "i"));
  assert.ok(declaration, "missing historical writer declaration: " + name);
  const types = declaration[1].split(",").map(arg => {
    const match = arg.trim().match(/^p_\w+\s+(bigint|uuid|text)$/);
    assert.ok(match, "unexpected historical parameter: " + arg);
    return match[1];
  });
  const identity = "public." + name + "(" + types.join(",") + ")";
  assert.ok(draft.includes("'" + identity + "'::regprocedure"), "draft writer identity differs: " + name);
  assert.ok(draft.includes("to_regprocedure('" + identity + "') IS NULL"), "missing preflight guard: " + name);
}
console.log("PR359_CBA_WRITER_SIGNATURE_SOURCE_CHECK_PASS; historical source identity only, not restored acceptance");
