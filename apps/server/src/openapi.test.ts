import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";

import {
  AppleMusicSearchSchema,
  AudioStateSchema,
  CollectionSchema,
  ListeningQueueSchema,
  PlaylistImportSchema,
  PlaylistSchema,
  SavedSetSchema,
  SaveSetResultSchema,
} from "@orbis/contracts/http-api";
import { Ajv } from "ajv";
import { Schema } from "effect";

import { createTestApp as createApp } from "./test-app.js";

const Samples = Schema.Struct({
  appleMusicSearch: AppleMusicSearchSchema,
  audioGrant: Schema.Struct({ url: Schema.String }),
  audioState: AudioStateSchema,
  collection: CollectionSchema,
  collections: Schema.Struct({ collections: Schema.Array(CollectionSchema) }),
  health: Schema.Struct({ status: Schema.Literal("ok") }),
  library: Schema.Struct({ sets: Schema.Array(SavedSetSchema) }),
  me: Schema.Struct({
    autoDownload: Schema.Boolean,
    host: Schema.Boolean,
    id: Schema.String,
    social: Schema.Boolean,
    username: Schema.String,
  }),
  people: Schema.Struct({
    people: Schema.Array(
      Schema.Struct({ id: Schema.String, username: Schema.String })
    ),
  }),
  playlist: PlaylistSchema,
  playlistImports: Schema.Array(PlaylistImportSchema),
  playlists: Schema.Struct({ playlists: Schema.Array(PlaylistSchema) }),
  queue: Schema.Struct({ queue: ListeningQueueSchema }),
  saveResult: SaveSetResultSchema,
  savedSet: SavedSetSchema,
  socialFilters: Schema.Struct({ appear: Schema.Boolean, see: Schema.Boolean }),
  tags: Schema.Struct({ tags: Schema.Array(Schema.String) }),
});

const samples = Schema.decodeUnknownSync(Samples)(
  JSON.parse(
    readFileSync(
      new URL(
        "../../apple/OrbisTests/Fixtures/contract-responses.json",
        import.meta.url
      ),
      "utf-8"
    )
  )
);

const OpenApiResponse = Schema.Struct({
  content: Schema.optionalKey(
    Schema.Record(
      Schema.String,
      Schema.Struct({ schema: Schema.Record(Schema.String, Schema.Unknown) })
    )
  ),
});

const OpenApiDocument = Schema.Struct({
  openapi: Schema.String,
  paths: Schema.Record(
    Schema.String,
    Schema.Record(
      Schema.String,
      Schema.Struct({
        operationId: Schema.String,
        responses: Schema.Record(Schema.String, OpenApiResponse),
      })
    )
  ),
});

const decodeOpenApiDocument = Schema.decodeUnknownSync(OpenApiDocument);

/** Operations that answer with a list of Sets. */
const LIBRARY_OPERATIONS = new Set([
  "library.collectionSets",
  "library.heavyRotation",
  "people.sets",
  "playlists.replaceMembers",
  "sets.list",
]);

const sampleKeyFor = (operationId: string): keyof typeof samples => {
  if (operationId === "appleMusic.search") {
    return "appleMusicSearch";
  }

  if (operationId === "sets.save") {
    return "saveResult";
  }

  if (LIBRARY_OPERATIONS.has(operationId)) {
    return "library";
  }

  if (operationId === "sets.audioState") {
    return "audioState";
  }

  if (operationId === "sets.audioGrant") {
    return "audioGrant";
  }

  if (operationId === "playlists.list") {
    return "playlists";
  }

  if (
    operationId.startsWith("playlists.") &&
    operationId !== "playlists.replaceSetPlaylists"
  ) {
    return "playlist";
  }

  if (operationId.startsWith("queue.")) {
    return "queue";
  }

  if (operationId === "library.tags") {
    return "tags";
  }

  if (operationId === "library.collections") {
    return "collections";
  }

  if (
    [
      "library.createCollection",
      "library.removeCollection",
      "library.updateCollection",
    ].includes(operationId)
  ) {
    return "collection";
  }

  if (operationId.startsWith("people.")) {
    if (operationId === "people.list") {
      return "people";
    }

    if (operationId === "people.filters") {
      return "socialFilters";
    }

    return "me";
  }

  if (operationId === "system.health") {
    return "health";
  }

  if (
    operationId.startsWith("sets.") ||
    operationId.startsWith("library.") ||
    operationId === "playlists.replaceSetPlaylists"
  ) {
    return "savedSet";
  }

  throw new Error(`No Swift sample for ${operationId}`);
};

const autoTag = {
  facet: "sound",
  id: "house",
  name: "House",
  origin: "title",
  state: "applied",
};

const fact = {
  checkedAt: null,
  known: "unverified",
  name: "House",
  relation: "plays",
  sources: [],
  subject: { facet: "artist", id: "artist:ada", name: "Ada" },
  value: "house",
  wrong: false,
};

const autoTagDetail = {
  aliases: ["house music"],
  facet: "sound",
  id: "house",
  facts: [fact],
  name: "House",
  sources: [],
};

/** The Swift client has no Automatic Tags screen yet, so these samples live here. */
const AUTO_TAG_SAMPLES = new Map<string, unknown>([
  ["autoTags.checkFact", autoTagDetail],
  [
    "autoTags.decide",
    {
      ...samples.savedSet,
      analysis: null,
      autoTags: [autoTag],
      bpm: 126,
      rejectedAutoTags: [],
      suggestedAutoTags: [{ ...autoTag, state: "suggested" }],
    },
  ],
  ["autoTags.define", autoTagDetail],
  ["autoTags.facts", { facts: [{ ...fact, setCount: 2 }], total: 1 }],
  [
    "autoTags.list",
    {
      autoTags: [
        {
          aliases: ["house music"],
          currentCount: 1,
          facet: "sound",
          id: "house",
          matchCount: 1,
          name: "House",
          setCount: 2,
        },
      ],
      currentSetCount: 1,
      librarySetCount: 2,
    },
  ],
  ["autoTags.read", autoTagDetail],
  [
    "autoTags.run",
    {
      artistLine: "Artist",
      autoTags: [autoTag],
      cleanTitle: "Title",
      newTags: ["House"],
      suggestedAutoTags: [],
      tags: "stored",
      title: "not-configured",
    },
  ],
  [
    "autoTags.suggestPlaylists",
    {
      suggestions: [
        {
          playlistId: "a",
          playlistName: "House",
          score: 0.5,
          similarSetIds: ["b"],
        },
      ],
    },
  ],
]);

const sampleFor = (operationId: string) => {
  // OrbisKit reads only `status`; the server also names its build for deploy canaries.
  if (operationId === "system.health") {
    return { ...samples.health, commit: "unknown", version: "0.0.0" };
  }

  if (operationId === "diagnostics.playback") {
    return { accepted: 2, rejected: 0 };
  }

  // OrbisKit's `SetPage` reads this; the app screen that shows it comes with PAL-2233.
  if (operationId === "sets.read") {
    return {
      ...samples.savedSet,
      analysis: {
        bpmCurve: [{ bpm: 140, seconds: 90 }],
        durationSeconds: 7206.1,
        integratedLufs: -13.5,
        loudnessCurve: [{ lufs: -12.1, seconds: 30 }],
        medianBpm: 140,
        sections: [
          { bpm: 140, endSeconds: 6045, name: "Locked in", startSeconds: 0 },
        ],
      },
    };
  }

  if (
    [
      "sets.tracklist",
      "sets.retryTracklist",
      "sets.pasteTracklist",
      "sets.previewTracklist",
    ].includes(operationId)
  ) {
    return {
      cues: [
        {
          appleMusicId: null,
          artist: "Artist",
          artworkUrl: null,
          position: 0,
          startSeconds: 12,
          title: "Song",
        },
      ],
      state: "ready",
    };
  }

  if (
    [
      "playlists.collaboration",
      "playlists.setCollaboration",
      "playlists.setEditors",
    ].includes(operationId)
  ) {
    return { collaborative: true, editorIds: ["b"] };
  }

  const creator = { id: "a", username: "alice" };

  if (operationId === "playlists.shared") {
    return { playlists: [{ ...samples.playlist, creator }] };
  }

  if (operationId === "playlists.read") {
    return {
      ...samples.playlist,
      creator,
      role: "editor",
      sets: [samples.savedSet],
    };
  }

  if (operationId === "playlists.import") {
    return samples.playlistImports[0];
  }

  if (operationId === "playlists.importStatus") {
    return samples.playlistImports[1];
  }

  if (operationId === "people.friendPlaylists") {
    return { playlists: [{ ...samples.playlist, sets: [samples.savedSet] }] };
  }

  if (operationId === "people.friendListens") {
    return {
      listens: [
        {
          finishedAt: null,
          set: samples.savedSet,
          startedAt: "2026-09-29T00:00:00.000Z",
        },
      ],
      nextCursor: null,
    };
  }

  // The Swift client has no filters screen yet, so this sample lives here.
  if (operationId === "people.socialFilters") {
    return {
      people: [{ appear: true, id: "b", see: false, username: "bob" }],
    };
  }

  // The Swift client has no Devices screen yet, so these samples live here.
  const device = {
    addedAt: "2026-09-29T00:00:00.000Z",
    current: true,
    id: "a1b2c3d4e5f6",
    label: "Laptop",
    lastUsedAt: null,
  };

  if (operationId === "devices.list") {
    return { devices: [device] };
  }

  if (operationId === "devices.revoke") {
    return device;
  }

  if (operationId === "devices.signInCode") {
    return { code: "ABCD2345", expiresAt: "2026-09-29T00:10:00.000Z" };
  }

  if (
    operationId === "devices.findSignInRequest" ||
    operationId === "devices.approveSignInRequest"
  ) {
    return {
      code: "482719",
      label: "Living room TV",
      platform: "tvOS",
      requestedAt: "2026-09-29T00:00:00.000Z",
    };
  }

  if (operationId === "share.set") {
    return {
      artworkUrl: null,
      creator: "Boiler Room",
      id: "a1b2c3d4e5f6",
      source: "youtube",
      title: "Peggy Gou | Boiler Room Seoul",
      url: "https://www.youtube.com/watch?v=abcdefghijk",
    };
  }

  if (operationId === "presence.act") {
    return {
      outcome: "accepted",
      session: {
        actionNumber: 1,
        leaseExpiresAt: "2026-09-29T00:00:30.000Z",
        ownerGeneration: 1,
        sessionId: "phone-s1",
        setId: "a1b2c3d4e5f6",
        state: "playing",
      },
    };
  }

  return samples[sampleKeyFor(operationId)];
};

/** Operations whose success body is not JSON, by the content type they declare. */
const STREAMED_CONTENT = new Map([
  ["events.subscribe", "text/event-stream"],
  ["share.image", "image/png"],
  ["share.page", "text/html; charset=utf-8"],
]);

test("the served OpenAPI document accepts the Swift response samples", async () => {
  const app = createApp();

  try {
    const response = await app.handler(
      new Request("http://localhost/openapi.json", {
        headers: { "x-orbis-test-auth": "fixture" },
      }),
      "device"
    );

    expect(response.status).toBe(200);
    const document = decodeOpenApiDocument(await response.json());
    expect(document.openapi).toBe("3.1.0");
    const ajv = new Ajv({ strict: false, validateFormats: false });
    let checked = 0;
    const special: [string, unknown][] = [];

    for (const operations of Object.values(document.paths)) {
      for (const [method, operation] of Object.entries(operations)) {
        if (!["get", "post", "put", "patch", "delete"].includes(method)) {
          continue;
        }

        // The Swift fixture holds no sign-in or admin samples.
        if (
          operation.operationId.startsWith("admin.") ||
          operation.operationId.startsWith("signIn.")
        ) {
          continue;
        }

        if (operation.operationId === "sets.audio") {
          special.push(
            ["sets.audio 200", operation.responses["200"]],
            ["sets.audio 206", operation.responses["206"]]
          );
          checked += 1;
          continue;
        }

        const streamed = STREAMED_CONTENT.get(operation.operationId);

        if (streamed !== undefined) {
          special.push([
            operation.operationId,
            operation.responses["200"]?.content?.[streamed],
          ]);
          checked += 1;
          continue;
        }

        const sample =
          AUTO_TAG_SAMPLES.get(operation.operationId) ??
          sampleFor(operation.operationId);

        for (const [status, declared] of Object.entries(operation.responses)) {
          if (Number(status) < 200 || Number(status) >= 300) {
            continue;
          }

          const schema = declared.content?.["application/json"]?.schema;
          expect(schema).toBeDefined();

          if (schema === undefined) {
            throw new Error(
              `${operation.operationId} ${status} has no JSON schema`
            );
          }

          const valid = ajv.compile(schema);
          expect(valid(sample)).toBe(true);
          checked += 1;
        }
      }
    }

    expect(checked).toBe(75);
    expect(
      special.flatMap(([id, declared]) => (declared === undefined ? [id] : []))
    ).toEqual([]);
  } finally {
    await app.dispose();
  }
});
