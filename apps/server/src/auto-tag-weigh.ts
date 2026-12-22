import { and, eq } from "drizzle-orm";
import { Array as Arr, Effect } from "effect";

import { APPLY_SCORE, makeWeigher } from "./auto-tag-evidence.js";
import type { Candidate, WeighedSet } from "./auto-tag-evidence.js";
import type { Facts } from "./auto-tag-facts.js";
import type { Names, Tag } from "./auto-tag-names.js";
import { setAnalysis, setAutoTagDecisions, setAutoTags } from "./db/schema.js";
import type { Database } from "./db/service.js";

type Found = Tag & Pick<Candidate, "origin" | "proposed">;

const isNamed = ({ origin }: Found) =>
  origin === "title" || origin === "channel";

/** What the vocabulary itself says about a tag, whichever of its names holds it. */
interface Known {
  readonly places: ReadonlySet<string>;
  /** Seeded with its links, or accepted by the Host on any Set. */
  readonly vouched: ReadonlySet<string>;
}

/** One Set's tags as evidence: what the last run found, and what the Host accepted or knows. */
const candidatesOf = (
  rows: readonly Found[],
  decided: {
    readonly accepted: readonly Tag[];
    readonly rejected: Set<string>;
  },
  names: Names,
  facts: Facts,
  { places, vouched }: Known
): Candidate[] => {
  const found = new Map(
    rows.flatMap((row) => (decided.rejected.has(row.id) ? [] : [[row.id, row]]))
  );

  const accepted = new Set(decided.accepted.map(({ id }) => id));

  const givenBy = (tags: readonly Tag[]) =>
    tags.flatMap(({ facet, id }) =>
      facet === "artist"
        ? facts
            .given(id)
            .filter(
              ({ known, tag }) =>
                known !== "unverified" && !decided.rejected.has(tag.id)
            )
        : []
    );

  // An artist the Set's text names, or the Host accepted, speaks for the Set.
  const givenByHost = givenBy(decided.accepted);

  const given = [
    ...givenByHost,
    ...givenBy([...found.values()].filter(isNamed)),
  ].map(({ tag }) => tag);

  const confident = new Set(given.map(({ id }) => id));

  // A fact the Host confirmed only where it is heard still needs the run to have named it.
  const hosted = new Set([
    ...accepted,
    ...givenByHost.flatMap(({ known, reach, tag }) =>
      known === "host" && reach === "heard" ? [] : [tag.id]
    ),
  ]);

  for (const tag of [...decided.accepted, ...given]) {
    if (!found.has(tag.id)) {
      found.set(tag.id, { ...tag, origin: "correction", proposed: false });
    }
  }

  return [...found.values()].map((tag) => {
    const uploader =
      tag.facet === "series" &&
      tag.origin === "channel" &&
      !vouched.has(tag.id) &&
      facts.given(tag.id).every(({ known }) => known !== "host");

    const unheard =
      !tag.proposed &&
      !isNamed(tag) &&
      tag.origin !== "tracklist" &&
      !hosted.has(tag.id);

    return {
      ...tag,
      anchored:
        (isNamed(tag) && !uploader) ||
        tag.origin === "tracklist" ||
        (confident.has(tag.id) && !unheard) ||
        accepted.has(tag.id),
      confident: confident.has(tag.id),
      place: places.has(tag.id),
      tempo: names.tempoOf(tag.id),
      unheard,
      uploader,
    };
  });
};

/**
 * Applies every tag whose evidence is enough and suggests the rest, on every Set, because one Set's
 * tags are evidence for another's. It runs whenever evidence changes: a run's answer, a decision, a
 * fact or a tag's names. So a tag that a decision applied elsewhere is a suggestion again once the
 * Host takes the decision back.
 */
export const weighTags = Effect.fn("AutoTags.weigh")(function* weighTags(
  tx: typeof Database.Service,
  names: Names,
  facts: Facts
) {
  // bounded-read: the evidence is the whole library, a few dozen tags for each Set.
  const found = yield* tx.select().from(setAutoTags);
  // bounded-read: the Host's own decisions.
  const decisions = yield* tx.select().from(setAutoTagDecisions);

  // bounded-read: one measured tempo for each Set.
  const measured = yield* tx
    .select({ bpm: setAnalysis.medianBpm, setId: setAnalysis.setId })
    .from(setAnalysis);

  const bpms = new Map(measured.map(({ bpm, setId }) => [setId, bpm]));
  const foundBySet = Arr.groupBy(found, ({ setId }) => setId);
  const decidedBySet = Arr.groupBy(decisions, ({ setId }) => setId);

  const spellings = [...names.byId.values()];

  const known: Known = {
    places: new Set(
      spellings.flatMap(({ canonicalId, place }) =>
        place ? [canonicalId] : []
      )
    ),
    vouched: new Set([
      ...spellings.flatMap(({ canonicalId, sources }) =>
        sources === "[]" ? [] : [canonicalId]
      ),
      ...decisions.flatMap(({ nameId, state }) =>
        state === "accepted" ? (names.tag(nameId)?.id ?? []) : []
      ),
    ]),
  };

  const library = Arr.dedupe([
    ...Object.keys(foundBySet),
    ...Object.keys(decidedBySet),
  ]).map((id): WeighedSet => {
    const decidedAs = (state: "accepted" | "rejected") =>
      (decidedBySet[id] ?? []).flatMap((decision) =>
        decision.state === state ? (names.tag(decision.nameId) ?? []) : []
      );

    const rows = (foundBySet[id] ?? []).flatMap(
      ({ nameId, origin, proposed }) => {
        const tag = names.tag(nameId);

        return tag ? [{ ...tag, origin, proposed }] : [];
      }
    );

    return {
      bpm: bpms.get(id) ?? null,
      id,
      tags: candidatesOf(
        rows,
        {
          accepted: decidedAs("accepted"),
          rejected: new Set(decidedAs("rejected").map((tag) => tag.id)),
        },
        names,
        facts,
        known
      ),
    };
  });

  const weigher = makeWeigher(library);

  const applied = new Map(
    library.map((set) => {
      const scoreOf = weigher(set);

      return [
        set.id,
        new Set(
          set.tags.flatMap((tag) =>
            scoreOf(tag) >= APPLY_SCORE ? [tag.id] : []
          )
        ),
      ];
    })
  );

  for (const { nameId, setId, state: before } of found) {
    const id = names.tag(nameId)?.id ?? nameId;

    const state =
      applied.get(setId)?.has(id) === true ? "applied" : "suggested";

    if (state !== before) {
      yield* tx
        .update(setAutoTags)
        .set({ state })
        .where(
          and(eq(setAutoTags.setId, setId), eq(setAutoTags.nameId, nameId))
        );
    }
  }
});
