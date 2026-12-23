// Every worktree shares one set of git hooks, and `lefthook install` writes the absolute path of
// the installing worktree's binary into them (PAL-4436). `prepare` runs this after the install to
// make that path relative: git runs these hooks at the top of the worktree that commits.
import { execFileSync } from "node:child_process";
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

const folder = execFileSync("git", ["rev-parse", "--git-path", "hooks"], {
  encoding: "utf-8",
}).trim();

for (const name of readdirSync(folder)) {
  const file = path.join(folder, name);
  const hook = readFileSync(file, "utf-8");

  if (hook.includes("call_lefthook")) {
    writeFileSync(
      file,
      hook.replaceAll(/(?<=\s)\/\S*?\/node_modules\//gu, "node_modules/")
    );
  }
}
