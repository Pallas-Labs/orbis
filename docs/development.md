# Development

Source ownership, local setup, and verification.

## Find the implementation

| Task | Start here |
| --- | --- |
| Routes, request shapes, and derived clients | [`packages/contracts/src/http-api.ts`](../packages/contracts/src/http-api.ts) |
| Shared HTTP handlers | [`apps/server/src/routes/`](../apps/server/src/routes/), one module per API group, joined in [`app-core.ts`](../apps/server/src/app-core.ts) |
| Disposable SQLite API dependencies | [`apps/server/src/app.ts`](../apps/server/src/app.ts) and [`scripts/fixture.ts`](../scripts/fixture.ts) |
| Production Cloudflare Group | [`apps/api/src/group.ts`](../apps/api/src/group.ts) and [API README](../apps/api/README.md) |
| Vanta audio-node startup and protocol | [`apps/server/src/node.ts`](../apps/server/src/node.ts), [`audio-node.ts`](../apps/server/src/audio-node.ts), the `node:http` listener in [`node-listener.ts`](../apps/server/src/node-listener.ts), and [operation guide](../deploy/orbis-server/README.md) |
| Audio HTTP listener and API forwarding | [`node-http.ts`](../apps/server/src/node-http.ts) |
| Set tempo and loudness (`orbis-analyze`, `set_analysis`) | [`apps/server/analysis`](../apps/server/analysis), [`audio-analysis.ts`](../apps/server/src/audio-analysis.ts), [`set-analysis.ts`](../apps/server/src/set-analysis.ts), and [operation guide](../deploy/orbis-server/README.md#analyse-each-sets-tempo-and-loudness) |
| Automatic Tags ([ADR 0025](adr/0025-automatic-tags.md)) | [`set-runs.ts`](../apps/server/src/set-runs.ts) starts and stores a run, [`tag-proposer.ts`](../apps/server/src/tag-proposer.ts) is the service that answers it, [`tag-proposer-model.ts`](../apps/server/src/tag-proposer-model.ts) is the model proposer, [`auto-tag-evidence.ts`](../apps/server/src/auto-tag-evidence.ts) decides what applies. `bun run backfill:auto-tags` in `apps/server` tags the Sets already saved, and `bun run eval:auto-tags` scores the tags against Playlists kept outside the repository. `ORBIS_TAG_MODEL` names the proposing model; unset leaves it off |
| Clean titles ([ADR 0026](adr/0026-clean-titles.md)) | [`title-reviser.ts`](../apps/server/src/title-reviser.ts) finds the facts, [`title-lines.ts`](../apps/server/src/title-lines.ts) writes the title from them. `ORBIS_TITLE_MODEL` names the model; unset leaves it off |
| Download selection and retained files | [`download-backends.ts`](../apps/server/src/download-backends.ts) and [`media-store.ts`](../apps/server/src/media-store.ts) |
| Identity, trust storage, and administration | [`identity.ts`](../apps/server/src/identity.ts), [`trust-storage.ts`](../apps/server/src/trust-storage.ts), and [`admin.ts`](../apps/server/src/admin.ts) |
| Web routes and player | [`apps/web/src/routes`](../apps/web/src/routes) and [`player.tsx`](../apps/web/src/components/player/player.tsx) |
| Orbis service client, models and Listening Queue state (Swift, no simulator) | [`apps/apple/OrbisKit`](../apps/apple/OrbisKit) and [OrbisKit](#orbiskit) |
| Apple client and project specification | [`apps/apple/Orbis`](../apps/apple/Orbis) and [`project.yml`](../apps/apple/project.yml) |
| Siri, Shortcuts and Spotlight playback | [`apps/apple/Orbis/System/Intents`](../apps/apple/Orbis/System/Intents) and [Siri and Shortcuts](#siri-and-shortcuts) |
| What Spotlight finds | [`apps/apple/Orbis/System/Spotlight`](../apps/apple/Orbis/System/Spotlight) and [Spotlight](#spotlight) |
| Code Mode MCP server (`search` and `execute` over the API) | [`apps/mcp`](../apps/mcp) and its [README](../apps/mcp/README.md) |
| Rune desktop client | [`apps/rune`](../apps/rune) and its [README](../apps/rune/README.md) |
| Native fixture setup and HTTP client | [`scripts/native-lanes.mjs`](../scripts/native-lanes.mjs), [`seed-lane-audio.mjs`](../scripts/seed-lane-audio.mjs) with its audio faults and `/via` proxy in [`lane-audio-faults.mjs`](../scripts/lane-audio-faults.mjs), and [`LaneService.swift`](../apps/apple/OrbisUITests/LaneService.swift) |
| Domain terms and decisions | [GLOSSARY.md](../GLOSSARY.md) and [ADRs](adr) |

Resolve a filename with `rg --files <directory>` before reading it. Server HTTP tests live beside the implementation in `apps/server/src`; native fixture setup lives in the lane runner.

## Setup

Requires Bun 1.4.4 and Node.js 26. TypeScript 7 is pinned and patched with Effect diagnostics by the install preparation script. The audio node and disposable HTTP fixtures run on Bun.

```sh
bun install
bun run dev
```

`bun run dev` runs workspace development tasks. The server workspace starts the production audio node and requires its node environment. On a host with no node environment, such as an agent's worktree on Vanta, run the page and the API Worker with `bun run dev:stack` in `apps/web` instead; the [web README](../apps/web/README.md#develop) describes it and the web API configuration. Browser and native journeys start `scripts/fixture.ts` with disposable SQLite and keyed loopback HTTP.

### Server logs

The server writes one structured event per request when the request settles: request id, method, path with the query string removed, status, outcome, and elapsed time. An `Effect.log*` call made while handling a request is folded into that event instead of a second line.

Background work writes one event per job, named by its `job` field, such as `audio-download`, `download-canary`, or `tracklist`. A standalone event, such as a node link change, has an `event` field instead. An `Effect.log*` call made outside a request or a job becomes its own event. The [operation guide](../deploy/orbis-server/README.md#where-to-look-when-a-download-fails) lists the node, Group, and canary events.

The level tells a person whether to look:

- `error` marks a failed download, a failed playlist import, a canary source with no working backend, a node that failed to reconnect five times in a row, and a request that failed with a 5xx status.
- `warn` marks work that degraded but was handled, such as a lost backend, a failed details read or a lost node link, and a request refused with a 4xx status.
- `info` marks everything else, including a cancelled request or download.

An alert on any `error` from service `orbis` stays useful only while new code follows these levels.

A request that dies records `cause`: the error name and its message with query strings, bearer tokens, and credential-named pairs removed. A typed failure records its name only. Audio requests add an `audio` record; [the operation guide](../deploy/orbis-server/README.md#where-to-look-when-a-set-does-not-play) lists its fields.

Authorization headers, cookies, request bodies, source links, stream grants, and raw error stacks are never recorded, and credential-shaped values are redacted before output. Redaction follows key names, so a credential written as free text can still reach a line: treat logged free text as public.

`NODE_ENV` sets the event `environment`, which defaults to `development`. In production each event is one JSON line, where `info` goes to standard output and `warn` and `error` go to standard error; development prints readable lines. The wiring lives in `apps/server/src/logging.ts`. `createApp({ logging })` overrides the environment, quiets output (`silent`), or receives every event (`onEvent`), which the tests use.

A passing `GET /health` emits no event and no span: monitors and the Group's alarms send one every few minutes. A failed check still logs. A routed request's event carries the `traceId` and `spanId` of the router's server span, and a job wrapped in `withWideEvent` runs in a span named for its `job`. Events from `startJobLog` (the node's `audio-download` and `audio-analysis`), `logEvent`, the node's audio listener, the Group's `/recovery`, and requests refused before the router carry no trace IDs. Code reaches the current event through evlog/effect's `EvlogLogger` service, so `annotateWideEvent` and evlog's own `set` write to the same event.

`logging.otlp` also sends every event, after redaction, to an OTLP/HTTP collector such as SigNoz. Its `url` is the full logs URL, `component` sets the `orbis.component` resource attribute to `node`, `group`, or `canary`, and `headers` adds request headers. Every event has `service.name=orbis`. The node and the canary read the collector URL from `ORBIS_OTLP_LOGS_URL`, and the Group builds it from its SigNoz bindings. When no collector is set, events go only to the console, as in tests. Events wait in evlog's drain pipeline and go out in batches of up to 50, at least every 5 seconds. The Group passes `ctx.waitUntil` as `waitUntil`, so it stays awake until the queue is empty. A process that exits on its own calls `flushTelemetry()` first, so its queued events and spans reach the collector. The Group passes `flushTelemetry()` to `ctx.waitUntil` after each request and alarm.

With `otlp` set, evlog writes nothing to the console unless `silent: false` says so; the Group keeps Workers Logs that way. `tracingLayer(otlp)` sends Effect spans to `/v1/traces` beside the logs URL, with the same headers and resource attributes. A span keeps the URL path, replaces every query value with `REDACTED`, and records no headers. A failed span keeps what a failed request's event keeps in `cause`: the failure's name, and for a defect its cleaned message, never a stack.

## Checks

Run `bun run check` for cached lint, the lint rule baseline, the lint integrity check, knip, formatting, the bounded-read ratchet, the fixed-wait ratchet, the prose budget, the fence's own tests, TypeScript, tests, Effect diagnostics, and React Doctor. Its `test` task also runs the Rune client's gate, `apps/rune/scripts/check` (rustfmt, clippy, tests and scene goldens), which needs rustup and, on Linux, the `libxkbcommon0` and `libwayland-client0` runtime libraries. Turbo runs independent tasks in parallel, bounded by the available CPU count, and builds shared contracts before consumers. When those tasks pass, a second `turbo run e2e` runs the web journeys (`apps/web` `e2e`) alone: beside the other tasks, their servers and pages miss their time limits (PAL-2472). A failure in the first run skips the journeys. Turbo replays the journeys' last pass while nothing they read has changed: the files and variables that `@orbis/web#e2e` in [`turbo.json`](../turbo.json) lists, and the versions of Bun, Node, `ffprobe` and Chromium, which the `journey-tools` task writes to a file in the first run. When a journey reads something new, add it there and to [`scripts/journey-cache.test.mjs`](../scripts/journey-cache.test.mjs), which proves that each one starts the journeys again. A replay writes no screenshots; `bun run --filter @orbis/web e2e` always runs them. A journey that fails and then passes on the same code is a finding: file it with its output. `bun run check:force` bypasses task-cache reads. `bun run fix` applies Ultracite fixes; it is never cached.

React Doctor is the `doctor` task of `apps/web`: `bunx react-doctor@0.9.18 . --scope changed --base origin/main --blocking error`. It reports only the errors the checkout adds against `origin/main`, so `origin/main` must be fetched. The task is never cached, because its result depends on that ref.

Typechecks use separate incremental files so they do not race with builds.

### The fence

The fence (PAL-1543) puts rat-stack's first five principles into the checks, so the easy path is the right one. Each part runs in `bun run check`, so `bun run ci` runs it too.

- Hooks. `bun install` runs `prepare`, which patches TypeScript, tsrs and Oxlint with `@effect/tsgo` and, inside a git work tree, runs `lefthook install`. In a copy without `.git`, such as the folder `factory lease run` makes, `prepare` skips `lefthook install`. [`lefthook.yml`](../lefthook.yml) runs `bun run check` on each commit, at the `commit-msg` stage so the lint integrity check can read the commit's `Lint-weakened:` trailer, and the bounded-read ratchet and the lint integrity check on each push. On Vanta two full checks run at once, from commits and `bun run ci` together; the next says what it waits for and starts after 15 minutes at most. [`scripts/agent-guard.mjs`](../scripts/agent-guard.mjs), a Claude Code `PreToolUse` hook in `.claude/settings.json`, refuses `--no-verify` (also quoted, escaped or abbreviated), `git commit -n`, `LEFTHOOK=0` and `core.hooksPath`. It reads the command as shell words, so only the values of message options such as `-m` and `--body`, and heredoc bodies, count as text. When a hook fails, fix the failure or report it; never skip the hook.
- Bounded reads. [`scripts/check-bounded-reads.mjs`](../scripts/check-bounded-reads.mjs) (`bun run bounded-reads`) fails a database read in `apps/server/src` or `apps/api/src` with no row bound that [`scripts/bounded-reads.baseline.json`](../scripts/bounded-reads.baseline.json) does not list: a Drizzle `.select()` with no `.limit()` or `.get()`, or a raw `SELECT` with no `LIMIT`. Aggregate-only reads pass, and so do subqueries: a select that ends in `.as()` or is an argument of `inArray`, `notInArray`, `exists` or `notExists`. A wrapper that runs the read, such as `execute(...)`, does not exempt it. A listed read that is gone also fails until `--update-baseline` drops it, so the baseline only shrinks. Mark a read bounded another way with `// bounded-read: <why>` on its line or the line above.
- Swift concurrency. [`scripts/check-swift-concurrency.mjs`](../scripts/check-swift-concurrency.mjs) (`bun run swift-concurrency`, PAL-3073) fails a new unstructured `Task {`, `Task(…)` or `Task.detached` in a Swift file under `apps/apple/Orbis` or `OrbisKit/Sources` that declares an `@Observable` model, and a new `Task.sleep`, `Thread.sleep`, `usleep(` or `sleep(` in `OrbisTests`, `OrbisUITests` or `OrbisTVUITests`. Start a model's work from the view's `.task {}` or an awaited `async` method; make a test wait on the event, not the clock. Comments and strings do not count. [`scripts/swift-concurrency.baseline.json`](../scripts/swift-concurrency.baseline.json) lists the findings that were there before, by file and line text; a listed finding that is gone fails until `--update-baseline` drops it, so the baseline only shrinks. It runs on Linux and needs no Xcode.
- Fixed waits. [`scripts/check-fixed-waits.mjs`](../scripts/check-fixed-waits.mjs) (`bun run fixed-waits`, PAL-3950) fails a new `Bun.sleep(`, `Effect.sleep(`, bare `setTimeout(`, `sleep(` or `.waitForTimeout(` in a TypeScript or JavaScript test file: a `.test.` or `.spec.` file, a `test-` helper, or a file in an `e2e` or `test` folder. Make a test wait on the event (the promise, the callback, the emitted value, the DOM state), or move `TestClock` or fake timers; give a code path a short deadline option, as `shareArtworkTimeoutMs` does, rather than wait out the default. A member call such as `socket.setTimeout(` does not count, nor do comments and strings. Mark a wait that is right some other way with `// fixed-wait: <why>` on its line or the line above; the poll interval of `waitUntil` and `pollUntil` in `apps/server/src/test-http.ts` is the one such wait in the server tests. [`scripts/fixed-waits.baseline.json`](../scripts/fixed-waits.baseline.json) lists the 18 waits in the API and web journeys that were there before, by file and line text, and only shrinks, as the Swift baseline does.
- Host addresses. [`scripts/check-host-addresses.mjs`](../scripts/check-host-addresses.mjs) (`bun run hosts`, PAL-2046) fails a tracked text file that names a tailnet address (`100.64/10`), a `*.ts.net` name, or a home folder (`/home/<name>`, `/Users/<name>`). Code and tests use `example.test` names and documentation addresses such as `192.0.2.1`; docs use `<vanta-tailnet-ip>`, `<funnel-host>` and `~`. Real values come from the environment: the server schema reads Vanta's tailnet address with `tailscale ip -4`. List an exception with its reason in [`scripts/host-addresses.allow.json`](../scripts/host-addresses.allow.json); an entry that allows nothing fails.
- Lint. [`lint-plugins/orbis/index.mjs`](../lint-plugins/orbis/index.mjs), copied from the factory's PAL-1542 plugin, adds `orbis/fetch-needs-timeout`, `orbis/bounded-concurrency`, `orbis/no-shared-pending-cache`, `orbis/no-module-level-mutable-state` (the last two ported from rat-stack) and `orbis/directive-needs-reason`. `orbis/no-flag-read-by-string` is Orbis's own. Every lint or Effect diagnostic override names its rule and ends with ` -- <reason>`. An `Effect.cached` or `Cache.make` override names PAL-1546, which decides between them and rat-stack's completed-value cache.
- Type-aware lint. Oxlint runs with type information from tsrs and the `@effect/tsgo` `correctness` and `antipattern` presets, at error with `--deny-warnings`. `oxlint.config.ts` lists two ledgers that only shrink: Ultracite's type-aware rules that report today (PAL-1681), and Effect preset findings in older server files (PAL-1679).
- Effect diagnostics. Each `typecheck` script runs tsrs, which `@effect/tsgo` patches. `tsconfig.base.json` sets `ignoreEffectWarningsInTscExitCode: false`, so an Effect warning fails the typecheck, and lists the unstable Effect modules Orbis uses in `allowedUnstableApis`.
- Cherry-picked rules (PAL-2466, PAL-3243). `oxlint.config.ts` turns on, by name, the rules the factory runs from the plugins in [`lint-plugins/cherry-picked.mjs`](../lint-plugins/cherry-picked.mjs) (`eslint-plugin-ai-guard`, `@enfect/oxlint`, `oxlint-plugin-effect`, `@interfere/landmines` and the vendored [`lint-plugins/anti-slop-effect`](../lint-plugins/anti-slop-effect)), and five `effecttsgo` rules. Never a plugin's preset. [`scripts/cherry-picked-rules.test.mjs`](../scripts/cherry-picked-rules.test.mjs) lints one fixture per rule, in `lint-plugins/orbis/fixtures/cherry-picked` and `cherry-picked-typed`, and fails when a rule stops reporting a marked line. A new rule gets a fixture there.
- Lint rule baseline. [`scripts/lint-rules.baseline.json`](../scripts/lint-rules.baseline.json) lists, for each rule that came in with hits, the files that held them; `oxlint.config.ts` turns the rule off in those files only. One Oxlint pass serves `lint` and the baseline (PAL-3413): `bun run lint` ([`scripts/check-lint-baseline.mjs`](../scripts/check-lint-baseline.mjs) `--lint`) lints with the list off, writes the report to `.cache/lint/report.json`, and fails each hit the list does not hold and each lint directive in a listed file that names its listed rule. `bun run lint:baseline`, which turbo runs after `lint`, reads that report and fails a listed file with no hit left until `--update-baseline` drops it, so the list only shrinks. `--seed <rule>` lists a new rule's files, in the PR that turns it on.
- Lint integrity. `bun run lint:integrity` ([`scripts/check-lint-integrity.mjs`](../scripts/check-lint-integrity.mjs)) compares the branch with its merge base on `origin/main`. It fails a lint rule turned off, lowered or dropped, an added `ignorePatterns` entry, a removed JS plugin, a file added to the rule baseline for a rule that already ran, a task dropped from `check`, a check script removed from any `package.json`, a dropped `--deny-warnings`, an added `|| true` or `--passWithNoTests`, an added suppression with no ` -- <reason>`, and an added skipped test with no `// quarantine: PAL-N <why>` above it. A `Lint-weakened: <why>` trailer on a commit of the branch accepts its findings.
- Prose budget. [`scripts/check-prose-budget.mjs`](../scripts/check-prose-budget.mjs) (`bun run prose-budget`, PAL-3343) fails when `AGENTS.md` or a tracked `.agents/skills/*/SKILL.md` grows past its byte count in [`scripts/prose-budget.baseline.json`](../scripts/prose-budget.baseline.json), has no budget, or falls more than 2,000 bytes under it. `--update-baseline` writes the current sizes and refuses while a file is over, so the budget only shrinks.
- Knip. `bun run knip` fails an unused file, dependency, binary or unresolved import, as [`knip.jsonc`](../knip.jsonc) sets. Unused exports and types touch 28 files, so the check leaves them out until a later issue takes them.
- Flags. `bun run flags:check` fails when `flags.json` is malformed or not canonical, a generated file is stale, or no code reads a declared flag. `orbis/no-flag-read-by-string` refuses a `getBooleanValue` call outside `flags.gen.ts`. See [Feature flags](#feature-flags).
- [`scripts/fence.test.mjs`](../scripts/fence.test.mjs) (`bun run fence`) runs real Oxlint on `lint-plugins/orbis/fixtures`, plants unbounded reads, host details and hook bypasses, fails a Swift player that the line after it does not mute (PAL-4459), and type-checks a planted floating Effect, Effect warning and type error with tsrs.
- Root script tests. `bun run test:scripts` (PAL-2438) runs the root `node --test` files: `scripts/smoke-cobalt.test.mjs`, `scripts/design-tokens.test.mjs`, `scripts/local-ci.test.mjs`, `scripts/cherry-picked-rules.test.mjs`, `scripts/check-lint-integrity.test.mjs`, `scripts/check-lint-baseline.test.mjs`, `scripts/check-prose-budget.test.mjs`, `scripts/privacy-manifest.test.mjs`, `scripts/journey-cache.test.mjs`, `scripts/native-lanes.test.mjs` and `scripts/held-ports.test.mjs`. The last two start the lane's real services, with stand-ins for the Xcode tools. The privacy manifest test fails when the Apple app or its share extension calls a required-reason API that its `PrivacyInfo.xcprivacy` does not declare, or declares one it does not call. The local CI test replaces `factory` with a stub through `FACTORY_CLI`, so it never waits on a real Mac lease.

### Local CI

Orbis runs no GitHub Actions of its own. GitHub's own Dependabot and CodeQL default setup run on GitHub-hosted runners; CodeQL scans each pull request and each push to `main`. CI is one local command on a clean checkout of the commit to check:

```sh
bun run ci                  # Linux checks here, macOS checks on a leased Mac
bun run ci --mac-host mac   # pin the lease to a Mac host: cortex or mac
bun run ci --no-status      # run the checks, post no status
```

[`scripts/local-ci.mjs`](../scripts/local-ci.mjs) runs:

- `bun install --frozen-lockfile`, Playwright's Chromium, and `bun run check`. The HTTP download tests need `ffprobe` on `PATH`.
- React Doctor on `apps/web`, failing on an error that the commit adds against `origin/main` (`--base` changes the ref).
- At the same time, the macOS checks. From Linux, the run takes one Xcode lease with `factory lease run --needs xcode` (PAL-1336), which copies the checkout to a Mac, and runs there `bun run native:format`, the unsigned Orbis app build with OrbisTests (PAL-3270), and `swift test` for `OrbisDesign` and `OrbisKit`. `--mac-host` adds `--host` to pin the lease host. On a Mac with no `--mac-host`, it runs the same checks in the checkout. A test that fails on `main` is skipped by name in `knownFailures` until its issue closes.
- The macOS skip (PAL-3264). When the diff from the merge base with `--base` touches nothing under `apps/apple/`, nor `scripts/local-ci.mjs`, `scripts/native-lanes.mjs` or the root `package.json` (`macInputs`), the run skips the macOS lane, takes no Mac lease, and the status description says so. A diff that reaches the lane only through `package.json` runs it without the app build (`appInputs`). With no merge base, or no diff, every step runs.

When every step passes, it posts the commit statuses `local-ci` = `success` and `verify` = `success` on `HEAD`, so push the commit first. Run the gate from a git worktree, not a separate clone: worktrees share Turbo's cache, and a clone starts with an empty one. A green `local-ci` status is the "checks green" signal for review. `verify` is the status the factory's merge rule reads on every product repo; for Orbis it is the same run. A failed run posts nothing. The verify skill, [`.agents/skills/verify`](../.agents/skills/verify/SKILL.md), runs this command for workers and reviewers and reads both statuses back.

Lint also runs seven rules from the t3code oxlint plugin, vendored in [`lint-plugins/t3code`](../lint-plugins/t3code) and scoped in [`oxlint.config.ts`](../oxlint.config.ts). A suppression comment needs a reason, a test registers cases with `test.each`, and a test sets no per-test timeout (the server test script sets one ceiling).

Individual checks and packaging remain available:

```sh
bun run typecheck
bun run test
bun run build
bun run format:check
```

## Feature flags

Finished work in `apps/apple`, `apps/web` or `apps/raycast` merges without a flag and ships in the next TestFlight build or web deploy. Use a flag for risky work, such as audio playback, or for a big change that lands in pieces. `flags.json` at the root declares each flag; its shape is `FlagFile` in the factory's `packages/flags`, and `flags.schema.json` is generated from it for editors. The declared `state` is the value every build compiles in.

1. Add the flag to `flags.json` with `"state": "off"`, `"onAt": null` and `"removeBy": null`, then run `bun run flags generate`. It rewrites `flags.json` in canonical form and regenerates `apps/apple/Flags/Flags.gen.swift` and `apps/web/src/flags.gen.ts`.
2. Read it through its accessor: `Flags.client.getBooleanValue(.roundsV2)` in Swift, `flags.roundsV2()` in the web app. An undeclared flag does not compile, and `bun run flags:check` fails while no code reads a declared flag.
3. Leave `state` alone. When the issue is Live, the factory opens the PR that turns the flag on. Prove it on that branch: the full journeys pass with the flag declared on, and `verify` is `success`. Then Gandalf merges it; Parth is not asked. A change to `apps/apple` ships an internal TestFlight build, so that merge is the release.

Every build reads the declared states, internal TestFlight included. A Debug build launched with `-flags all-on` reads every flag as on, and with `-flags <key>` that flag alone (`apps/apple/Orbis/Flags.swift`). The generated Swift sits in `apps/apple/Flags/`, outside `Orbis/`, because its indentation is not this repo's swift-format style; `project.yml` adds it to the app target. `scripts/flags/flags.bundle` is the factory's `flags` CLI; [its README](../scripts/flags/README.md) says how to rebuild it.

## Verification lanes

Build shared contracts and the MCP package before running a focused lane from the repository root. The server's type check reads `@orbis/mcp` types from its `dist`:

```sh
	bun run --filter @orbis/contracts build
	bun run --filter @orbis/mcp build
```

| Change | Command from repo root | Evidence and prerequisites |
| --- | --- | --- |
| Bun HTTP handlers | `bun run --filter @orbis/server test` | Real database HTTP tests in `apps/server/src`; retain command output for failures |
| Orbis Link page and preview image | `bun scripts/share-preview.ts --out <directory>` | Writes the PNG, page HTML, and render times for a fixture Set; add `--serve` to keep it answering for curl |
| Cloudflare Group and audio node | `bun run --filter @orbis/api test` | Workerd journeys write `.cache/api-group`, `.cache/audio-node`, `.cache/api-analysis`, `.cache/api-grants`, and `.cache/api-recovery`; requires ffmpeg and ffprobe |
| `orbis-analyze` against the reference Sets | `uv run --frozen --project apps/server/analysis python -m orbis_analysis.check_reference <audio dir> <out dir>` | Needs the four reference Sets' Retained Audio and `ORBIS_ANALYZE_CHECKPOINT`; about an hour at `nice 19` on a busy Vanta |
| Group data transfer | `bun run --filter @orbis/api test:transfer` | See [data transfer](data-transfer.md) for restore and comparison artifacts |
| Web client | `bun run --filter @orbis/web e2e` | Production browser journeys and artifacts listed in [web verification](../apps/web/README.md#verify-the-migration); install Chromium with `bun x playwright install chromium` |
| Rune desktop client | `apps/rune/scripts/check` | Press tests and scene goldens in `apps/rune/goldens`; for a live window, `apps/rune/scripts/stand-in` (see the [Rune README](../apps/rune/README.md#against-a-stand-in-orbis)) |
| OrbisKit: service client and Listening Queue state | `swift test --package-path apps/apple/OrbisKit` | Runs on Linux or macOS with no simulator and no Mac lease; `bun run ci` runs it on both |
| Apple client | `bun run native:lanes --journeys` | Simulator journeys; see [native clients](#native-clients) for outputs and required tools. Add `--tvos` for the Apple TV journey |

These local checks use disposable storage. Record production acceptance separately on the issue.

The server's expect tests print a flow as text, one `request  -> answer` line per step, into a `toMatchInlineSnapshot()` beside the steps; `transcript` in `apps/server/src/test-http.ts` renders the lines. When a behavior change is intended, accept the new text with `bun run --filter @orbis/server test:update`, then read the snapshot diff before you commit it. `CI=true bun run --filter @orbis/server test` fails on any snapshot that is not committed.

### Retain verification evidence

Before rerunning a lane, copy its logs, result JSON, screenshots, and result bundles to a unique directory for that run. Native runs replace `apps/apple/DerivedData/result.xcresult` and the screenshot output directory. Preserve the xcresult and console output even when a failed run exports no screenshots.

Record the commit, exact command, target platform and simulator ID, result, and artifact path together. For a failure, include the failed test and source line from the log or result bundle. Link this record from the issue or PR so the next agent can find it without reading the session history. Keep credentials out of artifacts.

## OrbisKit

`apps/apple/OrbisKit` is a Swift package with no UI framework. It holds what talks to the service and what the Listening Queue knows, so `swift test` covers it on Linux or macOS with no simulator (PAL-2196). The app, the share extension and the `orbis` command line tool depend on it; the precedent is ShadowfaxKit in Shadowfax.

- `OrbisClient`, `OrbisError` and the models (`SavedSet`, `ListeningQueue`, and the rest of the service's contract).
- `ListeningQueueStore`: the queue's state and its rules. Mutations run one at a time in the order asked, only the newest mutation's answer is published, an answer that arrives after a sign-out is dropped, and a mutation queued under one key is never sent under another. At the end of a Set the queue on show moves on before the service answers (PAL-4350): `AppModel` starts the next Set at once, sends the end behind it, and holds it until it lands. The service's answer replaces the queue on show; it also replaces the Set that plays, but only in its first 10 s. `AppModel` owns one and starts and stops the player from what it answers.
- `LibraryCopyStore`: one file with what the service last answered for the library, Playlists, queue, Collections and Heavy Rotation, for the one Person signed in (PAL-4294). For each Playlist whose members the service has sent, it also keeps their ids, in order, so a Playlist's page and its CarPlay list open on them; a change to those members reads the Playlist first. Nothing kept waits for the network, also when a service takes the request and never answers. With no copy and no network, a first read shows its failure while it waits. `AppModel` reads it before the first frame, then reads all five from the service at once in `readFirstScreens`. The file names its owner by a digest of the address and the key; another owner, another `version` or a damaged file is no copy. It is in Application Support, or Caches on a TV, outside backups, and readable on a locked device after the first unlock. Two small files beside it hold the places (PAL-4352) and the ends of Sets (PAL-4350) that the service has not confirmed, because a place changes every 5 s while a Set plays with no network. Signing out erases all three, cancels the reads still out and empties `URLCache`. Raise `version` when a stored field changes its meaning.
- `ServiceClock` and `UnsentPlace`: which device's Playback Position counts (PAL-4361). The place heard last does, by the service's clock. The app works that time out from the `Date` header of the service's answers and `ContinuousClock`, never from the device's wall clock, and keeps it with each place and each end of a Set the service has not confirmed. `Date` has whole seconds, so of two devices within about a second either can win. A service or a place with no time falls back to seconds: a place other than the last one this device knew is another device's, and counts.
- `OrbisKitTesting`: `StubProtocol`, which answers `URLSession` requests from a test, and `Fixtures`. The app's unit tests use it too.
- `orbis`: a command line tool over the same client and store, for checking a queue by hand. It reads the device key from `ORBIS_TOKEN` and the address from `ORBIS_ADDRESS`, so the key is not in the process list:

```sh
ORBIS_TOKEN=<device key> swift run --package-path apps/apple/OrbisKit orbis queue
ORBIS_TOKEN=<device key> swift run --package-path apps/apple/OrbisKit orbis play <set-id>
```

The Linux build leaves out the two uses of `URLSession.bytes(for:)`, the event stream and the diagnostics upload, because swift-corelibs-foundation does not have it. The macOS run in `bun run ci` compiles them. Everything the app shows or plays stays in the app target: `AudioPlayer`, the engines, SwiftUI and Keychain code. A queue test belongs in OrbisKit unless it needs the player; `OrbisTests/QueueTests` holds the ones that do.

`bun scripts/orbis-cli-smoke.mjs --out <file>` runs the tool against the real service: it starts the lane's disposable service and audio seed, files two Sets, and writes one `$ orbis ...` line and its output per step. It needs no simulator and no Mac, and the transcript is its artifact.

## Native clients

`apps/apple/Orbis` builds one SwiftUI app for iOS, macOS, and tvOS from an xcodegen specification. The generated project and derived data are not tracked. Native lanes require macOS, Xcode, xcodegen, and an available simulator. Use the configured device host when working from Linux.

```sh
bun run native:lanes                     # unit tests and native journeys against a temporary service
bun run native:lanes --unit              # unit tests only
bun run native:lanes --tvos --journeys   # the Apple TV journey on the Apple TV simulator
bun run native:lanes --tvos --unit       # unit tests on the Apple TV simulator
```

A lane starts a temporary Orbis service with its own database and trust store, pairs a device, generates the project with that address and token, runs the tests, and exports the screenshots the journeys attached. Open the generated `apps/apple/Orbis.xcodeproj` in Xcode. Build output and `result.xcresult` live under `apps/apple/DerivedData`.

The `Orbis` scheme is iOS and macOS; the `OrbisTV` scheme builds the same app for tvOS with `OrbisTests` and the `OrbisTVUITests` journey, which drives the TV with the Siri Remote. The TV's screens live under `apps/apple/Orbis/TV`, and the phone and Mac screens the TV replaces are listed in `project.yml` under `EXCLUDED_SOURCE_FILE_NAMES[sdk=appletv*]`. A `--tvos` lane seeds silent audio and terminates the app when it ends, so a playback check never sounds in the room; playback is proven by the screen's own state. Its service gives an Approval Request 12 seconds instead of 2 minutes (`ORBIS_FIXTURE_APPROVAL_LIFETIME_MS`), so `TVSignInJourney` sees the signed-out TV replace an expired code, and approves the new one through the lane service.

Full and unit lanes run `bun run native:format` first. Journeys-only and `--only` runs leave that check to unit lanes and `bun run ci`. The style command checks Swift sources with the Xcode toolchain's swift-format against `apps/apple/.swift-format`. swift-format ships with Xcode, so the native style gate needs no install. The check writes nothing; to fix drift, run `xcrun swift-format format --in-place` on the changed files.

Playback reliability checks use real AVPlayer instances, a real HTTP service, and a generated ten-minute Ogg file. They require ffmpeg. Repeat `--only` to select several suites in one run:

```sh
node scripts/native-lanes.mjs --only OrbisTests/PlaybackReliabilityTests --only OrbisTests/StreamingPlaybackTests --out ~/.cache/orbis-playback-evidence/run
```

The streaming fixture can withhold and release response bytes. Its tests retain raw player time, monotonic time, buffer ranges, and playback state as JSON attachments. They check actual seek landing and recovery in both directions on the media timeline. The recovery UI journeys also remove and restore Retained Audio before retrying Play from Set detail and Now Playing.

`AudioPlayer` plays a Set through a `PlaybackEngine`: `AVPlayerEngine` for Retained Audio, and `MusicKitEngine` for an Apple Music Set ([ADR 0021](adr/0021-apple-music-mixes.md)). The MusicKit engine queues the album's songs in `ApplicationMusicPlayer` and reports one clock for the whole mix; `ApplicationMusicPlayer` then owns the audio session, Now Playing, and the remote commands. MusicKit plays out of process, and its start interrupts an active audio session of Orbis's, so `AudioPlayer` brings up no session of its own for an Apple Music Set (PAL-1160). MusicKit catalog reads and playback do not run in the simulator. `OrbisTests/AppleMusicPlaybackTests` checks the mix-time arithmetic and the engine handover with a fake engine, the `AppleMusicUITests` journey checks the access prompt and the Open in Apple Music fallback, and `TVSetDetailJourney` checks the same prompt on the TV, where the Set page says to open Apple Music instead; playing a real mix needs a device with an Apple Music subscription.

The player writes what it does to the unified log under subsystem `app.orbis`, category `player`: each play with its start and the service's length, item readiness and failures with the stream's error log, waits with their reason, stalls, and every seek with where it landed. A Set's id is hashed and titles, addresses and the token are never written. Follow it on a Mac, or a device attached to one, with:

```sh
log stream --level debug --predicate 'subsystem == "app.orbis" AND category == "player"'
```

For a reported jump or repeat, compare `Command seek`, `Seek completed`, `Time jumped`, and `Timeline discontinuity` with the numeric buffer and access records. A generation identifies one player item and a seek number identifies an app-requested seek. A discontinuity compares actual media time with monotonic time during uninterrupted playback. These records can distinguish requested seeks from unexplained timeline movement; they cannot prove that the audio file contains no repeated sound.

### Siri and Shortcuts

`apps/apple/Orbis/System/Intents` holds the App Intents behind Siri, Shortcuts, Spotlight and the Action button, on iOS and macOS. Each `perform()` is one call into `IntentPlayback`, which plays only through `AppModel`, as CarPlay does, and turns what became of the play into an `IntentFailure` that Siri speaks. An intent gives up after 25 seconds, because the system stops it at about 30. It then stops only a play that an intent started and no other intent still waits for (`IntentPlay`).

- `OrbisShortcuts.register` runs in `OrbisApp.init`, so an intent works in an app started with no window. It gives the intents the one model and tells the system the names to listen for whenever the library, the Playlists or the sign-in changes.
- `SetEntity` and `PlaylistEntity` answer from the library the model holds, or its kept copy. People's shortcuts save the type names and the ids, so never rename an intent, a parameter or an entity.
- `Schemas27.swift` holds the audio schemas of iOS 27 and macOS 27. The build checks their shapes only after all Swift compiles, in its `ExtractAppIntentsMetadata` step.
- An intent never asks for Apple Music access: a question with no window may never be seen. It says to play the Set once in the app.

`OrbisTests/AppIntentTests` calls each intent in memory. `OrbisUITests/AppIntentsUITests` runs them through the system with `AppIntentsTesting`, and skips below iOS 27; lease its simulator with `--except siri,search --keep com.apple.linkd`. A leased simulator starts without `linkd`, the daemon that lists an app's intents, and without its search. Neither hears a phrase: say those to a device.

### Spotlight

`apps/apple/Orbis/System/Spotlight` puts the Library in the device's search on iOS and macOS (PAL-4558), and `OpenSetIntent` and `OpenPlaylistIntent` open what a person taps. An artist has no page in Orbis, so an artist's name finds the Sets they play.

- Indexed: each Set's shown title, who plays, its length, and its cover when that is on the device already; each Playlist's name and count. Never an address, a key or a file path.
- `Spotlight` follows the model and `SpotlightIndex` writes only what changed, 100 items to a batch. A list that has not arrived changes nothing. A cover that arrives after its Set was written goes in at the next launch.
- The ledger in Caches holds a digest of each item and the stamp of the last batch, which the index holds too. When they differ, or the key is another Person's, the index is emptied and filled again.
- Signing out stops an update after its batch and empties the index. If the app closes first, as with Cmd-Q on the Mac right after a sign-out, or three tries fail, the next launch empties it before it writes anything.

`OrbisTests/SpotlightTests` runs all of it on an index in memory, and `AppIntentsUITests` asks the system's own, on a simulator leased as [above](#siri-and-shortcuts). Look at the results themselves on a device.

### Mac hosts

Run each Xcode or simulator step on a Mac host (Cortex or the MacBook) through `~/.local/share/factory/bin/factory lease run`; `factory lease run --help` lists its flags. On Anvil, update `~/Developer/factory` to `origin/main`, run `bun install` there, and use `FACTORY_LEASE_LOG=vanta bun ~/Developer/factory/apps/observer/src/cli/main.ts`.

```sh
~/.local/share/factory/bin/factory lease run --needs simulator --device "iPhone 17 Pro" -- \
  sh -c 'bun install --frozen-lockfile && bun run --cwd packages/contracts build && node scripts/native-lanes.mjs --journeys --only OrbisUITests/PeopleUITests --udid "$LEASE_SIMULATOR_UDID"'
```

To hold a simulator only while tests run, build under an Xcode hold, then test on that Mac (PAL-2257). The test step reuses the build in the same folder. Give both steps the same lane options:

```sh
f=~/.local/share/factory/bin/factory
$f lease run --hold --wait-up-to 3h --needs xcode   # in the background; prints { lease }
$f lease run --lease <lease> -- sh -c 'bun install --frozen-lockfile && bun run --cwd packages/contracts build && node scripts/native-lanes.mjs --build-for-testing --journeys --only OrbisUITests/PeopleUITests --name "iPhone 17 Pro"'
$f lease run --lease <lease> --needs simulator --device "iPhone 17 Pro" -- \
  sh -c 'node scripts/native-lanes.mjs --test-without-building --journeys --only OrbisUITests/PeopleUITests --udid "$LEASE_SIMULATOR_UDID"'
$f lease release <lease>
```

- The lease copies the checkout to the issue's `~/.cache/agent-scratch/sat-orbis-<issue>/` folder on the Mac host, which stays until the PR merges. The first copy has no `node_modules` or `dist`, so the command runs `bun install` and builds `@orbis/contracts`.
- `factory journeys` reads `simulator-scope.json`. Run the full `--journeys` suite only when it names the whole `OrbisUITests` target; it tests on two clones in parallel, each with a service, a Person and a database of its own. A `tvos` line runs `node scripts/native-lanes.mjs --tvos --journeys` on `Apple TV 4K (3rd generation)`.
- Add a rule to `simulator-scope.json` when you add a journey class or an app file. `node scripts/check-simulator-scope.mjs`, which `bun run fence` runs, fails when a glob matches no file, or when a file's rules leave out the tests of another rule whose files use a type it declares; give the declaring file a rule with those tests. The tvOS app builds every file in `Orbis/` except those `project.yml` lists in `EXCLUDED_SOURCE_FILE_NAMES[sdk=appletv*]`, so shared code that the TV screens reach names `OrbisTVUITests`. A named rule hides the iOS fallback, so a file that had only the fallback also needs an `ios` rule with `OrbisUITests`.
- `LayoutUITests/testMainScreensInLandscape` runs only on an iPad, so it skips on the lease devices.
- Cortex takes Xcode steps only, such as `--needs xcode` for `--unit --macos` or `swift test`. Simulators go to the MacBook, which holds 2 booted simulators at most and takes tests only from 23:00 to 09:00 America/Los_Angeles, or when Parth opens it. On the 8 GB Cortex, run one journey class at a time.
- A wait over 30 min exits 75 and prints why; report that reason on the issue.
- An internal TestFlight build goes through `scripts/testflight/upload.sh all`: each platform archives under its own Xcode lease, ahead of waiting tests, and uploads after it. Its header lists the options.
- For a UI check by hand, hold the simulator: [Verify the Apple UI](agents/ui-verification.md).

### Background refresh

iOS may wake the iPhone app while it is closed, so that a change made on another device is there the next time it opens (PAL-4561). `apps/apple/Orbis/System/Background/Refresh.swift` books the wake-up and does the work: `AppModel.readFirstScreens(listsOnly:)`, which keeps its answers in the library copy the next launch opens on, and then covers.

- The app books one request, `app.orbis.client.refresh`, when it leaves the screen with somebody signed in, and again at the start of each wake-up. A new booking replaces the pending one. Never rename the id; it is also in `Info.plist`.
- A wake-up comes 4 hours after the booking at the soonest, so there are at most 6 a day. iOS decides, from how the app is used, and may give none. It gives none while Background App Refresh is off, or after the person swipes the app away in the app switcher until they open it again.
- A wake-up has about 30 seconds. When iOS stops it, a list that has not arrived stays as it was.
- It never fetches audio, touches the player or writes to the service. Signing out cancels the request and drops what a wake-up still has in flight.

| Network | Read |
| --- | --- |
| Low Data Mode, or none | Nothing |
| Mobile data, a hotspot, or one the system does not name | Library, Heavy Rotation, Playlists, queue and Collections |
| Wi-Fi or a cable | The same lists, then the small covers of at most 20 Sets that have none on the device, newest first, 4 at a time |

`OrbisTests/BackgroundRefreshTests` covers the work with a stand-in for iOS, whose scheduler refuses every request on a simulator. To see a real wake-up, run the app on an iPhone from Xcode, sign in, go to the Home Screen so that the app books, pause in the debugger, and enter this, then continue:

```text
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"app.orbis.client.refresh"]
```

`_simulateExpirationForTaskWithIdentifier:` with the same id stops it early. Both are private calls for the debugger only: never put them in the app. A refused booking is logged under subsystem `app.orbis`, category `refresh`, with its error code.

### Playback reports

On iPhone or Mac, open Settings and choose Copy Playback Report after a playback problem. The action builds JSON at tap time, including a fresh player snapshot and recent typed playback events from the current app run. Closing Orbis loses the report. Signing out clears it.

The report holds up to 256 entries in chronological order and states how many entries were evicted or omitted at export. Routine samples are evicted before command and incident records. If the complete UTF-8 output exceeds 256 KiB, export removes routine samples, then keeps the largest newest suffix of the other records that fits. There is no fixed time window. Each entry has wall time, `uptime` (monotonic seconds since this run of the app began), player generation, seek number, normalized state and waiting reason, actual and displayed media time, audio-session readiness, pending seek state, up to eight finite buffer ranges, and the latest numeric access-log counters. The device's own uptime tells when it last started, so it is never in a report; an app from before PAL-4334 sends it as `uptime`, and the relay accepts both. The tap-time snapshot has its own wall and monotonic timestamps so it can be compared with server logs even when playback has been paused for a long time.

Commands record `app`, `systemRemote`, `internalOperation`, or `automatic` only when the caller is known. `automatic` marks the player acting on its own: a `reload` after a network failure (`url:` error), or once the network is back when the item failed without one, a `reload` one or two seconds after a media services reset that stopped wanted sound, and a `reload` after a stall that has not recovered within 20 seconds (a media clock that stands still for 3 to 4 seconds while the player says it plays counts as a stall), which it records first as `stallUnrecovered` (SigNoz `playback.stall_unrecovered`, WARN) with the buffer in its snapshot. A Set that has sounded goes on trying through a stall or network failures, with gaps that double from 20 seconds after a stall and from 2 seconds after a failure up to a minute. One that never sounded since Play tries once more, and ends in the Failed state with "The audio stopped loading." when the reload fails or does not play within another 20 seconds. Without a network the 20 seconds wait. With the audio cache on, AVPlayer sees no network fault behind the cache's loader. The loader hands over a page still on its way in pieces of 16 KB or more, because AVPlayer's clock runs on over silence when an Ogg body trickles in. When a connection drops within a page, the next one goes on from the bytes that came. The loader also tells the player once the network has given it nothing for about 30 seconds; a Set that is silent then takes it as a network failure, and one that still sounds plays on. Wanted sound that has been silent for five minutes, counted in real time so that a suspended app counts too, ends in the same Failed state and never starts by itself later. On a locked phone the wait is shorter in practice: iOS suspends an app that makes no sound once its background time is up, which is about 30 seconds and Apple does not promise a number, and a suspended app cannot load anything until the person opens it. Thirty seconds of sound makes the gaps short again. `systemRemote` covers the system command center and does not identify the Lock Screen, Control Center, a headset, or a car. Activation entries show the model generation, desired sound, optional media target, outcome, and request duration without naming a Set. A seek command followed by a matching seek result shows an app-requested move. A time jump or timeline discontinuity without that seek evidence is a player or stream observation, not proof of an audible skip.

The existing half-second media-time observer adds a periodic snapshot at most once every five seconds. AVPlayer may stop that observer while media time is paused or waiting, so these samples are best effort rather than a wall-clock heartbeat. Waiting and stall transitions are recorded when their callbacks arrive, and Copy always adds the current snapshot without a second timer.

The schema accepts fixed enums, booleans, counts, and finite numbers. Unknown numbers encode as `null`. The optional snapshot fields `network` (`{path, expensive, constrained}`) and `carPlay` record the current network path and whether CarPlay is connected; batches from older apps omit them. The snapshot carries the playing Set id and nothing else that names content. It excludes titles, service addresses, tokens, device or account names, SDK error descriptions, error comments, and failure messages. Errors use a fixed domain category and numeric code. App version, build, OS name, and OS version are the only report metadata.

While signed in, Orbis also sends playback diagnostics automatically through the authenticated `/api/diagnostics/playback` relay to SigNoz. Delivery keeps its own queue of unsent entries, separate from the report's ring, so a sample the ring evicts on arrival is still sent. Every five seconds it sends the oldest unsent entries, at most 32 entries or 64 KiB, and holds one request at a time. On cellular it holds them for a minute, so the radio can rest, unless one is a fault or they fill a request. Each session uses a new run UUID. Signing out cancels delivery before clearing the report. Delivery failure does not change playback or add a playback error.

Delivery is at least once. An entry stays queued until the Group answers 200. After a transport failure, a timeout, a response that is not a receipt, or 408, 429, 502, 503 or 504, the same entries are sent again, after a wait that doubles from five seconds to a minute (or the `Retry-After`, if longer). A batch the collector stored without the app hearing back therefore arrives twice; the run UUID and sequence identify the copies. Any other status refuses the batch for good, and 401, 403, 404 or a `Retry-After` over 300 seconds stops delivery. Entries are lost only in two cases, and the app names each one in the `lost` ranges of a later batch, once: the Group refused their batch, or the queue held more than 1,024 unsent entries and evicted the oldest. The queue stays in memory, so app exit loses it, unnamed.

The relay validates the full fixed Codable shape, rejects unknown fields, and bounds the streamed body. Its exporter allows two active requests per app instance with no queue and gives the collector five seconds. SigNoz receives resource attributes `service.namespace=orbis`, `service.name=orbis-apple` (or `orbis-rune` for a batch whose `metadata.client` is `rune`, from the Rune desktop app), `service.version`, `app.build_id`, `os.name`, `os.version`, and `deployment.environment.name` (`production` on the Worker, `development` on the fixture server). Each record has `session.id` (the run UUID), `orbis.sequence`, `event.name`, `orbis.set_id` when known, the snapshot's `playback.*` fields, event-specific `playback.*` attributes such as `playback.seek.duration`, `error.type` as `<domain>:<code>`, and a fixed JSON body containing the decoded snapshot and event. The relay writes one `playback.loss` WARN record for each range the app declares lost, with `playback.after_sequence`, `playback.through_sequence` and `playback.lost_count`; the range is `(after, through]`. It never infers loss from a gap between batches, because such a gap can be a batch the collector stored without the app hearing back. Deploy a Group that accepts `lost` before an app build that sends it: an older Group refuses a batch that names a loss. The relay also accepts five timing entries that show where the time goes from a tap to a visible change. Each is a fixed JSON shape under `event`:

- `playHeld` `{"_0":{"reason"}}`, with `reason` one of `isCheckingResume`, `pendingSeek`, `seeking`, `sessionNotReady`, `itemNeedsReload` or `activationPending`: SigNoz `playback.play_held` with `playback.reason`.
- `soundStarted` `{"_0":{"msSinceCommand"}}`: `playback.sound_started` with `playback.sound_started.ms`.
- `download` `{"_0":{"phase":"tapped"}}`, `{"_0":{"phase":"answered","ms","status"?}}` or `{"_0":{"phase":"shown","capsule"}}`, with `capsule` one of `queued`, `downloading` or `failed`: `playback.download` with `playback.phase`, `playback.download.ms`, `playback.download.status` and `playback.download.capsule`. An `answered` entry without a 2xx `status`, and a `shown` `failed` entry, are WARN.
- `scrub` `{"_0":{"phase":"began"}}` or `{"_0":{"phase":"ended","dragMs","valueChanges"}}`: `playback.scrub` with `playback.phase`, `playback.scrub.drag_ms` and `playback.scrub.value_changes`.
- `api` `{"_0":{"route","ms","outcome","status"?,"bytes"?,"notModified"?}}`, with `route` one of the templates `PUT /queue/active`, `GET /queue`, `POST /sets/:id/audio/download`, `GET /sets`, `GET /playlists`, `GET /collections` or `GET /heavy-rotation`, and `outcome` one of `ok`, `httpError`, `transport`, `timeout` or `cancelled`: `playback.api` with `playback.api.route`, `playback.api.ms`, `playback.api.outcome`, `playback.api.status`, `playback.api.bytes` and `playback.api.not_modified`. An outcome other than `ok` is WARN.

Times in the five timing entries are milliseconds, unlike the seconds in `seekResult`, `activation`, `setLeft` and `audioCache.secondsAhead`. `status` is an HTTP status from 100 to 599, absent when no response arrived. `bytes` is a non-negative count and `notModified` is a boolean, both absent when the client has no value. Each phase accepts only its own fields. Deploy a Group that accepts these entries before an app build that sends them: an older Group refuses the whole batch. Collector credentials stay on the server; [Worker configuration](../apps/api/README.md#worker-configuration) names its bindings.

The relay also accepts the diagnostics entries below, each a fixed JSON shape under `event` with the same strict decoding:

- `network` `{"_0":{"path","expensive","constrained"}}`, with `path` one of `wifi`, `cellular`, `wired`, `other` or `none`, and both booleans: `playback.network` with `playback.network.path`, `playback.network.expensive` and `playback.network.constrained`. Sent at start and on each change.
- `surface` `{"_0":{"surface","phase"}}`, with `surface` one of `carPlay`, `phone`, `tv`, `mac` or `desktop`, and `phase` one of `connected` or `disconnected`: `playback.surface` with `playback.surface` and `playback.phase`.
- `appOpened` `{"_0":{"start","key","librarySource","msToLibrary"?}}`, with `start` one of `cold` or `warm`, `key` the sign-in key read result `found`, `none` or `unavailable`, `librarySource` one of `disk`, `network` or `none`, and optional `msToLibrary`: `playback.app_opened` with `playback.app_opened.start`, `playback.app_opened.key`, `playback.app_opened.library_source` and `playback.app_opened.ms_to_library`.
- `audioCache` `{"_0":{"result","bytes","secondsAhead"?}}`, with `result` one of `hit`, `partial`, `miss`, `prefetched` or `evicted`, `bytes` a non-negative count, and optional `secondsAhead`: `playback.audio_cache` with `playback.audio_cache.result`, `playback.audio_cache.bytes` and `playback.audio_cache.seconds_ahead`.
- `setLeft` `{"_0":{"secondsHeard","reason"}}`, with `reason` one of `finished`, `skipped`, `replaced` or `stopped`: `playback.set_left` with `playback.set_left.seconds_heard` and `playback.set_left.reason`.
- `opened` `{"_0":{"from"}}`, with `from` one of `home`, `library`, `playlist`, `collection`, `search`, `queue`, `tag`, `creator` or `carPlay`: `playback.opened` with `playback.opened.from`.
- `filter` `{"_0":{"tags":{"artist","series","sound","vibe","scene","tempo","kind"},"results"}}`, with every field a non-negative count: `playback.filter` with `playback.filter.results` and `playback.filter.tags.artist` through `playback.filter.tags.kind`.

The schema takes fixed enums, booleans, non-negative counts and finite numbers only; numbers that the app cannot read encode as `null`. The new entries never carry titles, tag names, search text, service addresses, tokens or network names.

Each record exports its snapshot's optional `network` as `playback.network.path`, `playback.network.expensive` and `playback.network.constrained`, and its optional `carPlay` as `playback.carplay`; a record without them gets no such attribute, and `playback.loss` gets none. The `network` and `surface` entries still mark the moment of a change. Labels therefore stay correct when the network or CarPlay changes inside a batch. Queries run against SigNoz's ClickHouse `signoz_logs.distributed_logs_v2`: `timestamp` is Unix nanoseconds as an integer, so the time filter bounds both `ts_bucket_start` (second buckets, with a 30-minute margin) and `timestamp`, and every query selects `resources_string['service.name'] = 'orbis-apple'`.

Tap to sound by network path and CarPlay (`playback.sound_started.ms`: p50, p90, max, count):

```sql
SELECT
  attributes_string['playback.network.path'] AS network_path,
  attributes_bool['playback.carplay'] AS carplay,
  count() AS taps,
  quantile(0.5)(attributes_number['playback.sound_started.ms']) AS p50_ms,
  quantile(0.9)(attributes_number['playback.sound_started.ms']) AS p90_ms,
  max(attributes_number['playback.sound_started.ms']) AS max_ms
FROM signoz_logs.distributed_logs_v2
WHERE ts_bucket_start >= toUnixTimestamp(now() - INTERVAL 14 DAY) - 1800
  AND timestamp >= toUnixTimestamp(now() - INTERVAL 14 DAY) * 1000000000
  AND resources_string['service.name'] = 'orbis-apple'
  AND attributes_string['event.name'] = 'playback.sound_started'
  AND attributes_string['playback.network.path'] != ''
  AND mapContains(attributes_bool, 'playback.carplay')
  AND mapContains(attributes_number, 'playback.sound_started.ms')
GROUP BY network_path, carplay
ORDER BY network_path, carplay
```

CarPlay sessions with no readable key:

```sql
SELECT
  attributes_string['session.id'] AS session_id,
  fromUnixTimestamp64Nano(min(timestamp)) AS started_at,
  argMaxIf(
    attributes_string['playback.app_opened.key'],
    timestamp,
    attributes_string['event.name'] = 'playback.app_opened'
      AND attributes_string['playback.app_opened.key'] IN ('none', 'unavailable')
  ) AS key_result
FROM signoz_logs.distributed_logs_v2
WHERE ts_bucket_start >= toUnixTimestamp(now() - INTERVAL 14 DAY) - 1800
  AND timestamp >= toUnixTimestamp(now() - INTERVAL 14 DAY) * 1000000000
  AND resources_string['service.name'] = 'orbis-apple'
  AND attributes_string['session.id'] != ''
  AND (
    attributes_bool['playback.carplay'] = true
    OR attributes_string['event.name'] = 'playback.app_opened'
  )
GROUP BY session_id
HAVING countIf(attributes_bool['playback.carplay'] = true) > 0
  AND countIf(
    attributes_string['event.name'] = 'playback.app_opened'
      AND attributes_string['playback.app_opened.key'] IN ('none', 'unavailable')
  ) > 0
ORDER BY started_at DESC
LIMIT 100
```

Stalls per hour of play by network path (played time is `setLeft.secondsHeard`):

```sql
SELECT
  attributes_string['playback.network.path'] AS network_path,
  countIf(attributes_string['event.name'] = 'playback.stalled') AS stalls,
  round(
    sumIf(
      attributes_number['playback.set_left.seconds_heard'],
      attributes_string['event.name'] = 'playback.set_left'
    ) / 3600,
    2
  ) AS hours_played,
  round(
    toFloat64(countIf(attributes_string['event.name'] = 'playback.stalled'))
      / nullIf(
        sumIf(
          attributes_number['playback.set_left.seconds_heard'],
          attributes_string['event.name'] = 'playback.set_left'
        ) / 3600,
        0
      ),
    2
  ) AS stalls_per_hour
FROM signoz_logs.distributed_logs_v2
WHERE ts_bucket_start >= toUnixTimestamp(now() - INTERVAL 14 DAY) - 1800
  AND timestamp >= toUnixTimestamp(now() - INTERVAL 14 DAY) * 1000000000
  AND resources_string['service.name'] = 'orbis-apple'
  AND attributes_string['playback.network.path'] != ''
  AND attributes_string['event.name'] IN ('playback.stalled', 'playback.set_left')
GROUP BY network_path
ORDER BY stalls_per_hour DESC
```

The Apple app fills `network` and `carPlay` on every snapshot as the entry is recorded; `network` is absent until the system first names it. It sends `appOpened` once that has happened and, on iOS, a window is active or the car has connected: `cold` once per launch, when the library first has an answer, and `warm` on each return from the background, whose `msToLibrary` is 0 because the library is still in memory. A launch that iOS made for a [background refresh](#background-refresh) is not an opening; the person who comes after it counts as `warm`. For `cold`, `msToLibrary` counts from the start of `AppModel`, so it leaves out process start and dyld, and the first frame that follows; it is absent when no library arrived or the person had to sign in first. `librarySource` is `disk` for the copy this device kept. A device that never signs in sends nothing, because the relay needs its key.

The Apple app records the five timing entries as follows. `playHeld` names the first guard in `AudioPlayer.playIfReady` that refuses while sound is wanted, in the order listed above; `activationPending` comes from `AppModel` while a play waits for `PUT /queue/active`. Each change of reason is recorded once, and a pause, a stop or the start of the sound clears it. `soundStarted` counts from the tap for a play that waits for its queue request, and from the command for a resume. The player reads the media clock at its ticks, twice a second, so the start is recorded up to one tick late. `download` `tapped` is recorded in the tap's turn and `shown` when the Download control's phase first changes past Download after it, from the control's `onChange`; both carry the player's snapshot, not the downloaded Set's. `scrub` `began` comes from the first value change or the start of editing, whichever is first, and `ended` from the end of editing, before the seek. `api` timings come from `OrbisClient` and cover the request only, from the moment it is handed to `URLSession` to the answer or failure. Only the resume check's `GET /queue` is timed. `apps/server/src/fixtures/playback-timing-native-upload.json` is the `playback-timing-native-upload.json` attachment that `AudioPlayerTests` keeps; replace it from the lane's output when these entries change.

Each snapshot's `bufferRanges` copies AVPlayer's [`loadedTimeRanges`](https://developer.apple.com/documentation/avfoundation/avplayeritem/loadedtimeranges) as AVPlayer reports them, finite ranges only, up to eight. For Ogg Opus, which Retained Audio uses, these ranges are not a buffer measure. On the lanes' 600-second Ogg fixture, while the file was still downloading, AVPlayer reported one zero-length range that starts near the play position, such as `[4.17, 0]`, in all 207 samples of ordinary streaming. After a seek it reported a range with a fixed duration of 611.98 seconds whatever its start, so the range runs past the item's end (`[479.94, 611.98]`), or no range at all. No lane downloads the whole file. In production, samples cover the whole file only after the download completes: 39 of 8,293 samples from 2026-10-19 to 2026-10-28. Use `access.bytesTransferred` for how much of the file has arrived.

Run the focused native probes with:

```sh
node scripts/native-lanes.mjs --only OrbisTests/PlaybackDiagnosticsSenderTests --only OrbisTests/PlaybackDiagnosticsTests --only OrbisTests/StreamingPlaybackTests --out ~/.cache/orbis-playback-evidence/signoz-native-$(date +%Y%m%d-%H%M%S)
```

The sender probes use real URLSession HTTP against the lane fixture. Its `/diagnostics-control` route sets a `status`, a `fault` (`close-before-body` drops the connection before reading the batch; `close-after-body` keeps the batch, then drops the connection without a response), and `times`, the number of requests the status or fault applies to. `/diagnostics-state` returns what the relay would have written: every delivered sequence and every loss range, through the relay's own `playbackLosses`. The probes cover transport failure, a stored but unacknowledged batch, 429 and 503, HTTP 400, a ring full of incidents followed by samples, and the 1,024-entry bound, and assert that every recorded sequence arrives or lies in a declared loss range. They also exercise cancellation and refusal behavior, and play the real Ogg fixture while an upload is blocked. `StreamingPlaybackTests` checks at each timeline sample that the report's `bufferRanges` equal `loadedTimeRanges`. They retain `native-http-playback-upload.json` and `playback-upload.json` as JSON attachments. Replace `apps/server/src/fixtures/playback-upload.json` with the actual HTTP attachment after the lane, record its SHA256 and provenance in the PR, then run:

```sh
bun run --filter @orbis/contracts build
bun test --timeout 60000 apps/server/src/playback-diagnostics.test.ts
bun run --filter @orbis/api test:playback
```

For a protected live collector check without deployment, start `scripts/fixture.ts` with a fresh `ORBIS_FIXTURE_DATA_DIR` and the three server-only `ORBIS_FIXTURE_SIGNOZ_OTLP_*` values from a secure environment. POST the actual native attachment to that fixture's `/diagnostics/playback` route with its disposable bearer. Use the fixture address and disposable token from its ready record, then retain the numeric receipt and query SigNoz by the attachment's `runId`:

```sh
curl --fail-with-body "$FIXTURE_ADDRESS/diagnostics/playback" \
  --header "Authorization: Bearer $FIXTURE_TOKEN" \
  --header "Content-Type: application/json" \
  --data-binary "@$NATIVE_UPLOAD"
```

This checks the shared authenticated relay and exporter; deployed Worker and physical device checks require separate execution.

The runner prints its screenshot directory, defaulting to `orbis-lane-shots` in the host's system temporary directory. Set `--out <unique-directory>` to choose it. Successful exports include `xcodebuild.log`, `lane.json`, attachments, and worker manifests. Follow [evidence retention](#retain-verification-evidence) before another run replaces the result bundle. For manual checks, read [UI verification](agents/ui-verification.md).

### Daily battery, speed and crash metrics

Once a day at most, Apple's MetricKit gives the iPhone and Mac app a report on the last 24 hours. `apps/apple/Orbis/System/Metrics` reads it, [`AppMetrics.swift`](../apps/apple/OrbisKit/Sources/OrbisKit/AppMetrics.swift) in OrbisKit turns it into plain values, and the app sends them to `POST /api/diagnostics/metrics` (PAL-4560). iOS 27 and macOS 27 use the one `MetricManager` with `StateReporting`; iOS 26 and macOS 26 use `MXMetricManager`. tvOS has neither, so the TV sends nothing.

| Event in SigNoz | Attributes |
| --- | --- |
| `app.daily_usage` | Seconds: `app.foreground_s`, `app.background_s`, `app.background_audio_s`, `app.cpu_s`, `app.gpu_s`. Bytes: `app.cellular_down_bytes`, `app.cellular_up_bytes`, `app.wifi_down_bytes`, `app.wifi_up_bytes`, `app.disk_write_bytes`, `app.peak_memory_bytes`. `app.pixel_luminance_apl`, from 0 (black) to 100 (white), on OLED screens. Times the system ended the app: `app.exit.foreground_memory`, `app.exit.background_memory`, `app.exit.background_cpu`, `app.exit.background_pressure` |
| `app.daily_speed` | Median milliseconds and how many samples: `app.launch_ms` and `app.launch_count`, `app.launch_prewarmed_ms` and `app.launch_prewarmed_count`, `app.resume_ms` and `app.resume_count`. `app.hang_ms` (total) and `app.hang_count`. Milliseconds of hitching in each second: `app.hitch_ms_per_s`, and `app.scroll_hitch_ms_per_s` on version 26 only. `app.exit.foreground_watchdog`, `app.exit.background_watchdog`, `app.exit.foreground_crash`, `app.exit.background_crash` |
| `app.daily_state` (version 27) | One record for each `app.state`: `playingInBackground`, `playingOnScreen` or `browsing`. `app.state_s`, `app.state_limit_exceeded`, and from the two events above the run times, hangs, `app.hitch_ms_per_s` and `app.exit.*` |
| `app.crash` (ERROR) | `app.crash.signal`, `app.crash.exception_type`, and on version 27 `app.crash.category` and the `app.state` it happened in |
| `app.hang` (WARN) | `app.hang_ms` and, on version 27, `app.state` |

- Each record also has `orbis.report_id`, `app.period_begin` and `app.period_end` (Unix seconds) and `app.multiple_versions`. Its time is the end of the period. The resource is `service.name=orbis-apple`, and `service.version`, `app.build_id`, `os.version` and `device.model.identifier` name what the report measured, not the build that sent it. When `app.multiple_versions` is true the day covers more than one build, so leave it out of a comparison.
- A metric the report lacks has no attribute. A 0 is a measured 0. A median, and a hang total, comes from the middles of histogram buckets. A day with a hang in a bucket that has no upper limit has neither `app.hang_ms` nor `app.hang_count`.
- MetricKit does not split processor time, memory, network or launches by state. The Mac reports no run time, cellular, memory or luminance on version 27.
- Playing means the person wants sound, so a stall does not change the state. On screen means a phone window in front, or any part of a Mac window in view; CarPlay with the phone locked is `playingInBackground`. In the background with no sound there is no state. No state is `downloading`: the service makes a Download, and the app only watches it.
- A crash or hang takes its `app.state` from the states Apple lists for Orbis's own domain, `app.orbis.activity`. Apple does not state their order, so when they differ the record has no `app.state`.
- A crash or hang carries no call stack, exception message or memory map. A full stack does not fit in the body limit, and on a Mac it can name other software. TestFlight and the Xcode Organizer hold the stacks.
- No record has a person, title, Set id, address or path.

The route takes a signed-in device's key, a fixed shape with no unknown field, at most 8 reports and 32 KiB. Its relay has two export slots of its own, so it never takes one from playback diagnostics. A report the app cannot send waits in memory, at most the 8 newest, with a copy in one file in Application Support, `AppMetrics/reports.json`, and goes at the next launch, sign-in or report. The app holds no timer: a service that is away costs one request each time.

The file names its owner by a digest of the service and the key. Signing out deletes it, and so does a launch that finds no key or another person's. A report that arrives signed out is dropped, because it can describe the person who left. While a stored key cannot be read yet, reports wait in memory only, and go only if that key becomes readable; a sign-in drops them.

Only 400 and 413 refuse a report. When they refuse several at once, the app sends each alone, once, and drops those refused. After a 401, 403 or 404 it keeps the reports and sends nothing more until the next launch or sign-in. Any other answer keeps them too. A request that lost its answer is sent again, so a report can be there twice with one `orbis.report_id`.

Compare builds over two weeks, one row for each report:

```sql
SELECT
  build,
  os,
  count() AS reports,
  round(quantile(0.5)(cpu_s), 1) AS cpu_s,
  round(quantile(0.5)(background_audio_s) / 3600, 2) AS background_audio_h
FROM (
  SELECT
    attributes_string['orbis.report_id'] AS report,
    any(resources_string['app.build_id']) AS build,
    any(resources_string['os.name']) AS os,
    any(if(mapContains(attributes_number, 'app.cpu_s'), attributes_number['app.cpu_s'], NULL)) AS cpu_s,
    any(if(mapContains(attributes_number, 'app.background_audio_s'), attributes_number['app.background_audio_s'], NULL)) AS background_audio_s
  FROM signoz_logs.distributed_logs_v2
  WHERE ts_bucket_start >= toUnixTimestamp(now() - INTERVAL 14 DAY) - 1800
    AND timestamp >= toUnixTimestamp(now() - INTERVAL 14 DAY) * 1000000000
    AND resources_string['service.name'] = 'orbis-apple'
    AND attributes_string['event.name'] = 'app.daily_usage'
    AND NOT attributes_bool['app.multiple_versions']
  GROUP BY report
)
GROUP BY build, os
ORDER BY build DESC, os
```

MetricKit can split a day over several reports, so `reports` is not a count of days. The collector keeps logs for 30 days. `mapContains` matters: a missing key of a ClickHouse map reads as 0. For speed, change the event to `app.daily_speed` and the attributes to `app.launch_ms` or `app.hang_ms`. For states, use `app.daily_state` and group by `attributes_string['app.state']` too. For crashes, count `app.crash` by `app.build_id` and `app.crash.signal`.

`swift test` covers the mapping and the file, and `apps/server/src/app-metrics.test.ts` covers the route. `apps/server/src/fixtures/metrics-upload.json` ties them: the Swift test proves the encoder writes it, and the service test sends it. The simulator gets no reports. On a device, Xcode's Debug, MetricKit, Simulate MetricKit Payloads delivers sample data. Only a TestFlight build, a day or more later, proves that Apple delivers real reports, that a crash arrives at the next launch, that `app.daily_state` follows real use, and which unit the version 26 hitch ratios have. Apple's header calls them dimensionless, so the app reads the unit in the report: it keeps a value in "ms per s" and multiplies any other by 1000.

## Releases

A release is a version tag with generated notes. It has no binaries: signing, notarization, and installers are not set up.

1. Merge the changes to `main` with a green `local-ci` status.
2. Tag the commit and push the tag. Use `vMAJOR.MINOR.PATCH`; a suffix such as `-rc.1` marks a pre-release.

```sh
git switch main && git pull
git tag v0.1.0
git push origin v0.1.0
```

Orbis has no release workflow, so create the GitHub Release yourself. Check that the tag is on `main`, then build the notes from the merged pull requests:

```sh
git merge-base --is-ancestor v0.1.0 origin/main && gh release create v0.1.0 --verify-tag --generate-notes --title v0.1.0
```

Add `--prerelease` for a tag with a suffix. Delete a wrong tag with `git push origin :refs/tags/<tag>` and `gh release delete <tag>`.
