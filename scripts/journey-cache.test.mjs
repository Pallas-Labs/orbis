// Turbo replays a passed run of the web journeys while none of their inputs changed. These tests
// prove, in a copy of the checkout, that a change to anything the journeys read starts them again.
// `reads` names one file for each folder and each single file that a traced run of every journey
// opened; add to it, and to `@orbis/web#e2e` in turbo.json, when a journey reads something new.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  appendFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";

const root = path.resolve(import.meta.dirname, "..");
const turbo = path.join(root, "node_modules/.bin/turbo");
const copy = mkdtempSync(path.join(tmpdir(), "orbis-journey-cache-"));

const reads = [
  // The page, its build, and what it serves.
  "apps/web/src/start.ts",
  "apps/web/src/routes/__root.tsx",
  "apps/web/public/manifest.json",
  "apps/web/vite.config.ts",
  "apps/web/tsconfig.json",
  "apps/web/package.json",
  "packages/contracts/src/index.ts",
  "packages/contracts/package.json",
  "packages/contracts/tsconfig.json",
  // The journeys, their runner, and the scripts that start their servers.
  "apps/web/e2e/journey.mjs",
  "apps/web/e2e/run.mjs",
  "apps/web/e2e/helpers.mjs",
  "apps/web/e2e/tools.mjs",
  "apps/web/e2e/api-server.ts",
  // The API they start, its migrations and its recorded answers.
  "apps/server/src/app.ts",
  "apps/server/src/fixture-server.ts",
  "apps/server/src/routes/sets.ts",
  "apps/server/src/db/schema.ts",
  "apps/server/src/share-image/render.ts",
  "apps/server/src/fixtures/apple-music/search-radiohead.json",
  "apps/server/drizzle/20260914192402_baseline/migration.sql",
  "apps/server/package.json",
  "apps/server/tsconfig.json",
  "scripts/fixtures/ready-set.m4a",
  // Every dependency, Playwright and so its browser among them, and Bun's and Turbo's settings.
  "bun.lock",
  "bunfig.toml",
  "package.json",
  "tsconfig.base.json",
];

// Git ignores these. Vite and Bun load the `.env` files.
const ignoredReads = [
  ".env",
  "apps/web/.env.local",
  "apps/web/.cache/journey-tools.json",
];

const run = (args, env = {}) =>
  execFileSync(turbo, ["run", "e2e", "--no-daemon", ...args], {
    cwd: copy,
    encoding: "utf-8",
    env: { HOME: process.env.HOME, PATH: process.env.PATH, ...env },
    stdio: ["ignore", "pipe", "pipe"],
  });

const journeys = (env) =>
  JSON.parse(run(["--dry=json"], env)).tasks.find(
    ({ taskId }) => taskId === "@orbis/web#e2e"
  );

/// Changes `files` one after another and returns those that leave the journeys' hash as it was.
const unnoticed = (files) => {
  let { hash } = journeys();

  return files.filter((file) => {
    const target = path.join(copy, file);
    mkdirSync(path.dirname(target), { recursive: true });
    // A blank line keeps each kind of file valid.
    appendFileSync(target, "\n");
    const last = hash;
    ({ hash } = journeys());

    return hash === last;
  });
};

before(() => {
  const files = execFileSync(
    "git",
    [
      "ls-files",
      "-z",
      "--cached",
      "--others",
      "--exclude-standard",
      "--",
      ".gitignore",
      "apps/*/package.json",
      "apps/server",
      "apps/web",
      "bun.lock",
      "bunfig.toml",
      "package.json",
      "packages",
      "scripts/fixtures",
      "tsconfig.base.json",
      "turbo.json",
    ],
    { cwd: root, encoding: "utf-8" }
  )
    .split("\0")
    .filter((file) => file !== "" && existsSync(path.join(root, file)));

  for (const file of files) {
    cpSync(path.join(root, file), path.join(copy, file));
  }

  execFileSync("git", ["init", "--quiet"], { cwd: copy });
});

after(() => {
  rmSync(copy, { force: true, recursive: true });
});

test("a change to anything the journeys read starts them again", () => {
  assert.deepEqual(
    reads.filter((file) => !existsSync(path.join(copy, file))),
    []
  );
  assert.deepEqual(unnoticed([...reads, ...ignoredReads]), []);
});

test("a file the journeys never read leaves their last pass in place", () => {
  const others = ["apps/server/models/README.md", "apps/web/.turbo/e2e.log"];
  assert.deepEqual(unnoticed(others), others);
});

test("each variable that reaches the journeys counts, and no other reaches them", () => {
  const source = execFileSync(
    "git",
    [
      "grep",
      "-hoE",
      String.raw`(process|Bun)\.env\.[A-Z_]+`,
      "--",
      "apps/web",
      "apps/server/src",
      "packages",
    ],
    { cwd: root, encoding: "utf-8" }
  );

  // Turbo sets its own `TURBO_` variables for each run.
  const names = [
    ...source
      .matchAll(/env\.(?!TURBO_)(?<name>\w+)/gu)
      .map(({ groups }) => groups.name),
    // What Node, Bun, Vite, Playwright and the loader read by themselves.
    "BUN_OPTIONS",
    "CI",
    "DEBUG",
    "DYLD_INSERT_LIBRARIES",
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "LANG",
    "LC_ALL",
    "LD_LIBRARY_PATH",
    "LD_PRELOAD",
    "NODE_EXTRA_CA_CERTS",
    "NODE_OPTIONS",
    "NO_PROXY",
    "PLAYWRIGHT_BROWSERS_PATH",
    "TZ",
    "VITE_ANYTHING",
  ];

  const env = Object.fromEntries(names.map((name) => [name, ""]));
  const { environmentVariables: counted } = journeys(env);

  const counts = new Set(
    [...counted.configured, ...counted.inferred].map(
      (entry) => entry.split("=", 1)[0]
    )
  );

  const manifest = path.join(copy, "apps/web/package.json");
  const content = JSON.parse(readFileSync(manifest, "utf-8"));
  content.scripts.e2e = "node -p 'JSON.stringify(Object.keys(process.env))'";
  writeFileSync(manifest, JSON.stringify(content));
  const output = run(["--only", "--force"], env);
  const reached = new Set(JSON.parse(/\["[^\n]*\]/u.exec(output)[0]));

  assert.ok(reached.has("TZ"));
  assert.deepEqual(
    Object.keys(env).filter((name) => reached.has(name) && !counts.has(name)),
    []
  );
});
