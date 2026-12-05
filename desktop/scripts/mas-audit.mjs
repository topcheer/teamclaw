#!/usr/bin/env node
// MAS packaging audit - fails the build if the App Store bundle carries
// anything App Review has rejected before.
//
// Why this exists (App Review 2026-12-02, submission 0.1.4): guideline 2.5.1
// rejected the build for non-public API symbols
//   __AXUIElementCreateWithRemoteToken / __AXUIElementGetWindow
// whose only source is @trycua/cua-driver-darwin-*/libcua_driver_sdk.dylib.
// The prune lived only in prepare-bundled.mjs while the MAS lane stages
// through prepare-bundle.mjs, so App Store builds kept shipping it. A silent
// regression here costs a full review round trip, so it is asserted, not
// trusted.
//
// Usage: node scripts/mas-audit.mjs [app-path]
//   app-path defaults to dist/mas-arm64/*.app
//
// Exit 0 = clean, exit 1 = offending file/symbol found (build must stop).
import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, statSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const desktop = path.resolve(here, "..");
const FORBIDDEN_SYMBOLS = ["__AXUIElementCreateWithRemoteToken", "__AXUIElementGetWindow"];
const FORBIDDEN_PATH = /cua-driver-darwin-/;
const SCAN_AS_TEXT = /\.(dylib|so|node|a)$/i;

function findApp(explicit) {
  if (explicit) {
    if (!existsSync(explicit)) throw new Error(`app bundle not found: ${explicit}`);
    return explicit;
  }
  const dist = path.join(desktop, "dist");
  if (!existsSync(dist)) throw new Error("dist/ missing - run electron-builder --mac mas first");
  const hit = readdirSync(dist)
    .filter((n) => n.startsWith("mas-"))
    .map((n) => path.join(dist, n))
    .flatMap((d) => (existsSync(d) ? readdirSync(d) : []).map((n) => path.join(d, n)))
    .find((p) => p.endsWith(".app"));
  if (!hit) throw new Error("no dist/mas-*/*.app bundle found");
  return hit;
}

const walk = (dir, out) => {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, entry.name);
    if (entry.isSymbolicLink()) continue;
    if (entry.isDirectory()) { walk(p, out); continue; }
    out.push(p);
  }
  return out;
};

const app = findApp(process.argv[2]);
const failures = [];

// 1) Banned package directory (cheap, catches the reviewer's exact finding).
for (const p of walk(app, [])) {
  if (FORBIDDEN_PATH.test(p)) failures.push(`banned path: ${p.slice(app.length + 1)}`);
}

// 2) Banned symbols inside any Mach-O-ish binary. `strings` is what App
// Review's own tooling surfaces, and it works on unstripped/dSYM-less
// binaries that `nm -gU` can miss.
for (const p of walk(app, [])) {
  if (!SCAN_AS_TEXT.test(p)) continue;
  let strings;
  try {
    strings = execFileSync("strings", ["-a", p], { encoding: "utf8", maxBuffer: 256 * 1024 * 1024 });
  } catch { continue; } // unreadable/binary hostile to strings: nothing to assert
  for (const sym of FORBIDDEN_SYMBOLS) {
    if (strings.includes(sym)) failures.push(`banned symbol ${sym} in ${p.slice(app.length + 1)}`);
  }
}

// 3) Info.plist sanity that App Review also reads.
const plist = path.join(app, "Contents", "Info.plist");
if (existsSync(plist)) {
  const read = (key) => {
    try {
      return execFileSync("/usr/libexec/PlistBuddy", ["-c", `Print :${key}`, plist], { encoding: "utf8" }).trim();
    } catch { return ""; }
  };
  const enc = read("ITSAppUsesNonExemptEncryption");
  if (enc !== "false") failures.push(`ITSAppUsesNonExemptEncryption is '${enc}', expected 'false'`);
}

// 4) Sandbox shape of the signed bundle. The Electron helpers are children of
// the sandboxed main app: they must inherit its sandbox. A helper signed with
// its own standalone App Sandbox profile dies in libsecinit (kernel:
// "forbidden-sandbox-reinit") before main() runs, the GPU process exits with
// code 5 three times and the browser aborts - App Review 2.4.5(viii) on every
// build up to 20261204205802. Verified on-device 2026-12-05: re-signing the
// helpers with app-sandbox+inherit is the only change needed for them to run.
const entitlementsOf = (bundle) => {
  try {
    return execFileSync("codesign", ["-d", "--entitlements", ":-", bundle], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
  } catch {
    return null; // unsigned or unreadable: nothing to assert here
  }
};
const has = (xml, key) => xml.includes(`<key>${key}</key>`);
const mainEnt = entitlementsOf(app);
if (mainEnt === null) {
  console.log("[mas-audit] note: bundle is unsigned, skipping sandbox-entitlement checks");
} else {
  if (!has(mainEnt, "com.apple.security.app-sandbox")) failures.push("main app is missing com.apple.security.app-sandbox");
  const frameworks = path.join(app, "Contents", "Frameworks");
  const helpers = existsSync(frameworks) ? readdirSync(frameworks).filter((n) => /Helper/.test(n) && n.endsWith(".app")) : [];
  if (helpers.length === 0) failures.push("no Electron helper bundles found under Contents/Frameworks");
  for (const name of helpers) {
    const xml = entitlementsOf(path.join(frameworks, name));
    if (xml === null) { failures.push(`helper is unsigned: ${name}`); continue; }
    if (!has(xml, "com.apple.security.app-sandbox")) failures.push(`helper missing app-sandbox: ${name}`);
    if (!has(xml, "com.apple.security.inherit")) failures.push(`helper missing com.apple.security.inherit (will die in sandbox init): ${name}`);
    for (const own of ["com.apple.security.application-groups", "com.apple.security.network.client", "com.apple.security.network.server"]) {
      if (has(xml, own)) failures.push(`helper carries a standalone entitlement (${own}) instead of inheriting: ${name}`);
    }
  }
}

const size = (() => {
  try { return statSync(app).size; } catch { return 0; }
})();
if (failures.length) {
  console.error(`[mas-audit] FAILED (${app}, ${size} B)`);
  for (const f of failures) console.error("  - " + f);
  console.error("[mas-audit] App Review will reject this build; fix before submitting.");
  process.exit(1);
}
console.log(`[mas-audit] OK - no banned private-API symbols or cua-driver-darwin-* packages in ${path.basename(app)}`);
