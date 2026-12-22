import type { AutoTag } from "@orbis/contracts";
import { and, eq } from "drizzle-orm";
import { Array as Arr, Effect, Order } from "effect";

import { loadFacts } from "./auto-tag-facts.js";
import type { Facts } from "./auto-tag-facts.js";
import { canonical, loadNames, oneOf } from "./auto-tag-names.js";
import {
  keyOf,
  orderAutoTags,
  PERSONAL_PREFIX,
  TEMPO_PREFIX,
  tempoTag,
} from "./auto-tag-rules.js";
import {
  autoTagFacts,
  autoTagNames,
  personAutoTags,
  setAnalysis,
  setAutoTagDecisions,
  setAutoTags,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import type { VocabularyTag } from "./tag-proposer.js";

interface PlacedTag extends AutoTag {
  readonly rank: number;
}

interface FoundTag extends PlacedTag {
  /** The run named it on this Set, and did not only inherit it from an artist or a series. */
  readonly proposed: boolean;
}

/** Places a corrected tag before what a run found, and a tag the Host added by hand after it. */
const CORRECTED_RANK = -100;

const ADDED_RANK = 10_000;

/** True for a tag that neither the Set's own text nor the Host stands behind. */
const isGuess = ({ origin, state }: PlacedTag) =>
  (origin === "proposed" || origin === "artist") &&
  (state === "applied" || state === "suggested");

/** A Set's shared tags: what the last run found, then the Host's corrections, then their decisions. */
const placeTags = (
  found: readonly FoundTag[],
  decisions: ReadonlyMap<string, PlacedTag>,
  facts: Facts | null
) => {
  const placed = new Map<string, PlacedTag>(found.map((tag) => [tag.id, tag]));

  const heard = new Set(
    found.flatMap(({ id, proposed }) => (proposed ? [id] : []))
  );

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

/**
 * The Automatic Tags of each Set. `viewerId` names whose own tags join them: a friend reads a Set
 * through its owner's Library, so without a viewer nothing learned from a Playlist is read at all.
 */
export const readSetTags = Effect.fn("AutoTags.read")(function* readSetTags(
  setIds: readonly string[],
  viewerId?: string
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

  // bounded-read: one measured tempo at most for each Set asked for (primary key).
  const measured = yield* db
    .select({ bpm: setAnalysis.medianBpm, setId: setAnalysis.setId })
    .from(setAnalysis)
    .where(oneOf(setAnalysis.setId, setIds));

  const personal =
    viewerId === undefined ? [] : yield* readPersonal(viewerId, setIds);

  const [checked] = yield* db
    .select({ subjectId: autoTagFacts.subjectId })
    .from(autoTagFacts)
    .where(eq(autoTagFacts.known, "host"))
    .limit(1);

  // Only the Host's own facts change a read, so most reads load none.
  const facts = checked ? yield* loadFacts(db, yield* loadNames(db)) : null;

  const foundBySet = Arr.groupBy(found, ({ setId }) => setId);
  const decidedBySet = Arr.groupBy(decided, ({ setId }) => setId);
  const personalBySet = Arr.groupBy(personal, ({ setId }) => setId);
  const bpmBySet = new Map(measured.map(({ bpm, setId }) => [setId, bpm]));

  return new Map(
    setIds.map((setId): [string, SetTags] => {
      // The best row of a tag comes last, so it is the one kept when an alias joins two.
      const best = Arr.sort(foundBySet[setId] ?? [], bestLast);

      const decisions = new Map(
        Arr.sort(decidedBySet[setId] ?? [], acceptedLast).map((tag) => [
          tag.id,
          { ...tag, rank: ADDED_RANK },
        ])
      );

      const tags = placeTags(best, decisions, facts);

      for (const row of personalBySet[setId] ?? []) {
        const id = row.sharedId ?? `${PERSONAL_PREFIX}${row.key}`;
        const shared = tags.get(id);

        if (!shared || shared.state === "suggested") {
          tags.set(id, {
            facet: row.sharedFacet ?? row.facet,
            id,
            name: row.sharedName ?? row.name,
            origin: "playlists",
            rank: ADDED_RANK + row.rank,
            state: row.state,
          });
        }
      }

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
