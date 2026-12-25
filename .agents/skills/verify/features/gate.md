# Gate and verify status

The factory merges an Orbis PR only when `verify` on its head is `success`. `bun run ci` runs the Linux and macOS checks on a clean, pushed commit and, when every step passes, posts `local-ci` and `verify` on it.

## Sub-features

- `gate-pass` posts `local-ci=success` and `verify=success` on the SHA the run started on.
- `gate-fail` posts nothing when a step fails.
- `gate-moved` posts nothing when the checkout changed or HEAD moved during the run.
- `gate-dirty` refuses to start on a dirty tree.
- `gate-budget` records the Linux lane's time as the perf.budget metric `check.duration` (observe mode, no limit) on a pass whose checkout did not change, when the factory command exists. `factory metrics` reads it back.
- `gate-feedback` reports a fault of the gate itself, a failed status post (`bun run ci`) or readback (`helpers/gate`), to agent-feedback as tool `verify-orbis`. A failed check reports nothing.

## How to get to it (user POV)

- A worker or reviewer runs `.agents/skills/verify/helpers/gate` on a PR head after a push.
- `bun run ci` by hand runs the same gate without keeping evidence.

## Driving it with helpers/gate

Preconditions:

- The baseline in [README.md](./README.md).

- **Pass.** Run `.agents/skills/verify/helpers/gate`. Exit code `0`; `ci.log` ends `local-ci: passed. Posted local-ci=success and verify=success on ParthMmm/orbis@<sha>.`; `statuses.json` lists `local-ci` and `verify`, both `success`.
- **Read back by hand.** Run `gh api repos/ParthMmm/orbis/commits/<sha>/status --jq '.statuses[] | "\(.context) \(.state)"'`. Both contexts read `success`.
- **Dirty tree.** With an uncommitted edit, run `bun run ci --no-status`. Exit code `1` and `local-ci: the working tree has changes.`; nothing posts.
- **Run only.** Run `.agents/skills/verify/helpers/gate --no-status`. The checks run; `summary.json` reads `"posted":false` and `statuses.json` is `[]`.
- **Budget.** After a pass, `ci.log` has `local-ci: recorded perf.budget check.duration=<ms> ms.`, and `factory metrics` lists `Pallas-Labs/orbis check.duration`.
- **Feedback by hand.** Run `.agents/skills/verify/helpers/feedback --kind friction --text '<what happened>'` (add `--test` for a proof run). It prints one line: sent, spooled or dropped.

## Gotchas

- `helpers/doctor` fails before the run when HEAD is on no remote branch; push first.
- The macOS lane waits for a free Xcode slot on Cortex or the MacBook. After 30 min a lease asks again; when the factory gives up it exits 75 with its reason. `bun run ci` then exits 75 when nothing else failed, or 1 when another check failed too; neither posts a status. Report that reason; do not count the run.
- The Linux lane runs `bun install` first, then the OrbisKit `swift test` beside the JS checks; the OrbisKit output prints whole after the checks lane. It skips `playwright install chromium` when Chromium, its headless shell and ffmpeg each hold Playwright's `INSTALLATION_COMPLETE` marker for the revisions in Playwright's `browsers.json`.
- The app build and `OrbisTests` took 225 s of a warm run (PAL-3270).
- `scripts/local-ci.test.mjs` stubs `factory`, `gh`, `agent-feedback`, `bun`, `bunx` and `sh`, so it starts no Mac lease, posts no status and sends no report. `bun run test:scripts` runs it.
