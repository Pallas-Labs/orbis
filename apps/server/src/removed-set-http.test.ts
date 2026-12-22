// What a Set removed from one Library does to every list that still points at it: a Person's
// Listens, a Playlist and the queue keep the Set, and removing it deletes the Library's entry only.
//
// Ways it could fail:
// - One removed Set fails the whole list, so a friend's page or a shared Playlist does not open.
// - A Set the reader may not see gets into a Playlist or a queue because it was only left out.
import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { hashToken } from "./identity.js";
import { createTestApp as createApp } from "./test-app.js";
import { idIn, request, transcript } from "./test-http.js";

const NAMES = { a: "alice", b: "bob", c: "carol" } as const;

type Who = keyof typeof NAMES;

const linkOf = (name: string) =>
  `https://www.youtube.com/watch?v=${name.padEnd(11, "0")}`;

test("transcript: a removed Set is left out of a list and never fails it", async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-removed-"));
  const databasePath = path.join(directory, "library.sqlite");
  const devicesPath = path.join(directory, "devices.json");
  const people = Object.entries(NAMES);

  await writeFile(
    devicesPath,
    JSON.stringify({
      keys: people.map(([personId]) => ({
        addedAt: "2026-09-29T00:00:00.000Z",
        id: `${personId}-key`,
        label: "test",
        lastUsedAt: null,
        personId,
        scope: "daily",
        tokenHash: hashToken(`${personId}-token`),
      })),
      people: [
        { id: "host", removed: false, username: "host" },
        ...people.map(([id, username]) => ({ id, removed: false, username })),
      ],
      version: 2,
    })
  );

  const app = createApp({ databasePath, devicesPath });

  const call = (
    who: Who,
    method: string,
    url: string,
    payload?: Record<string, boolean | number | string | string[]>
  ) =>
    request(app, {
      accessMode: "device",
      headers: { authorization: `Bearer ${who}-token` },
      host: "orbis.example.test",
      method,
      payload,
      url,
    });

  try {
    const t = transcript();
    const names = new Map<string, string>();

    const save = async (who: Who, name: string) => {
      const id = idIn(await call(who, "POST", "/sets", { url: linkOf(name) }));
      names.set(id, name);

      return id;
    };

    /** Prints an answer as its status and the Sets it names, in their order. */
    const step = async (label: string, ...args: Parameters<typeof call>) => {
      const response = await call(...args);
      const text = JSON.stringify(response.json());

      const listed = new Set(
        [...text.matchAll(/"id":"(?<id>[^"]+)"/gu)].flatMap(
          ({ groups }) => names.get(groups?.id ?? "") ?? []
        )
      );

      t.step(label, [response.statusCode, ...listed].join(" "));
    };

    const kept = await save("a", "kept");
    const gone = await save("a", "gone");
    const heard = await save("a", "heard");
    const secret = await save("c", "secret");
    const db = new Database(databasePath);
    db.run("UPDATE sets SET download_state = 'ready', duration_seconds = 3600");
    db.close();

    await call("a", "PATCH", "/me", { social: true });
    await call("b", "PATCH", "/me", { social: true });

    const playlistId = idIn(
      await call("a", "POST", "/playlists", { name: "Together" })
    );

    const members = `/playlists/${playlistId}/sets`;
    await call("a", "PUT", members, { setIds: [gone, kept] });
    await call("a", "PUT", `/playlists/${playlistId}/collaboration`, {
      collaborative: true,
    });
    await call("a", "PUT", `/playlists/${playlistId}/editors`, {
      editorIds: ["b"],
    });
    // Playing starts a Listen, and leaves only the Set played in the queue.
    await call("a", "PUT", "/queue/active", { setId: heard });
    await call("a", "POST", "/queue/completion", { setId: heard });
    await call("a", "PUT", "/queue/active", { setId: kept });

    const readAll = async () => {
      await step("b reads a's Listens", "b", "GET", "/people/a/listens");
      await step("b reads a's Library", "b", "GET", "/people/a/sets");
      await step("b reads a's Playlists", "b", "GET", "/people/a/playlists");
      await step(
        "b opens the shared one",
        "b",
        "GET",
        `/playlists/${playlistId}`
      );
      await step("b reorders it", "b", "PUT", members, {
        setIds: [kept, gone],
      });
      await step("a puts it back", "a", "PUT", members, {
        setIds: [gone, kept],
      });
      await step("a reads the queue", "a", "GET", "/queue");
      await step(
        "a asks which Playlists fit",
        "a",
        "GET",
        `/sets/${kept}/playlist-suggestions`
      );
    };

    t.step("- a keeps both", "");
    await readAll();
    t.step("- a removes gone, which a Playlist holds, and heard", "");
    await call("a", "DELETE", `/sets/${gone}`);
    await call("a", "DELETE", `/sets/${heard}`);
    await readAll();
    await step("b plays the shared one", "b", "PUT", "/queue/playlist", {
      playlistId,
    });

    t.step("- a Set b may not see stays refused", "");
    await step("b plays gone", "b", "PUT", "/queue/active", { setId: gone });
    await step("b says they play gone", "b", "POST", "/presence/actions", {
      actionId: "a1",
      actionNumber: 1,
      kind: "play",
      sessionId: "s1",
      setId: gone,
    });
    await step("b adds secret", "b", "PUT", members, {
      setIds: [gone, kept, secret],
    });
    await step("a's Playlist", "a", "GET", `/playlists/${playlistId}`);

    expect(t.text()).toMatchInlineSnapshot(`
      "
      - a keeps both  -> 
      b reads a's Listens  -> 200 kept heard
      b reads a's Library  -> 200 heard gone kept
      b reads a's Playlists  -> 200 gone kept
      b opens the shared one  -> 200 gone kept
      b reorders it  -> 200 kept gone
      a puts it back  -> 200 gone kept
      a reads the queue  -> 200 kept
      a asks which Playlists fit  -> 200
      - a removes gone, which a Playlist holds, and heard  -> 
      b reads a's Listens  -> 200 kept
      b reads a's Library  -> 200 kept
      b reads a's Playlists  -> 200 gone kept
      b opens the shared one  -> 200 gone kept
      b reorders it  -> 200 kept gone
      a puts it back  -> 200 gone kept
      a reads the queue  -> 200 kept
      a asks which Playlists fit  -> 200
      b plays the shared one  -> 200 kept
      - a Set b may not see stays refused  -> 
      b plays gone  -> 404
      b says they play gone  -> 404
      b adds secret  -> 404
      a's Playlist  -> 200 gone kept
      "
    `);
  } finally {
    await app.dispose();
    await rm(directory, { force: true, recursive: true });
  }
});
