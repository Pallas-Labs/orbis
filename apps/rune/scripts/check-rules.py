"""Checks the app's rules that rustc and clippy don't, by reading src/ (tests and goldens.rs
excepted):
  - one door: only src/api/ touches files, processes, sockets or the network;
  - one wall clock: only src/clock.rs reads the system time, so every headless run is frozen;
  - no globals: a `static` holds a constant (an icon, a screen's `Def`), and the few
    `thread_local!`s and `OnceLock`s that remain are the ones listed in ALLOWED, with why;
  - a view (any `view.rs`, `shell.rs`, `rows.rs`, `dialogs.rs`, `theme.rs`, account's
    `signin.rs` and `settings.rs`) never spawns work or arms a timer.
Prints each break as `file:line: rule` and exits 1. Usage: python3 -I scripts/check-rules.py"""

import re
import sys
from pathlib import Path

src = Path(__file__).resolve().parent.parent / "src"

DOOR = re.compile(r"std::fs\b|std::process\b|std::net\b|std::os::unix::net|UnixStream|\bureq::|Command::new")
CLOCK = re.compile(r"SystemTime::now|UNIX_EPOCH")
GLOBAL = re.compile(r"^\s*(pub(\([a-z]+\))? )?static (mut )?[A-Z_]+\s*:\s*(?P<ty>[^=]+)=|thread_local!|OnceLock|LazyLock|lazy_static")
CONSTANT_TYPES = re.compile(r"^(Def|Icon|&\[.*\]|&'static \[.*\])\s*$")
VIEW_FILES = {"view.rs", "shell.rs", "rows.rs", "dialogs.rs", "theme.rs", "signin.rs", "settings.rs"}
VIEW_WORK = re.compile(r"\.spawn\(|\.after\(|std::thread")

# (file, what the line holds): each is set once or bound per thread, and none holds view state.
ALLOWED = {
    ("clock.rs", "FROZEN"): "the headless clock, frozen once in main before the window opens",
    ("clock.rs", "ZONE"): "the system's time zone, read once",
    ("clock.rs", "thread_local!"): "a test's own frozen clock and zone, per test thread",
    ("clock.rs", "OnceLock"): "FROZEN and ZONE above",
    ("api/mod.rs", "thread_local!"): "the server a piece of work speaks as, bound by App::spawn on the work's thread; and the fixture's held landings in tests",
    ("api/http.rs", "OnceLock"): "the ureq agent: a connection pool, built once",
    ("api/http.rs", "AGENT"): "the ureq agent above",
    ("api/mod.rs", "BOUND"): "the thread_local! above",
    ("api/mod.rs", "WAITING"): "the thread_local! above",
    ("api/config.rs", "thread_local!"): "a test's own config path",
    ("api/config.rs", "CONFIG_HERE"): "the thread_local! above",
    ("api/fixture.rs", "thread_local!"): "the test fixture's answers and sent calls",
    ("api/fixture.rs", "ANSWERS"): "the thread_local! above",
    ("api/fixture.rs", "SENT"): "the thread_local! above",
}


def allowed(rel, line):
    return any(rel == f and what in line for (f, what) in ALLOWED)


bad = []
for path in sorted(src.rglob("*.rs")):
    rel = path.relative_to(src).as_posix()
    if rel.startswith("tests/") or rel == "goldens.rs":
        continue
    in_tests = False
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if line.startswith("#[cfg(test)]") or line.startswith("mod tests {"):
            in_tests = in_tests or line.startswith("mod tests {")
        if in_tests or line.lstrip().startswith("//"):
            continue
        if DOOR.search(line) and not rel.startswith("api/"):
            bad.append(f"src/{rel}:{n}: outside I/O goes through src/api/ (the one door)")
        if CLOCK.search(line) and rel != "clock.rs":
            bad.append(f"src/{rel}:{n}: read the time through clock::now, which headless runs freeze")
        m = GLOBAL.search(line)
        if m and not allowed(rel, line):
            ty = (m.group("ty") or "").strip()
            if not CONSTANT_TYPES.match(ty):
                bad.append(f"src/{rel}:{n}: a global; keep state in App (or add it to ALLOWED in scripts/check-rules.py with why)")
        if path.name in VIEW_FILES and VIEW_WORK.search(line) and "on_press" not in line and "move |s" not in line:
            bad.append(f"src/{rel}:{n}: a view returns elements; handlers and landings start work")

for line in bad:
    print(line)
sys.exit(1 if bad else 0)
