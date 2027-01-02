import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { gzipSync } from "node:zlib";

// Documentation checked 2027-01-02:
// https://developers.cloudflare.com/pages/platform/limits/
// https://developers.cloudflare.com/workers/platform/limits/
// These are upload-size checks, not proof of CPU, startup, request quota,
// provider connectivity, credentials, paid-plan status, or deployment approval.
const MiB = 1024 * 1024;
export const pagesFreeUploadLimits = Object.freeze({
  staticFiles: 20_000,
  singleStaticAssetBytes: 25 * MiB,
  workerUncompressedBytes: 64 * MiB,
});

export function assertPagesUploadBounds({ staticFileCount, largestStaticAssetBytes, workerBytes }) {
  for (const value of [staticFileCount, largestStaticAssetBytes, workerBytes]) {
    if (!Number.isSafeInteger(value) || value < 0) throw new Error("Invalid Pages artifact size observation");
  }
  if (staticFileCount < 1 || workerBytes < 1) throw new Error("Pages artifact is incomplete");
  if (staticFileCount > pagesFreeUploadLimits.staticFiles) throw new Error("Pages artifact exceeds the Free static file count");
  if (largestStaticAssetBytes > pagesFreeUploadLimits.singleStaticAssetBytes) throw new Error("Pages artifact exceeds the single static asset size limit");
  if (workerBytes > pagesFreeUploadLimits.workerUncompressedBytes) throw new Error("Pages artifact exceeds the uncompressed Worker size limit");
}

export function inspectPagesUploadArtifact(publicDirectory, revision) {
  if (typeof revision !== "string" || !/^[a-f0-9]{40}$/.test(revision)) throw new Error("Invalid Pages artifact revision");
  const root = path.resolve(publicDirectory);
  if (!fs.lstatSync(root).isDirectory()) throw new Error("Pages artifact must be a regular directory");
  const entries = [];
  let staticFileCount = 0, largestStaticAssetBytes = 0, workerBytes = 0, workerGzipBytes = 0;
  const visit = directory => {
    for (const dirent of fs.readdirSync(directory, { withFileTypes: true })) {
      const file = path.join(directory, dirent.name);
      if (dirent.isDirectory()) { visit(file); continue; }
      if (!dirent.isFile()) throw new Error("Pages artifact contains a non-regular entry");
      const relative = path.relative(root, file).split(path.sep).join("/");
      const bytes = fs.lstatSync(file).size;
      if (relative === "_worker.js") {
        workerBytes = bytes;
        if (bytes > pagesFreeUploadLimits.workerUncompressedBytes) throw new Error("Pages artifact exceeds the uncompressed Worker size limit");
      } else {
        // Count control files conservatively as static files as well; the
        // dedicated worker is the only special entry excluded from this count.
        staticFileCount += 1;
        largestStaticAssetBytes = Math.max(largestStaticAssetBytes, bytes);
        if (staticFileCount > pagesFreeUploadLimits.staticFiles) throw new Error("Pages artifact exceeds the Free static file count");
        if (bytes > pagesFreeUploadLimits.singleStaticAssetBytes) throw new Error("Pages artifact exceeds the single static asset size limit");
      }
      const content = fs.readFileSync(file);
      if (content.length !== bytes) throw new Error("Pages artifact changed during inspection");
      if (relative === "_worker.js") workerGzipBytes = gzipSync(content).length;
      entries.push({ relative, bytes, sha256: createHash("sha256").update(content).digest("hex") });
    }
  };
  visit(root);
  assertPagesUploadBounds({ staticFileCount, largestStaticAssetBytes, workerBytes });
  for (const required of ["index.html", "invoice.html", "_worker.js", "_routes.json", "_headers", "powerhub-build.json"]) {
    if (!entries.some(entry => entry.relative === required && entry.bytes > 0)) throw new Error("Pages artifact is missing a required build output");
  }
  entries.sort((a, b) => a.relative < b.relative ? -1 : a.relative > b.relative ? 1 : 0);
  return {
    format: "powerhub-pages-upload-readiness-v1", revision,
    staticFileCount, largestStaticAssetBytes, workerBytes, workerGzipBytes,
    artifactTreeSha256: createHash("sha256").update(JSON.stringify(entries)).digest("hex"),
    documentedLimits: pagesFreeUploadLimits, uploadSizeChecksPassed: true,
    hostConnectivityVerified: false, startupBudgetVerified: false, runtimeCpuBudgetVerified: false,
    dailyRequestBudgetVerified: false, deploymentAuthorized: false, releaseAuthorized: false,
  };
}
