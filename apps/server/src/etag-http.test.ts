// Conditional reads for the five JSON GET routes the Apple app reads at launch and on return.
//
// Ways it could fail:
// - A 200 from one of the five routes has no strong ETag, or is not private and revalidated.
// - An unchanged read with matching If-None-Match gets 200 with a body instead of 304 with none.
// - A changed Tag keeps the old ETag, or the new read is refused as unchanged.
// - Another Person's ETag gets a 304 although the bodies differ.
// - A revoked key gets a 304 instead of its normal refusal.
// - A route outside the five, an error, a non-GET, a share page or an event stream gains a
//   validator or loses the cache header it already sends.
//
// The transcript prints each response's status, ETag placeholder, cache headers and body size,
// so a change to these rules shows in its snapshot diff.
import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { createApp } from "./app.js";
import { hashToken } from "./identity.js";
import { request, runInOrder, transcript } from "./test-http.js";
import type { TestResponse } from "./test-http.js";
import { ready, seedSets } from "./test-library.js";

const HOST_TOKEN = "etag-host-key";
const OTHER_TOKEN = "etag-other-key";
const EMPTY_TOKEN = "etag-empty-key";
const REVOKED_TOKEN = "etag-revoked-key";

const tokenFor = (id: string, personId: string, token: string) => ({
  addedAt: "2026-11-01T00:00:00.000Z",
  id,
  label: id,
  lastUsedAt: null,
  personId,
  scope: "daily" as const,
  tokenHash: hashToken(token),
});

const startApp = async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-etag-"));
  const databasePath = path.join(directory, "library.sqlite");
  const devicesPath = path.join(directory, "devices.json");

  await writeFile(
    devicesPath,
    JSON.stringify({
      keys: [
        tokenFor("host-key", "host", HOST_TOKEN),
        tokenFor("other-key", "other", OTHER_TOKEN),
        tokenFor("empty-key", "empty", EMPTY_TOKEN),
        tokenFor("revoked-key", "host", REVOKED_TOKEN),
      ],
      people: [
        { id: "host", removed: false, username: "host" },
        { id: "other", removed: false, username: "other" },
        { id: "empty", removed: false, username: "empty" },
      ],
      version: 2,
    })
  );
  await seedSets(databasePath, ready(["a", "b", "c"]));
  const app = createApp({ databasePath, devicesPath });

  return {
    app,
    cleanup: async () => {
      await app.dispose();
      await rm(directory, { force: true, recursive: true });
    },
  };
};

test("transcript: the Library validator changes only when the answer does", async () => {
  const { app, cleanup } = await startApp();

  try {
    const t = transcript();

    const read = (url: string, token: string, ifNoneMatch?: string) => {
      const headers =
        ifNoneMatch === undefined
          ? { authorization: `Bearer ${token}` }
          : {
              authorization: `Bearer ${token}`,
              "if-none-match": ifNoneMatch,
            };

      return request(app, { headers, method: "GET", url });
    };

    const answer = (response: TestResponse) => {
      const etag = response.headers.get("etag");
      const named = etag === null ? "none" : t.name("etag", etag);
      const body = response.text();
      const cache = response.headers.get("cache-control") ?? "none";
      const vary = response.headers.get("vary") ?? "none";

      return `${response.statusCode} ${named} cache=${cache} vary=${vary} body=${
        body === "" ? "empty" : `${body.length}b`
      }`;
    };

    const first = await read("/sets", HOST_TOKEN);
    t.step("first read /sets as host", answer(first));
    const firstEtag = first.headers.get("etag") ?? "";

    t.step(
      "repeat /sets as host with its ETag",
      answer(await read("/sets", HOST_TOKEN, firstEtag))
    );
    t.step(
      "repeat /sets as host with a weak copy of its ETag",
      answer(await read("/sets", HOST_TOKEN, `W/${firstEtag}`))
    );

    const changed = await request(app, {
      headers: { authorization: `Bearer ${HOST_TOKEN}` },
      method: "PATCH",
      payload: { tags: ["live"] },
      url: "/sets/a/tags",
    });

    expect(changed.statusCode).toBe(200);

    const reread = await read("/sets", HOST_TOKEN, firstEtag);
    t.step(
      "read /sets as host with the old ETag after changing a Tag",
      answer(reread)
    );
    const nextEtag = reread.headers.get("etag") ?? "";
    expect(nextEtag).not.toBe(firstEtag);

    t.step(
      "repeat /sets as host with the new ETag",
      answer(await read("/sets", HOST_TOKEN, nextEtag))
    );

    // Another Person's Library differs, so the host's validator is not a match.
    const other = await read("/sets", OTHER_TOKEN, nextEtag);
    t.step("read /sets as another Person with the host's ETag", answer(other));
    const otherEtag = other.headers.get("etag") ?? "";

    const empty = await read("/sets", EMPTY_TOKEN);
    t.step("first read /sets as a third Person", answer(empty));
    t.step(
      "repeat the third Person's empty /sets with the other Person's equal ETag",
      answer(await read("/sets", EMPTY_TOKEN, otherEtag))
    );

    const revoked = await read("/sets", REVOKED_TOKEN);
    const revokedEtag = revoked.headers.get("etag") ?? "";

    const revoke = await request(app, {
      headers: { authorization: `Bearer ${HOST_TOKEN}` },
      method: "DELETE",
      url: "/me/devices/revoked-key",
    });

    expect(revoke.statusCode).toBe(200);
    const refused = await read("/sets", REVOKED_TOKEN, revokedEtag);
    t.step("read /sets with a revoked key and its old ETag", answer(refused));
    expect(refused.statusCode).toBe(401);

    expect(t.text()).toMatchInlineSnapshot(`
      "
      first read /sets as host  -> 200 <etag 1> cache=private, no-cache vary=Authorization body=1552b
      repeat /sets as host with its ETag  -> 304 <etag 1> cache=private, no-cache vary=Authorization body=empty
      repeat /sets as host with a weak copy of its ETag  -> 304 <etag 1> cache=private, no-cache vary=Authorization body=empty
      read /sets as host with the old ETag after changing a Tag  -> 200 <etag 2> cache=private, no-cache vary=Authorization body=1558b
      repeat /sets as host with the new ETag  -> 304 <etag 2> cache=private, no-cache vary=Authorization body=empty
      read /sets as another Person with the host's ETag  -> 200 <etag 3> cache=private, no-cache vary=Authorization body=11b
      first read /sets as a third Person  -> 200 <etag 3> cache=private, no-cache vary=Authorization body=11b
      repeat the third Person's empty /sets with the other Person's equal ETag  -> 304 <etag 3> cache=private, no-cache vary=Authorization body=empty
      read /sets with a revoked key and its old ETag  -> 401 none cache=none vary=none body=58b
      "
    `);
  } finally {
    await cleanup();
  }
});

test("all five launch reads answer 200 with ETag, private no-cache and Vary, then 304 empty", async () => {
  const { app, cleanup } = await startApp();

  try {
    const headers = { authorization: `Bearer ${HOST_TOKEN}` };

    await runInOrder(
      [
        "/sets",
        "/playlists",
        "/queue",
        "/collections",
        "/heavy-rotation?range=quarter",
      ],
      async (url) => {
        const first = await request(app, { headers, method: "GET", url });
        expect(first.statusCode).toBe(200);
        const etag = first.headers.get("etag");
        expect(etag).toMatch(/^"[0-9a-f]{64}"$/u);
        expect(first.headers.get("cache-control")).toBe("private, no-cache");
        expect(first.headers.get("vary")).toBe("Authorization");
        expect(first.text().length).toBeGreaterThan(0);

        const conditional = await request(app, {
          headers: { ...headers, "if-none-match": etag ?? "" },
          method: "GET",
          url,
        });

        expect(conditional.statusCode).toBe(304);
        expect(conditional.headers.get("etag")).toBe(etag);
        expect(conditional.headers.get("cache-control")).toBe(
          "private, no-cache"
        );
        expect(conditional.headers.get("vary")).toBe("Authorization");
        expect(conditional.text()).toBe("");

        const weak = await request(app, {
          headers: { ...headers, "if-none-match": `W/${etag ?? ""}` },
          method: "GET",
          url,
        });

        expect(weak.statusCode).toBe(304);
        expect(weak.text()).toBe("");
      }
    );
  } finally {
    await cleanup();
  }
});

test("routes outside the five keep their existing headers", async () => {
  const { app, cleanup } = await startApp();

  try {
    const headers = { authorization: `Bearer ${HOST_TOKEN}` };

    const health = await request(app, {
      headers,
      method: "GET",
      url: "/health",
    });

    expect(health.statusCode).toBe(200);
    expect(health.headers.get("etag")).toBeNull();
    expect(health.headers.get("cache-control")).toBeNull();

    const me = await request(app, { headers, method: "GET", url: "/me" });
    expect(me.statusCode).toBe(200);
    expect(me.headers.get("etag")).toBeNull();
    expect(me.headers.get("cache-control")).toBeNull();

    const share = await request(app, {
      method: "GET",
      url: "/share/sets/a",
    });

    expect(share.statusCode).toBe(200);
    expect(share.headers.get("etag")).toBeNull();
    expect(share.headers.get("cache-control")).toBeNull();

    const refused = await request(app, {
      headers,
      method: "GET",
      url: "/sets?source=unknown",
    });

    expect(refused.statusCode).toBe(400);
    expect(refused.headers.get("etag")).toBeNull();
    expect(refused.headers.get("cache-control")).toBeNull();

    const saved = await request(app, {
      headers,
      method: "POST",
      payload: { url: "https://www.youtube.com/watch?v=abcdefghijk" },
      url: "/sets",
    });

    expect(saved.statusCode).toBe(201);
    expect(saved.headers.get("etag")).toBeNull();
    expect(saved.headers.get("cache-control")).toBeNull();

    const events = await app.handler(
      new Request("http://127.0.0.1:4310/events", {
        headers,
        method: "GET",
      }),
      "device"
    );

    expect(events.status).toBe(200);
    expect(events.headers.get("etag")).toBeNull();
    expect(events.headers.get("cache-control")).toBe("no-cache, no-transform");
    await events.body?.cancel();
  } finally {
    await cleanup();
  }
});
