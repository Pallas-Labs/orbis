import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(
  new URL("../deploy/orbis-server/orbis-backup.sh", import.meta.url)
);

const scratch = mkdtempSync(path.join(tmpdir(), "orbis-backup-"));

after(() => {
  rmSync(scratch, { force: true, recursive: true });
});

const night = (day) =>
  `2026-12-${String(day).padStart(2, "0")}T11-30-03-000Z.sql`;

const nights = (first, last) =>
  Array.from({ length: last - first + 1 }, (_, index) => night(first + index));

// Runs the script with nights 1 to 14 at the destination and an empty staging folder. A stand-in
// for Bun writes night 15 there, as the export does.
const runWithLostStaging = (name, { rsync } = {}) => {
  const home = path.join(scratch, name);
  const destination = path.join(home, "destination/group");
  const bin = path.join(home, "bin");
  mkdirSync(destination, { recursive: true });
  mkdirSync(bin);

  for (const file of nights(1, 14)) {
    writeFileSync(path.join(destination, file), file);
  }

  writeFileSync(path.join(destination, "note.txt"), "not a backup");
  const bun = path.join(bin, "bun");
  writeFileSync(
    bun,
    `#!/bin/sh\nmkdir -p "$4"\necho new > "$4/${night(15)}"\n`,
    {
      mode: 0o755,
    }
  );

  if (rsync !== undefined) {
    writeFileSync(path.join(bin, "rsync"), rsync, { mode: 0o755 });
  }

  const result = spawnSync("sh", [script], {
    encoding: "utf-8",
    env: {
      BUN: bun,
      HOME: home,
      ORBIS_BACKUP_DEST: path.join(home, "destination"),
      ORBIS_BACKUP_STAGING: path.join(home, "staging"),
      ORBIS_GROUP_API_URL: "http://group.invalid",
      PATH: `${bin}:${process.env.PATH}`,
    },
  });

  return { files: readdirSync(destination).toSorted(), result };
};

test("a lost staging folder leaves the newest 14 backups at the destination", () => {
  const { files, result } = runWithLostStaging("lost");
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(files, [...nights(2, 15), "note.txt"]);
});

test("a failed copy deletes nothing at the destination", () => {
  const { files, result } = runWithLostStaging("failed", {
    rsync: "#!/bin/sh\nexit 23\n",
  });

  assert.equal(result.status, 23);
  assert.deepEqual(files, [...nights(1, 14), "note.txt"]);
});
