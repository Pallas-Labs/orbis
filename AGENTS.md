# Orbis

A private library for long music: a Bun and Effect 4 service, a web app, and one SwiftUI app for iOS, macOS and tvOS. The code is the source of truth.

## Map

- `apps/server`, `apps/api`: the service and its Cloudflare Group; `packages/contracts` the HTTP API.
- `apps/apple`: the SwiftUI app, `OrbisKit`, the journeys in `OrbisUITests`.
- `apps/web`, `apps/raycast`, `apps/rune`, `apps/mcp`: other clients.
- `scripts/`: checks, ratchets, native lanes. `docs/development.md` maps each subsystem and verification lane; read it first.

## Commands

- `bun run check`: every check; the commit hook runs it.
- `bun run fence`: the fence's own tests.
- `bun run ci`: every check; posts `local-ci` and `verify`.
- `factory journeys`: names the simulator tests a diff needs.
- `factory lease run`: runs an Xcode or simulator step on a Mac.

For Effect code, read the `effect` skill (`~/.claude/skills/effect/SKILL.md`); the v4 source is `~/.local/share/effect-solutions/effect-v4`.

## Rules

- Never skip a hook (`--no-verify`). Fix a failed hook or report it. A lint override names its rule and ends with ` -- <reason>`. [The fence](docs/development.md#the-fence) lists each check.
- Run every Xcode or simulator step through `~/.local/share/factory/bin/factory lease run`, never over a bare `ssh`. iOS runs on `iPhone 17 Pro` (or `iPhone Duo` on the MacBook), never an iPad; tvOS on `Apple TV 4K (3rd generation)`. Run only the classes `factory journeys` names, each with `--only`. [Mac hosts](docs/development.md#mac-hosts) has the rest.
- Finished UI work merges without a flag; risky work (playback) or a big change in pieces goes behind an off one. Never turn a flag on. See [Feature flags](docs/development.md#feature-flags).
- The factory merges a PR only when `verify` on its head is `success`. To keep the evidence, use `.agents/skills/verify/SKILL.md`.

## Before you start

- Linear issues: `docs/agents/issue-tracker.md`; triage labels: `docs/agents/triage-labels.md`.
- Domain terms and ADRs: `docs/agents/domain.md`.
- UI checks by hand: `docs/agents/ui-verification.md`.
- A failed download or service fault on Vanta: `deploy/orbis-server/README.md`.
