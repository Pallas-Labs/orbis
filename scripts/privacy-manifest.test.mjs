// Apple refuses an upload that calls a required-reason API its privacy manifest does not declare,
// and nothing in the build says so (PAL-4334).
import assert from "node:assert/strict";
import { globSync, readFileSync } from "node:fs";
import path from "node:path";
import { test } from "node:test";

const apple = path.resolve(import.meta.dirname, "../apps/apple");

/** Each category's calls, from Apple's list. A bare `stat(` is left out: the app has its own. */
const calls = {
  ActiveKeyboards: /\bactiveInputModes\b/u,
  DiskSpace:
    /\bvolume(?:Available|Total)Capacity|\bsystem(?:Free)?Size\b|\bf?statv?fs\(/u,
  FileTimestamp:
    /\.(?:creation|modification)Date\b|\bfileModificationDate\b|\b(?:creationDate|contentModificationDate)Key\b|\b(?:fstat|lstat|fstatat|f?getattrlist\w*)\(/u,
  SystemBootTime: /\bsystemUptime\b|\bmach_absolute_time\b/u,
  UserDefaults: /\bUserDefaults\b|@AppStorage\b/u,
};

/** Each bundle with an executable: its folder, and the packages it links. */
const bundles = ["Orbis", "OrbisShare"];
const packages = ["OrbisKit/Sources", "OrbisDesign/Sources"];

const read = (file) => readFileSync(path.join(apple, file), "utf-8");

for (const bundle of bundles) {
  test(`${bundle}'s privacy manifest declares the required-reason APIs it calls`, () => {
    const declared = [
      ...read(`${bundle}/PrivacyInfo.xcprivacy`).matchAll(
        /NSPrivacyAccessedAPICategory(?<category>\w+)</gu
      ),
    ].map((match) => match.groups.category);

    const source = globSync(
      [bundle, ...packages].map((folder) => `${folder}/**/*.swift`),
      { cwd: apple }
    )
      .map(read)
      .join("\n");

    const called = Object.keys(calls).filter((name) =>
      calls[name].test(source)
    );

    assert.deepEqual(new Set(declared), new Set(called));
  });
}
