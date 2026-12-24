import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";

import { freePort, runSql, startApi, waitFor } from "./helpers.mjs";

// What another journey's server does when the OS gives it the same port (PAL-4360).
const bindError = async (port) => {
  const other = createServer();
  const failed = once(other, "error");
  const bound = once(other, "listening");
  other.listen(port, "127.0.0.1");
  const [error] = await Promise.race([failed, bound]);
  other.close();

  return error?.code;
};

test("a journey keeps its port before its server starts, while it runs and after it stops", async () => {
  const port = await freePort();
  const health = `http://127.0.0.1:${port}/health`;
  const dataDirectory = await mkdtemp(path.join(tmpdir(), "orbis-port-"));
  const options = { dataDirectory, origin: "http://127.0.0.1", port };

  try {
    expect(await bindError(port)).toBe("EADDRINUSE");

    const first = startApi(options);
    await waitFor(health, first);
    // The API refuses a caller with no key, which shows that the API itself answered.
    const answer = await fetch(health);
    expect(answer.status).toBe(403);
    expect(await bindError(port)).toBe("EADDRINUSE");

    first.kill("SIGTERM");
    await first.exit;
    expect(await bindError(port)).toBe("EADDRINUSE");
    await expect(fetch(health)).rejects.toThrow();

    const second = startApi(options);
    await waitFor(health, second);
    const again = await fetch(health);
    expect(again.status).toBe(403);
    second.kill("SIGTERM");
    await second.exit;
  } finally {
    await rm(dataDirectory, { force: true, recursive: true });
  }
});

test("a journey's write waits while another process holds the database", async () => {
  const dataDirectory = await mkdtemp(path.join(tmpdir(), "orbis-lock-"));
  const file = path.join(dataDirectory, "library.sqlite");
  const db = new Database(file);
  db.run("PRAGMA journal_mode = WAL");
  db.run("CREATE TABLE sets (id TEXT)");

  // Holds the write lock until it is told to go on, and for one second more.
  const holder = Bun.spawn(
    [
      "bun",
      "-e",
      `import { Database } from "bun:sqlite";
       const db = new Database(process.argv[1]);
       db.run("BEGIN IMMEDIATE");
       console.log("held");
       for await (const _ of Bun.stdin.stream()) break;
       Bun.sleepSync(1000);
       db.run("COMMIT");`,
      file,
    ],
    { stdin: "pipe", stdout: "pipe" }
  );

  try {
    await holder.stdout.getReader().read();
    expect(() => db.run("INSERT INTO sets VALUES ('no wait')")).toThrow(
      "database is locked"
    );

    holder.stdin.write("go\n");
    await holder.stdin.end();
    runSql(dataDirectory, `db.run("INSERT INTO sets VALUES (?)", args);`, "a");
    expect(db.query("SELECT id FROM sets").all()).toEqual([{ id: "a" }]);
  } finally {
    holder.kill();
    db.close();
    await rm(dataDirectory, { force: true, recursive: true });
  }
});
