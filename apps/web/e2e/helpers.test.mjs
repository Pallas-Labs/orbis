import { expect, test } from "bun:test";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";

import { freePort, startApi, waitFor } from "./helpers.mjs";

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
