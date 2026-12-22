import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { WorkerBundle } from "@alchemy.run/cloudflare/Workers/Sources/Rolldown";
import * as BunServices from "@effect/platform-bun/BunServices";
import { Effect } from "effect";
import { Miniflare } from "miniflare";

// The deploy bundles the API with Alchemy's rolldown setup, which splits each
// `import()` into its own module; the API's own journeys bundle with Bun into
// one file. This builds the API the way `alchemy deploy` does and starts it in
// workerd (PAL-3527):
// - the Worker that forwards requests loads only a small entry module
// - the Group loads its code inside its start gate and answers
// - a Group with no model set never loads the model packages

const API_MAIN = path.resolve(import.meta.dir, "../../api/src/index.ts");

interface BundleFile {
  readonly content: string | Uint8Array;
  readonly path: string;
}

const deployBundle = async (): Promise<readonly BundleFile[]> => {
  const program = Effect.gen(function* buildApi() {
    const bundler = yield* WorkerBundle;

    const output = yield* bundler.build({
      compatibility: { date: "2026-07-30", flags: ["nodejs_compat"] },
      entry: { kind: "external" },
      extraOptions: undefined,
      id: "Api",
      main: API_MAIN,
      rules: undefined,
      stack: { name: "api-bundle-test", stage: "test" },
    });

    return output.files;
  });

  return await Effect.runPromise(
    program.pipe(Effect.provide(BunServices.layer))
  );
};

// Rolldown hands back a chunk as text and an asset as bytes; both decode here.
const text = (file: BundleFile) => Buffer.from(file.content).toString("utf-8");

test("the deployed API splits the Group from the Worker entry and starts in workerd", async () => {
  const files = await deployBundle();

  const modules = files
    .filter((file) => file.path.endsWith(".js"))
    .map((file) => ({ contents: text(file), path: file.path }));

  const entry = modules.find((module) => module.path === "index.js");
  expect(entry).toBeDefined();

  const imports = (name: string) =>
    [
      ...(
        modules.find((module) => module.path === name)?.contents ?? ""
      ).matchAll(
        /import(?:(?:\{[^}]*\}|\*as \w+|\w+)from)?"\.\/(?<file>[^"]+)"/gu
      ),
    ].flatMap((match) => match.groups?.file ?? []);

  /** The modules a module loads before it runs: itself and its static imports. */
  const loads = (name: string, seen = new Set<string>()): Set<string> => {
    if (!seen.has(name)) {
      seen.add(name);

      for (const file of imports(name)) {
        loads(file, seen);
      }
    }

    return seen;
  };

  const bytes = (names: Set<string>) =>
    modules
      .filter((module) => names.has(module.path))
      .reduce((total, module) => total + module.contents.length, 0);

  // The forwarding Worker evaluates this much on a cold start; it was 2 MB.
  expect(bytes(loads("index.js"))).toBeLessThan(8 * 1024);

  for (const module of modules) {
    expect(module.contents).not.toMatch(/bun:sqlite|node:fs|yt-dlp|cobalt/u);
  }

  const group = modules.find((module) => module.path.startsWith("group-core"));
  expect(group).toBeDefined();

  for (const name of ["tag-proposer-model", "title-reviser-model"]) {
    const model = modules.find((module) => module.path.startsWith(name));
    expect(model).toBeDefined();
    expect(loads(group?.path ?? "").has(model?.path ?? "")).toBe(false);
  }

  const storage = await mkdtemp(path.join(tmpdir(), "orbis-api-bundle-"));

  const runtime = new Miniflare({
    bindings: {
      AUDIO_NODE_URL: "https://audio.example",
      ORBIS_COMMIT: "0123456789abcdef0123456789abcdef01234567",
      STREAM_GRANT_SECRET: "ab".repeat(32),
    },
    compatibilityDate: "2026-07-30",
    compatibilityFlags: ["nodejs_compat"],
    durableObjects: { GROUP: { className: "Group", useSQLite: true } },
    durableObjectsPersist: storage,
    modules: [
      // The entry first: Miniflare runs the first module.
      { contents: entry?.contents ?? "", path: "index.js", type: "ESModule" },
      ...modules
        .filter((module) => module !== entry)
        .map((module) => ({ ...module, type: "ESModule" as const })),
    ],
  });

  try {
    const health = await runtime.dispatchFetch("http://orbis/api/health");
    expect(health.status).toBe(200);
    expect(await health.json()).toMatchObject({ status: "ok" });
    expect(health.headers.get("server-timing")).toMatch(/^group;dur=\d+$/u);
    const refused = await runtime.dispatchFetch("http://orbis/api/sets");
    expect(refused.status).toBe(403);
  } finally {
    await runtime.dispose();
    await rm(storage, { force: true, recursive: true });
  }
});
