# AGENTS.md

The Orbis desktop client in Rune, for Parth's Linux desktop. It talks to the Orbis API (`packages/contracts/src/http-api.ts`) with a device key, follows its live events, and plays Retained Audio through mpv. `README.md` describes each feature and its scenes; read the section for the part you change. Rune patterns are in the `rune-app` skill; domain words (Set, Cue, Presence) are in `/GLOSSARY.md`.

## Boundaries

- Parth's Library, queue and key are his: the key lives in `~/.config/orbis-rune/config.json`. Work on made-up data. The app goes online only on a plain launch or `--native`; every `--scene` and `--snap` renders made-up data on a frozen clock, and only that goes in `shots/`, goldens and commits.
- For a live window, run `scripts/stand-in` and point the app at it with a scratch `XDG_CONFIG_HOME`. Its audio is silence. Open one window at a time and close it when done.
- The server owns the rules (queue order, Finishes, Playback Position). `Queue::activate` and `Queue::advance` copy ADR 0001 and give way to what Orbis sends back.

## The gate

`scripts/check` is the one command: format, Rune pins, code shape (700 lines a file), the rules in `scripts/check-rules.py`, shots/goldens agreement, clippy with no warnings, and every test and golden. It exits 1 on any failure. The commit hook and CI run it through `bun run check`. While you work, run `cargo test <filter>`.

## Where things live

- `src/main.rs`: `App` (one field per feature), the live events, `poll`, the keys and `main`.
- `src/screens.rs`: `Screen` and its `Def`. Each feature holds its screen's `Def` as `SCREEN` (title, view, toolbar actions, `enter`, player bar, shortcut). To add a screen: a variant, one line in `Screen::def`, and the feature's `SCREEN`.
- Features, each with its state and logic in `mod.rs` and its views beside it: `library/`, `playlists/`, `queue.rs`, `playing/` (`finish.rs` is a Set's end, `resume.rs` Play after a pause or a failure, `report.rs` the playback report), `presence.rs`, `account/` (sign-in and Settings).
- Shared: `sets.rs` keeps the Set copies in step; `rows.rs` is the Set row and its menu; `dialogs.rs` hosts the one open dialog; `shell.rs` draws the window.
- `src/api/` is the one door. Every call goes through `App::spawn(work, land)`, which binds `App.server` to the work and answers from `api::fixture` in tests. `api/audio.rs` starts mpv, `api/config.rs` keeps the key file, and `api/host.rs` reads the kernel release and time zone.
- `src/demo/` holds the made-up data and every scene; each scene is one `demo::Scene` (name, what it does, light, window size, hover), which `src/goldens.rs` turns into `goldens/<name>.txt` (and `<name>-light.txt` for a light one) and `scripts/shots` reads through `--scene-table`; `src/tests/` holds the press tests.

## Changing the app

1. Add or change a scene in `src/demo/mod.rs` for each state you show. Every screen, dialog and menu state has one.
2. Make the change. Keep I/O behind `src/api/` and time behind `clock::now`: clippy checks both (`disallowed-types` and `disallowed-methods` in `clippy.toml`), and `scripts/check-rules.py` checks that only `src/api/`, `clock::now` and the tests allow those lints. `src/api/` allows both, so clippy doesn't check the clock rule there. Keep state in its feature, and work out of views: `scripts/check-rules.py` checks for globals and for a view that spawns work or arms a timer. Redraw only for what the view reads: a feed's handler returns whether it changed anything shown (`heard_live`, `heard`), and a timer whose work the view doesn't read uses `after_quiet`. Everything that lands from outside (a call's answer, a live event, mpv) goes through `App::landed`, which starts the timers it sets on Rune's clock as it is now and asks Rune to wake for them.
3. Render each scene you changed (`cargo run -- --snap out.png --scene <name> --at 1.5`) and read every image.
4. For a change you meant, run `ORBIS_RUNE_UPDATE_GOLDENS=1 cargo test goldens` and read `git diff goldens/`. A refactor rewrites no golden. Then run `scripts/shots` and commit the stills with the change.
5. Done when `scripts/check` passes and the golden diff holds only the change you meant.

## Bumping Rune

Set the new rev on `rune` and `rune-kit` in `Cargo.toml`, then `cargo update -p rune -p rune-kit`. Rune needs no `[patch.crates-io]` entries; if its root `Cargo.toml` at the new rev lists any, copy them with the same rev. Copy Rune's `scripts/check_rune_pins.py` over this app's copy. Then `cargo check`, `scripts/check-pins`, fix compile breaks from Rune's `CHANGELOG.md`, rewrite goldens and tie each changed hunk to a changelog entry, and run `scripts/shots`.
