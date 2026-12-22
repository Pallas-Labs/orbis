import type { SavedSet } from "@orbis/contracts";
import type { PlaylistSuggestionsSchema } from "@orbis/contracts/http-api";
import { eq } from "drizzle-orm";
import { Array as Arr, Effect, Order } from "effect";

import { playlists, playlistSets } from "./db/schema.js";
import { Database } from "./db/service.js";
import { Library } from "./library.js";

/** A Playlist fits as well as its members nearest to the Set do, so one outlier does not decide. */
const NEAREST_MEMBERS = 3;

const MAX_SUGGESTIONS = 5;

interface TaggedSet {
  readonly id: string;
  readonly tags: readonly { readonly id: string }[];
}

interface Group {
  readonly id: string;
  readonly members: readonly TaggedSet[];
  readonly name: string;
}

/**
 * Compares Sets of one library by their tags. A shared tag counts by its rarity: next to nothing when
 * every Set has it, the most when two do. The answer runs from 0 to 1.
 */
const makeSimilarity = (library: readonly TaggedSet[]) => {
  const counts = new Map<string, number>();

  for (const { tags } of library) {
    for (const { id } of tags) {
      counts.set(id, (counts.get(id) ?? 0) + 1);
    }
  }

  const weigh = (tags: TaggedSet["tags"]) =>
    tags.reduce(
      (sum, { id }) =>
        sum +
        Math.log((library.length + 1) / (counts.get(id) ?? library.length)) **
          2,
      0
    );

  return (a: TaggedSet, b: TaggedSet): number => {
    const theirs = new Set(b.tags.map(({ id }) => id));
    const shared = weigh(a.tags.filter(({ id }) => theirs.has(id)));

    return shared === 0 ? 0 : shared / Math.sqrt(weigh(a.tags) * weigh(b.tags));
  };
};

const bestFirst = Order.mapInput(
  Order.flip(Order.Number),
  ({ score }: { readonly score: number }) => score
);

/** The groups a Set's tags fit, best first. A shared tag counts by how rare it is in `library`. */
export const rankGroups = (
  set: TaggedSet,
  groups: readonly Group[],
  library: readonly TaggedSet[]
): (typeof PlaylistSuggestionsSchema.Type)["suggestions"] => {
  const similarity = makeSimilarity(library);

  const ranked = groups.map(({ id, members, name }) => {
    const nearest = Arr.sort(
      members.map((member) => ({
        id: member.id,
        score: similarity(set, member),
      })),
      bestFirst
    )
      .slice(0, NEAREST_MEMBERS)
      .filter(({ score }) => score > 0);

    return {
      playlistId: id,
      playlistName: name,
      score:
        nearest.reduce((sum, { score }) => sum + score, 0) / NEAREST_MEMBERS,
      similarSetIds: nearest.map((member) => member.id),
    };
  });

  return Arr.sort(ranked, bestFirst).filter(({ score }) => score > 0);
};

/**
 * What a Set is compared by. A tag that came from the Person's own Playlists would only repeat the
 * Playlists it came from, so it is left out.
 */
const taggedSet = ({ autoTags, id }: SavedSet): TaggedSet => ({
  id,
  tags: (autoTags ?? []).filter(({ origin }) => origin !== "playlists"),
});

/** The caller's own Playlists that a Set would fit and is not in yet. It adds the Set to none. */
export const suggestPlaylists = Effect.fn("PlaylistSuggestions.suggest")(
  function* suggestPlaylists(personId: string, setId: string) {
    const db = yield* Database;
    const library = yield* Library;
    const set = yield* library.find(setId);

    // bounded-read: one Person's own Playlists, each capped by MAX_SETS_PER_PLAYLIST.
    const rows = yield* db
      .select({
        name: playlists.name,
        playlistId: playlists.id,
        setId: playlistSets.setId,
      })
      .from(playlists)
      .innerJoin(playlistSets, eq(playlistSets.playlistId, playlists.id))
      .where(eq(playlists.creatorId, personId));

    const saved = yield* library.list({});
    const known = new Set<string>(saved.map(({ id }) => id));

    const others = yield* library.byIds([
      ...new Set(
        [...rows.map((row) => row.setId), setId].filter((id) => !known.has(id))
      ),
    ]);

    const all = new Map<string, TaggedSet>(
      [...saved, ...others].map((item) => [item.id, taggedSet(item)])
    );

    const groups = Object.entries(
      Arr.groupBy(rows, ({ playlistId }) => playlistId)
    )
      .filter(([, members]) => members.every((row) => row.setId !== setId))
      .map(([id, members]) => ({
        id,
        members: members.flatMap((row) => all.get(row.setId) ?? []),
        name: members[0].name,
      }));

    const target = all.get(setId) ?? taggedSet(set);

    return {
      suggestions: rankGroups(target, groups, [...all.values()]).slice(
        0,
        MAX_SUGGESTIONS
      ),
    };
  }
);
