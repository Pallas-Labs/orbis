import type { AutoTag } from "@orbis/contracts";
import { DescriptiveFacet } from "@orbis/contracts/http-api";
import { and, eq } from "drizzle-orm";
import { Array as Arr, Effect, Order, Schema } from "effect";

import { KNOWN_TAG_SETS } from "./auto-tag-evidence.js";
import { loadFacts } from "./auto-tag-facts.js";
import type { Facts } from "./auto-tag-facts.js";
import { canonical, loadNames, oneOf } from "./auto-tag-names.js";
import {
  keyOf,
  nameKey,
  orderAutoTags,
  PERSONAL_PREFIX,
  TEMPO_PREFIX,
  tempoTag,
} from "./auto-tag-rules.js";
import {
  autoTagFacts,
  autoTagNames,
  personAutoTags,
  playlists,
  playlistSets,
  setAnalysis,
  setAutoTagDecisions,
  setAutoTags,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import type { VocabularyTag } from "./tag-proposer.js";

interface PlacedTag extends AutoTag {
  readonly rank: number;
}

/** Places a corrected tag before what a run found, and a tag the Host added by hand after it. */
const CORRECTED_RANK = -100;

const ADDED_RANK = 10_000;

/** True for a tag that neither the Set's own text nor the Host stands behind. */
const isGuess = ({ origin, state }: PlacedTag) =>
  (origin === "proposed" || origin === "artist") &&
  (state === "applied" || state === "suggested");

/**
 * A Set's shared tags: what the last run found, then the Host's corrections, then their decisions.
 * `heard` holds the tags the run named itself, and did not only inherit from an artist or a series.
 */
const placeTags = (
  found: readonly PlacedTag[],
  heard: ReadonlySet<string>,
  decisions: ReadonlyMap<string, PlacedTag>,
  facts: Facts | null
) => {
  const placed = new Map(found.map((tag) => [tag.id, tag]));

  for (const [id, decision] of decisions) {
    placed.set(id, {
      ...(placed.get(id) ?? decision),
      state: decision.state,
    });
  }

  if (!facts) {
    return placed;
  }

  const subjects = [...placed.values()].filter(
    ({ facet, state }) =>
      (facet === "artist" || facet === "series") &&
      (state === "applied" || state === "accepted")
  );

  for (const subject of subjects) {
    for (const { tag } of facts.refused(subject.id)) {
      const guess = placed.get(tag.id);

      // Another performer on the Set can still be known for it.
      const isKnown = subjects.some(({ id }) =>
        facts.given(id).some((fact) => fact.tag.id === tag.id)
      );

      if (guess && isGuess(guess) && !isKnown) {
        placed.delete(tag.id);
      }
    }

    for (const [index, fact] of facts.given(subject.id).entries()) {
      const { known, reach, tag } = fact;

      if (known !== "host" || decisions.has(tag.id)) {
        continue;
      }

      if (reach === "all") {
        placed.set(tag.id, {
          ...tag,
          origin: "correction",
          rank: CORRECTED_RANK + index,
          state: "applied",
        });

        continue;
      }

      const here = placed.get(tag.id) ?? {
        ...tag,
        origin: "artist",
        rank: ADDED_RANK + index,
        state: "suggested",
      };

      placed.set(
        tag.id,
        heard.has(tag.id) ? { ...here, state: "applied" } : here
      );
    }
  }

  return placed;
};

type Placed = Pick<PlacedTag, "rank" | "state">;

const bestLast = Order.combineAll<Placed>([
  Order.mapInput(Order.Boolean, ({ state }) => state === "applied"),
  Order.mapInput(Order.flip(Order.Number), ({ rank }) => rank),
]);

const acceptedLast = Order.mapInput(
  Order.Boolean,
  ({ state }: Pick<Placed, "state">) => state === "accepted"
);

const NO_TAGS = {
  heard: new Set<string>(),
  tags: new Map<string, PlacedTag>(),
};

/** How many of these Sets carry each tag, applied on evidence or accepted by the Host. */
const countCarriers = (
  sets: readonly (ReadonlyMap<string, PlacedTag> | undefined)[]
) => {
  const counts = new Map<string, number>();

  for (const tags of sets) {
    for (const { id, state } of tags?.values() ?? []) {
      if (state === "applied" || state === "accepted") {
        counts.set(id, (counts.get(id) ?? 0) + 1);
      }
    }
  }

  return counts;
};

export interface SetTags {
  /** The applied and accepted tags, with the caller's own and the measured tempo. */
  readonly autoTags: readonly AutoTag[];
  readonly bpm: number | null;
  readonly rejectedAutoTags: readonly AutoTag[];
  readonly suggestedAutoTags: readonly AutoTag[];
}

/** The tags one Person's own Playlists gave these Sets, with the shared tag of the same name. */
const readPersonal = Effect.fn("AutoTags.readPersonal")(function* readPersonal(
  personId: string,
  setIds: readonly string[]
) {
  const db = yield* Database;

  // bounded-read: one Person's own tags on the Sets asked for.
  return yield* db
    .select({
      facet: personAutoTags.facet,
      key: personAutoTags.key,
      name: personAutoTags.name,
      place: canonical.place,
      rank: personAutoTags.rank,
      setId: personAutoTags.setId,
      sharedFacet: canonical.facet,
      sharedId: canonical.id,
      sharedName: canonical.name,
      state: personAutoTags.state,
    })
    .from(personAutoTags)
    .leftJoin(autoTagNames, eq(autoTagNames.id, personAutoTags.key))
    .leftJoin(canonical, eq(canonical.id, autoTagNames.canonicalId))
    .where(
      and(
        eq(personAutoTags.personId, personId),
        oneOf(personAutoTags.setId, setIds)
      )
    );
});

const isDescriptive = Schema.is(DescriptiveFacet);

/**
 * Each of a Person's own Playlists that holds one of the Sets asked for: its Sets, and the sound,
 * vibe or scene that its whole name spells. The name itself goes no further than this.
 */
export const readOwnPlaylists = Effect.fn("AutoTags.readOwnPlaylists")(
  function* readOwnPlaylists(personId: string, setIds: readonly string[]) {
    const db = yield* Database;

    // bounded-read: one Person's own Playlists, each capped by MAX_SETS_PER_PLAYLIST.
    const rows = yield* db
      .select({
        name: playlists.name,
        playlistId: playlistSets.playlistId,
        setId: playlistSets.setId,
      })
      .from(playlistSets)
      .innerJoin(playlists, eq(playlists.id, playlistSets.playlistId))
      .where(eq(playlists.creatorId, personId));

    const holding = Object.values(
      Arr.groupBy(rows, ({ playlistId }) => playlistId)
    )
      .map((members) => ({
        key: nameKey(members[0].name),
        members: new Set(members.map(({ setId }) => setId)),
      }))
      .filter(({ members }) => setIds.some((id) => members.has(id)));

    // bounded-read: one name at most for each Playlist (primary key).
    const named = yield* db
      .select({
        facet: canonical.facet,
        id: canonical.id,
        key: autoTagNames.id,
        name: canonical.name,
      })
      .from(autoTagNames)
      .innerJoin(canonical, eq(canonical.id, autoTagNames.canonicalId))
      .where(
        oneOf(
          autoTagNames.id,
          holding.map(({ key }) => key)
        )
      );

    return holding.map(({ key, members }) => ({
      members,
      tag: named.find((tag) => tag.key === key && isDescriptive(tag.facet)),
    }));
  }
);

/** Applies the tags that a Person's Playlists around this Set are named after, unless decided on. */
const applyPlaylistNames = (
  tags: Map<string, PlacedTag>,
  setId: string,
  ownPlaylists: Effect.Success<ReturnType<typeof readOwnPlaylists>>
) => {
  for (const { members, tag } of ownPlaylists) {
    if (
      tag &&
      members.has(setId) &&
      (tags.get(tag.id)?.state ?? "suggested") === "suggested"
    ) {
      tags.set(tag.id, {
        facet: tag.facet,
        id: tag.id,
        name: tag.name,
        origin: "playlists",
        rank: ADDED_RANK,
        state: "applied",
      });
    }
  }
};

/** The shared tags of each Set, the same for everyone, and the ids its last run named itself. */
const readShared = Effect.fn("AutoTags.readShared")(function* readShared(
  setIds: readonly string[]
) {
  const db = yield* Database;

  // bounded-read: the tags of the Sets asked for, at most a few dozen each.
  const found = yield* db
    .select({
      facet: canonical.facet,
      id: canonical.id,
      name: canonical.name,
      origin: setAutoTags.origin,
      proposed: setAutoTags.proposed,
      rank: setAutoTags.rank,
      setId: setAutoTags.setId,
      state: setAutoTags.state,
    })
    .from(setAutoTags)
    .innerJoin(autoTagNames, eq(autoTagNames.id, setAutoTags.nameId))
    .innerJoin(canonical, eq(canonical.id, autoTagNames.canonicalId))
    .where(oneOf(setAutoTags.setId, setIds));

  // bounded-read: the Host's decisions on the Sets asked for.
  const decided = yield* db
    .select({
      facet: canonical.facet,
      id: canonical.id,
      name: canonical.name,
      origin: setAutoTagDecisions.origin,
      setId: setAutoTagDecisions.setId,
      state: setAutoTagDecisions.state,
    })
    .from(setAutoTagDecisions)
    .innerJoin(autoTagNames, eq(autoTagNames.id, setAutoTagDecisions.nameId))
    .innerJoin(canonical, eq(canonical.id, autoTagNames.canonicalId))
    .where(oneOf(setAutoTagDecisions.setId, setIds));

  const [checked] = yield* db
    .select({ subjectId: autoTagFacts.subjectId })
    .from(autoTagFacts)
    .where(eq(autoTagFacts.known, "host"))
    .limit(1);

  // Only the Host's own facts change a read, so most reads load none.
  const facts = checked ? yield* loadFacts(db, yield* loadNames(db)) : null;

  const foundBySet = Arr.groupBy(found, ({ setId }) => setId);
  const decidedBySet = Arr.groupBy(decided, ({ setId }) => setId);

  return new Map(
    setIds.map((setId) => {
      const rows = foundBySet[setId] ?? [];

      const heard = new Set(
        rows.flatMap(({ id, proposed }) => (proposed ? [id] : []))
      );

      const decisions = new Map(
        Arr.sort(decidedBySet[setId] ?? [], acceptedLast).map((tag) => [
          tag.id,
          { ...tag, rank: ADDED_RANK },
        ])
      );

      // The best row of a tag comes last, so it is the one kept when an alias joins two.
      const tags = placeTags(Arr.sort(rows, bestLast), heard, decisions, facts);

      return [setId, { heard, tags }];
    })
  );
});

/**
 * The Automatic Tags of each Set. `viewerId` names whose own tags join them: a friend reads a Set
 * through its owner's Library, so without a viewer nothing learned from a Playlist is read at all.
 *
 * What a personal run answered applies only when the shared run named it too, or enough other Sets
 * of one of that Person's Playlists carry it on shared evidence. A place never does. A Playlist
 * named after a tag is the Person's own word, so its Sets have that tag. This is worked out on each
 * read, so it follows the Playlists, and a new rule needs no new run.
 */
export const readSetTags = Effect.fn("AutoTags.read")(function* readSetTags(
  setIds: readonly string[],
  viewerId?: string
) {
  const db = yield* Database;

  // bounded-read: one measured tempo at most for each Set asked for (primary key).
  const measured = yield* db
    .select({ bpm: setAnalysis.medianBpm, setId: setAnalysis.setId })
    .from(setAnalysis)
    .where(oneOf(setAnalysis.setId, setIds));

  const personal =
    viewerId === undefined ? [] : yield* readPersonal(viewerId, setIds);

  const ownPlaylists =
    viewerId === undefined ? [] : yield* readOwnPlaylists(viewerId, setIds);

  const undecided = personal.filter(({ state }) => state === "applied");

  // Only a tag still to be decided needs the evidence of the Sets beside it.
  const evidence = ownPlaylists.filter(({ members }) =>
    undecided.some(({ setId }) => members.has(setId))
  );

  const shared = yield* readShared(
    Arr.dedupe([...setIds, ...evidence.flatMap(({ members }) => [...members])])
  );

  const carriedIn = evidence.map(({ members }) => ({
    counts: countCarriers([...members].map((id) => shared.get(id)?.tags)),
    members,
  }));

  /** Whether enough Sets beside this one in a Playlist carry the tag on shared evidence. */
  const isCarried = (setId: string, id: string) =>
    carriedIn.some(
      ({ counts, members }) =>
        members.has(setId) && (counts.get(id) ?? 0) >= KNOWN_TAG_SETS
    );

  const personalBySet = Arr.groupBy(personal, ({ setId }) => setId);
  const bpmBySet = new Map(measured.map(({ bpm, setId }) => [setId, bpm]));

  return new Map(
    setIds.map((setId): [string, SetTags] => {
      const { heard, tags: sharedTags } = shared.get(setId) ?? NO_TAGS;
      const tags = new Map(sharedTags);

      for (const row of personalBySet[setId] ?? []) {
        const id = row.sharedId ?? `${PERSONAL_PREFIX}${row.key}`;
        const known = tags.get(id);
        let { state }: Pick<PlacedTag, "state"> = row;

        if (state === "applied") {
          // A run may use the Group's names only. One stored before that rule stays out of sight.
          if (row.sharedId === null) {
            continue;
          }

          const isAgreed =
            (sharedTags.has(id) && heard.has(id)) || isCarried(setId, id);

          state = isAgreed && row.place !== true ? "applied" : "suggested";
        }

        if (!known || (known.state === "suggested" && state !== "suggested")) {
          tags.set(id, {
            facet: row.sharedFacet ?? row.facet,
            id,
            name: row.sharedName ?? row.name,
            origin: "playlists",
            rank: ADDED_RANK + row.rank,
            state,
          });
        }
      }

      applyPlaylistNames(tags, setId, ownPlaylists);
      const bpm = bpmBySet.get(setId) ?? null;

      const inState = (...states: AutoTag["state"][]) =>
        orderAutoTags(
          [...tags.values()].filter(({ state }) => states.includes(state))
        );

      return [
        setId,
        {
          autoTags: [
            ...inState("applied", "accepted"),
            ...(bpm === null ? [] : [tempoTag(bpm)]),
          ],
          bpm,
          rejectedAutoTags: inState("rejected"),
          suggestedAutoTags: inState("suggested"),
        },
      ];
    })
  );
});

/** The tags a proposer can reuse, with every name they go by. */
export const readVocabulary = Effect.fn("AutoTags.vocabulary")(
  function* readVocabulary() {
    const db = yield* Database;
    const names = yield* loadNames(db);
    const facts = yield* loadFacts(db, names);

    return [...names.byId.values()].flatMap(
      ({ canonicalId, facet, id, name }): VocabularyTag[] => {
        const [, ...aliases] = names.spellings(id);

        return id === canonicalId
          ? [
              {
                aliases,
                facet,
                isNot: facts.isNot(id),
                known: facts.given(id).length > 0,
                name,
              },
            ]
          : [];
      }
    );
  }
);

/** The names of each tag of the Group by id, for a list that shows them. */
export const readAliases = Effect.fn("AutoTags.aliases")(
  function* readAliases() {
    const names = yield* loadNames(yield* Database);

    return (id: string): string[] => names.spellings(id).slice(1);
  }
);

/**
 * The tags these ids name now: an alias its tag, a Person's own tag the shared one. `viewerId` finds
 * the facet of a tag that is only that Person's.
 */
export const currentTags = Effect.fn("AutoTags.current")(function* currentTags(
  ids: readonly string[],
  viewerId?: string
) {
  if (ids.length === 0) {
    return [];
  }

  const db = yield* Database;
  const names = yield* loadNames(db);

  // bounded-read: one Person's own tags among the ids asked for.
  const own = yield* db
    .selectDistinct({ facet: personAutoTags.facet, key: personAutoTags.key })
    .from(personAutoTags)
    .where(
      and(
        eq(personAutoTags.personId, viewerId ?? ""),
        oneOf(personAutoTags.key, ids.map(keyOf))
      )
    );

  const ownFacets = new Map(own.map(({ facet, key }) => [key, facet]));

  return ids.map((id) => {
    const tag = names.tag(keyOf(id));

    if (tag) {
      return { facet: tag.facet, id: tag.id };
    }

    const facet = id.startsWith(TEMPO_PREFIX)
      ? "tempo"
      : (ownFacets.get(keyOf(id)) ?? `unknown:${id}`);

    return { facet, id };
  });
});

/** The names the Host rejected for a Set. */
export const readRejected = Effect.fn("AutoTags.rejected")(
  function* readRejected(setId: string) {
    const db = yield* Database;

    // bounded-read: the Host's own decisions on one Set.
    return yield* db
      .select({ id: canonical.id, name: canonical.name })
      .from(setAutoTagDecisions)
      .innerJoin(autoTagNames, eq(autoTagNames.id, setAutoTagDecisions.nameId))
      .innerJoin(canonical, eq(canonical.id, autoTagNames.canonicalId))
      .where(
        and(
          eq(setAutoTagDecisions.setId, setId),
          eq(setAutoTagDecisions.state, "rejected")
        )
      );
  }
);
