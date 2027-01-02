import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { build } from "esbuild";
import { createRequire } from "node:module";
import { resolvePagesBuildTarget } from "./target.mjs";
import { inspectPagesUploadArtifact } from "./artifact-readiness.mjs";
const require = createRequire(import.meta.url);
const expressRequire = createRequire(require.resolve("express"));

const env = { ...process.env, NODE_ENV: "production", VITE_POWERHUB_CLEAN_OFFLINE_WORKSPACE: "1" };
const { target, publishableKey } = resolvePagesBuildTarget(env);
// Bind metadata to the checked-out tracked source, not an arbitrary variable.
// This stamp is an observation, not artifact signing or deployment approval.
const revision = execFileSync("git", ["rev-parse", "--verify", "HEAD"], { encoding: "utf8" }).trim();
if (!/^[a-f0-9]{40}$/.test(revision) ||
    (env.CF_PAGES_COMMIT_SHA !== undefined && env.CF_PAGES_COMMIT_SHA !== revision)) {
  throw new Error("Pages source revision does not match the checkout");
}
execFileSync("git", ["diff", "--quiet", "HEAD", "--"]);
function run(file, args, extras = {}) {
  const result = spawnSync(process.execPath, [file, ...args], { stdio: "inherit", env: { ...env, ...extras } });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}
run("node_modules/vite/bin/vite.js", ["build"]);
run("node_modules/vite/bin/vite.js", ["build"], { POWERHUB_INVOICE_ONLY: "1" });
// Check exactly the same dedicated invoice isolation invariant as the original release.
const manifest = JSON.parse(fs.readFileSync("dist/public/invoice-manifest.json", "utf8"));
const html = fs.readFileSync("dist/public/invoice.html", "utf8");
const entry = html.match(/<script[^>]+type="module"[^>]+src="\/?([^"]+)"/)?.[1];
const records = Object.values(manifest);
const root = records.find(item => item.file === entry);
if (!root) throw new Error("Dedicated invoice entry not found");
const pending = [root]; const seen = new Set();
while (pending.length) {
  const record = pending.pop();
  if (!record || seen.has(record.file)) continue;
  seen.add(record.file);
  if (/(?:html2canvas|jspdf|recharts|charts[-.]|exceljs|report-spreadsheets)/i.test(record.file)) throw new Error("Heavy library in invoice entry");
  pending.push(...(record.imports ?? []).map(key => manifest[key]));
}
await build({ entryPoints: ["cloudflare-pages/worker.ts"], bundle: true, platform: "node", format: "esm", target: "es2022", minify: true, define: { __POWERHUB_PAGES_TARGET__: JSON.stringify(target), __POWERHUB_PAGES_PUBLIC_KEY__: JSON.stringify(publishableKey), __POWERHUB_PAGES_SOURCE_REVISION__: JSON.stringify(revision) }, external: ["cloudflare:node"], alias: { depd: expressRequire.resolve("depd/lib/browser/index.js") }, banner: { js: "import { createRequire } from 'node:module'; const require = createRequire(import.meta.url);" }, outfile: "dist/public/_worker.js", logLevel: "info" });
for (const filename of ["_headers", "_routes.json"]) fs.copyFileSync(path.join("cloudflare-pages", filename), path.join("dist/public", filename));
fs.writeFileSync("dist/public/powerhub-build.json", JSON.stringify({ format: "powerhub-pages-build-v1", revision }) + "\n");

// Preserve exact local artifact custody separately from the public upload directory.
const readiness = inspectPagesUploadArtifact("dist/public", revision);
fs.writeFileSync("dist/pages-artifact-readiness.json", JSON.stringify(readiness, null, 2) + "\n");
console.log("POWERHUB_PAGES_FREE_UPLOAD_SIZE_PASS", JSON.stringify(readiness));
