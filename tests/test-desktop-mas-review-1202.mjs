#!/usr/bin/env node
// App Review 2026-12-02 (submission 0.1.4) regression contract.
//
// Guideline 2.5.1 rejected the MAS build for non-public API symbols
// __AXUIElementCreateWithRemoteToken / __AXUIElementGetWindow, found in
// @trycua/cua-driver-darwin-*/libcua_driver_sdk.dylib (twice: top-level and
// nested under the teamclaw plugin). The prune shipped in prepare-bundled.mjs,
// but the MAS lane stages through prepare-bundle.mjs - so App Store builds
// never got it and the rejection repeated.
//
// These assertions pin the packaging contract so the regression cannot return
// silently: the stager must prune under TC_MAS=1 (and only then), both MAS
// workflows must set TC_MAS=1 and must run the packaged-bundle audit.
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(scriptDir, "..");
const read = (rel) => fs.readFile(path.join(root, rel), "utf8");

const stager = await read("desktop/scripts/prepare-bundle.mjs");
const audit = await read("desktop/scripts/mas-audit.mjs");
const bundled = await read("desktop/scripts/prepare-bundled.mjs");

// 1) The MAS stager prunes the darwin computer-use driver, gated on TC_MAS.
assert.match(stager, /process\.env\.TC_MAS === "1"/, "stager gates the prune on TC_MAS");
assert.match(
  stager,
  /\/\^cua-driver-darwin-\/\.test\(e\.name\)/,
  "stager prunes cua-driver-darwin-* package dirs",
);
assert.match(stager, /pruneCuaDarwin\(path\.join\(out, "runtime"\)\)/, "stager prunes recursively over the runtime tree");
// The DMG/notarized lane must keep shipping the optional driver.
assert.match(stager, /non-MAS build: keeping optional darwin computer-use driver/, "non-MAS builds keep the driver");

// 2) The audit exists and asserts the exact symbols App Review named.
for (const sym of ["__AXUIElementCreateWithRemoteToken", "__AXUIElementGetWindow"]) {
  assert.ok(audit.includes(sym), `audit checks ${sym}`);
}
assert.match(audit, /FORBIDDEN_PATH = \/cua-driver-darwin-\//, "audit bans the dylib's package dir");
assert.match(audit, /process\.exit\(1\)/, "audit fails the build on a hit");
assert.match(audit, /ITSAppUsesNonExemptEncryption/, "audit keeps the export-compliance plist gate");

// 3) Both MAS workflows stage with TC_MAS=1 and run the audit after packaging.
for (const wf of [".github/workflows/release-mas.yml", ".github/workflows/deploy-mas.yml"]) {
  const yml = await read(wf);
  assert.match(yml, /TC_MAS: "1"/, `${wf} sets TC_MAS=1 for the staging step`);
  assert.match(yml, /node scripts\/mas-audit\.mjs/, `${wf} runs the packaged-bundle audit`);
  // The audit must run on the packaged app, i.e. after electron-builder.
  const packAt = yml.indexOf("electron-builder --mac mas");
  const auditAt = yml.indexOf("node scripts/mas-audit.mjs");
  assert.ok(packAt > 0 && auditAt > packAt, `${wf} audits AFTER packaging`);
  // Guard against the flag drifting onto the wrong step: it belongs to staging.
  const stageAt = yml.indexOf("node scripts/prepare-bundle.mjs");
  assert.ok(stageAt > 0 && Math.abs(yml.indexOf('TC_MAS: "1"') - stageAt) < 400,
    `${wf} TC_MAS sits on the staging step`);
}

// 4) The older darwin-host stager keeps its own prune (unchanged contract).
assert.match(bundled, /pruneCuaDarwin/, "prepare-bundled.mjs still prunes for darwin host bundles");

console.log("MAS packaging contract (review 2026-12-02) passed.");
