import { Database as Sqlite } from "bun:sqlite";
import { expect, test } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import type { AutoTag } from "@orbis/contracts";
import { Effect } from "effect";

import { Metadata } from "./metadata.js";
import { TagProposer } from "./tag-proposer.js";
import type { ProposalInput } from "./tag-proposer.js";
import { createTestApp as createApp } from "./test-app.js";
import { idIn, request, waitUntil } from "./test-http.js";
import { TitleReviser } from "./title-reviser.js";
import { Versos } from "./versos.js";
import type { TracklistPoll } from "./versos.js";

const URL_OF_SET = "https://www.youtube.com/watch?v=abcdefghijk";

const songs = (...titles: string[]): TracklistPoll => ({
  cues: titles.map((title, position) => ({
    appleMusicId: null,
    artist: "First Artist",
    artworkUrl: null,
    position,
    startSeconds: position * 60,
    title,
  })),
  state: "ready",
});

const nameTags = (names: readonly string[]) =>
  names.map((name) => ({ facet: "vibe" as const, name }));

/** What a run says about a Set: Dark and Dreamy always, and Playful once it reads a Tracklist. */
const proposal = ({ set }: ProposalInput) => ({
  about: [],
  set: { id: set.id, title: set.title },
  tags: nameTags(
    set.tracklist.length === 0
      ? ["Dark", "Dreamy"]
      : ["Dark", "Dreamy", "Playful"]
  ),
});

const heard = ({ set }: ProposalInput) =>
  set.tracklist.map(({ title }) => title);

interface World {
  details: Promise<unknown>;
  proposer: Promise<unknown>;
  versos: TracklistPoll;
}

/** A service whose Versos, details read and proposer answer when the test says so. */
const makeGroup = async () => {
  const directory = await mkdtemp(path.join(tmpdir(), "orbis-tags-"));
  const databasePath = path.join(directory, "library.sqlite");
  /** The songs each run read, one entry for each call. */
  const shared: string[][] = [];
  const personal: string[][] = [];
  const titles: string[] = [];

  const world: World = {
    details: Promise.resolve(),
    proposer: Promise.resolve(),
    versos: { state: "pending" },
  };

  const sql = (text: string) => {
    const db = new Sqlite(databasePath);

    try {
      return db.query(text).all();
    } finally {
      db.close();
    }
  };

  const open = ({ asks = true, tags = true } = {}) =>
    createApp({
      databasePath,
      logging: { silent: true },
      metadata: Metadata.layerOf({
        details: () =>
          Effect.promise(async () => {
            await world.details;

            return {
              chapters: [],
              creator: "Harbour",
              creatorId: null,
              creatorUrl: null,
              description: "",
              durationSeconds: 3600,
              genre: null,
              releasedAt: null,
              tags: [],
              thumbnailUrl: null,
              title: "Night mix",
            };
          }),
        enrich: () =>
          Effect.succeed({
            artworkLargeUrl: null,
            artworkUrl: null,
            creator: "Harbour",
            durationSeconds: 3600,
            releasedAt: null,
            title: "Night mix",
          }),
      }),
      ...(tags && {
        tagProposer: TagProposer.layerOf({
          propose: (input) =>
            Effect.promise(async () => {
              shared.push(heard(input));
              await world.proposer;

              return proposal(input);
            }),
          proposeForPerson: (input) =>
            Effect.sync(() => {
              personal.push(heard(input));

              return { set: proposal(input).set, tags: [] };
            }),
        }),
        titleReviser: TitleReviser.layerOf({
          readTitle: ({ title }) =>
            Effect.sync(() => {
              titles.push(title);

              return {
                event: null,
                mixName: title,
                month: null,
                numbers: [],
                performers: [],
                series: null,
                year: null,
              };
            }),
        }),
      }),
      versos: asks
        ? Versos.layerOf({
            poll: () => Effect.sync(() => world.versos),
            request: () => Effect.succeed({ requestId: "job" }),
          })
        : Versos.unconfigured(),
    });

  return {
    open,
    personal,
    remove: () => rm(directory, { force: true, recursive: true }),
    settled: (job: string) =>
      waitUntil(
        () =>
          sql(
            `SELECT 1 FROM set_jobs WHERE job = '${job}' AND settled_at IS NOT NULL`
          ).length === 1,
        { message: `The ${job} run did not finish` }
      ),
    shared,
    sql,
    titles,
    world,
  };
};

type Group = Awaited<ReturnType<typeof makeGroup>>;

type App = ReturnType<Group["open"]>;

const withGroup = async (
  run: (group: Group, open: Group["open"]) => Promise<void>
) => {
  const group = await makeGroup();
  const apps: App[] = [];

  try {
    await run(group, (options) => {
      const app = group.open(options);
      apps.push(app);

      return app;
    });
  } finally {
    await Promise.all(apps.map((app) => app.dispose()));
    await group.remove();
  }
};

const save = async (app: App) =>
  idIn(
    await request(app, {
      method: "POST",
      payload: { url: URL_OF_SET },
      url: "/sets",
    })
  );

const names = (tags: readonly AutoTag[] = []) => tags.map(({ name }) => name);

/** The tags a Set shows, those it only suggests, and those the Host refused. */
const read = async (app: App, id: string) => {
  const response = await request(app, { method: "GET", url: `/sets/${id}` });
  const set = response.json();

  return {
    applied: names(set.autoTags),
    rejected: names(set.rejectedAutoTags),
    suggested: names(set.suggestedAutoTags),
  };
};

const paste = (app: App, id: string, text: string) =>
  request(app, {
    method: "PUT",
    payload: { text },
    url: `/sets/${id}/tracklist`,
  });

/** A Set saved before Orbis asked Versos: its details are read, and it waits for its turn. */
const savedBefore = async (group: Group) => {
  const app = group.open({ asks: false, tags: false });
  const id = await save(app);
  await waitUntil(
    () =>
      group.sql("SELECT 1 FROM sets WHERE details_state = 'filled'").length ===
      1
  );
  await app.dispose();
  group.sql("DELETE FROM tracklist_asks");

  return id;
};

test("PAL-4578: the clean title does not wait, and a new Set's tags are worked out once, with its Tracklist", async () => {
  await withGroup(async (group, open) => {
    const detailsRead = Promise.withResolvers<undefined>();
    group.world.details = detailsRead.promise;
    const first = open();
    const id = await save(first);
    await group.settled("title");
    expect(group.titles).toEqual(["Night mix"]);
    await read(first, id);

    detailsRead.resolve(undefined);
    await waitUntil(
      () =>
        group.sql("SELECT 1 FROM tracklist_asks WHERE request_id IS NOT NULL")
          .length === 1
    );
    await read(first, id);
    // A restart leaves the request open with no run behind it, and the tags wait for that too.
    await first.dispose();
    group.sql("DELETE FROM set_jobs WHERE job = 'title'");
    const app = open();
    // One read starts every run that is due, so tags that did not wait would start with the title.
    await read(app, id);
    await group.settled("title");

    group.world.versos = songs("First song");
    await app.readDueTracklists();
    await group.settled("tags");
    await read(app, id);
    expect(group.shared).toEqual([["First song"]]);
  });
});

test("PAL-4578: a Set that waits for its turn is tagged at once, and again when its Tracklist arrives", async () => {
  await withGroup(async (group, open) => {
    const id = await savedBefore(group);
    const app = open();

    const list = await request(app, {
      method: "POST",
      payload: { name: "Late" },
      url: "/playlists",
    });

    await request(app, {
      method: "PUT",
      payload: { setIds: [id] },
      url: `/playlists/${idIn(list)}/sets`,
    });
    await read(app, id);
    await group.settled("tags:host");
    expect(await read(app, id)).toEqual({
      applied: [],
      rejected: [],
      suggested: ["Dark", "Dreamy"],
    });
    await request(app, {
      method: "PUT",
      payload: {
        decisions: [
          { id: "dark", state: "accepted" },
          { id: "dreamy", state: "rejected" },
        ],
      },
      url: `/sets/${id}/auto-tags`,
    });

    group.world.versos = songs("First song");
    await app.readDueTracklists();
    await waitUntil(() => group.personal.length === 2);
    await group.settled("tags:host");
    expect(await read(app, id)).toEqual({
      applied: ["Dark"],
      rejected: ["Dreamy"],
      suggested: ["Playful"],
    });
    expect(group.shared).toEqual([[], ["First song"]]);
    expect(group.personal).toEqual([[], ["First song"]]);
    expect(group.titles).toEqual(["Night mix"]);
  });
});

test("PAL-4578: a Tracklist that arrives during a run replaces what that run found", async () => {
  await withGroup(async (group, open) => {
    const id = await savedBefore(group);
    const answer = Promise.withResolvers<undefined>();
    group.world.proposer = answer.promise;
    const app = open();
    await read(app, id);
    await waitUntil(() => group.shared.length === 1);

    group.world.versos = songs("First song");
    await app.readDueTracklists();
    await waitUntil(
      () =>
        group.sql("SELECT 1 FROM sets WHERE tracklist_state = 'ready'")
          .length === 1
    );
    // The paste asks for tags in its own request, so the run that is out is surely asked again.
    await paste(app, id, "0:00 First Artist - Second song");
    answer.resolve(undefined);
    await group.settled("tags");
    expect(group.shared).toEqual([[], ["Second song"]]);
    const { suggested } = await read(app, id);
    expect(suggested).toEqual(["Dark", "Dreamy", "Playful"]);
  });
});

test("PAL-4578: a pasted Tracklist ends the wait, and the same songs again cost no run", async () => {
  await withGroup(async (group, open) => {
    const app = open();
    const id = await save(app);
    await waitUntil(
      () =>
        group.sql("SELECT 1 FROM tracklist_asks WHERE request_id IS NOT NULL")
          .length === 1
    );
    await paste(app, id, "0:00 First Artist - First song");
    await group.settled("tags");
    const answer = Promise.withResolvers<undefined>();
    group.world.proposer = answer.promise;
    await paste(app, id, "0:30 First Artist - First song");
    // No run can finish now, so tags that are still settled were never made due.
    await group.settled("tags");
    await paste(app, id, "0:00 First Artist - Second song");
    answer.resolve(undefined);
    await waitUntil(() => group.shared.length === 2);
    await group.settled("tags");
    expect(group.shared).toEqual([["First song"], ["Second song"]]);
  });
});
