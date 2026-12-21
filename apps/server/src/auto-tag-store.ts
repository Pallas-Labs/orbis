import { and, eq } from "drizzle-orm";
import { Array as Arr, Effect } from "effect";

import { APPLY_SCORE, makeWeigher, originOf } from "./auto-tag-evidence.js";
import type { SetText, WeighedSet } from "./auto-tag-evidence.js";
import { loadFacts } from "./auto-tag-facts.js";
import type { Facts } from "./auto-tag-facts.js";
import { findOrAddTag, loadNames } from "./auto-tag-names.js";
import type { Names, Tag } from "./auto-tag-names.js";
import { acceptTags, nameId, nameKey } from "./auto-tag-rules.js";
import type { NamedFacet } from "./auto-tag-rules.js";
import { insertBatches } from "./db/batches.js";
import {
  autoTagFacts,
  personAutoTags,
  setAnalysis,
  setAutoTagDecisions,
  setAutoTags,
} from "./db/schema.js";
import type { Database } from "./db/service.js";
import type { TagProposalSchema } from "./tag-proposer.js";

const loadWeighed = Effect.fn("AutoTags.loadWeighed")(function* loadWeighed(
  tx: typeof Database.Service,
  names: Names,
  facts: Facts
) {
  // bounded-read: the evidence is the whole library, a few dozen tags for each Set.
  const found = yield* tx.select().from(setAutoTags);
  // bounded-read: the Host's own decisions.
  const decided = yield* tx.select().from(setAutoTagDecisions);

  // bounded-read: one measured tempo for each Set.
  const measured = yield* tx
    .select({ bpm: setAnalysis.medianBpm, setId: setAnalysis.setId })
    .from(setAnalysis);

  const bpms = new Map(measured.map(({ bpm, setId }) => [setId, bpm]));
  const decidedBySet = Arr.groupBy(decided, ({ setId }) => setId);

  return Object.entries(Arr.groupBy(found, ({ setId }) => setId)).map(
    ([id, rows]): WeighedSet => {
      const decisions = (decidedBySet[id] ?? []).flatMap((decision) => {
        const tag = names.tag(decision.nameId);

        return tag ? [{ ...decision, tag }] : [];
      });

      const tags = new Map(
        rows.flatMap((row) => {
          const tag = names.tag(row.nameId);

          return tag
            ? [[tag.id, { ...tag, origin: row.origin, proposed: row.proposed }]]
            : [];
        })
      );

      for (const { state, tag } of decisions) {
        if (state === "rejected") {
          tags.delete(tag.id);
        }
      }

      const accepted = new Set(
        decisions.flatMap(({ state, tag }) =>
          state === "accepted" ? [tag.id] : []
        )
      );

      // An artist the Set's text names, or the Host accepted, speaks for the Set.
      const confident = new Set(
        [...accepted, ...tags.keys()].flatMap((subject) =>
          names.tag(subject)?.facet === "artist" &&
          (accepted.has(subject) ||
            ["title", "channel"].includes(tags.get(subject)?.origin ?? ""))
            ? facts
                .given(subject)
                .flatMap(({ known, tag }) =>
                  known === "unverified" ? [] : [tag.id]
                )
            : []
        )
      );

      return {
        bpm: bpms.get(id) ?? null,
        id,
        tags: [...tags.values()].map((tag) => ({
          ...tag,
          confident: confident.has(tag.id),
          tempo: names.tempoOf(tag.id),
        })),
      };
    }
  );
});

/**
 * Applies the tags whose evidence is enough: those of the Set just stored, and the suggestions on
 * other Sets that share one of its tags, since one more Set with a tag is evidence for it. A tag
 * already applied stays applied.
 */
const weighAgain = Effect.fn("AutoTags.weigh")(function* weighAgain(
  tx: typeof Database.Service,
  setId: string,
  names: Names,
  facts: Facts
) {
  const library = yield* loadWeighed(tx, names, facts);
  const scoreOf = makeWeigher(library);
  const byId = new Map(library.map((set) => [set.id, set]));
  const carried = new Set(byId.get(setId)?.tags.map(({ id }) => id));

  // bounded-read: the tags that wait for more evidence.
  const waiting = yield* tx
    .select({ nameId: setAutoTags.nameId, setId: setAutoTags.setId })
    .from(setAutoTags)
    .where(eq(setAutoTags.state, "suggested"));

  for (const row of waiting) {
    const set = byId.get(row.setId);
    const id = names.tag(row.nameId)?.id;
    const tag = set?.tags.find((candidate) => candidate.id === id);

    if (set && tag && carried.has(tag.id) && scoreOf(set, tag) >= APPLY_SCORE) {
      yield* tx
        .update(setAutoTags)
        .set({ state: "applied" })
        .where(
          and(
            eq(setAutoTags.setId, row.setId),
            eq(setAutoTags.nameId, row.nameId)
          )
        );
    }
  }
});

/**
 * Stores one run's answer in place of the last one, and returns the names it added. The answer is
 * the proposer's tags and what Orbis already keeps about the artists and series among them. An
 * artist counts only when the Set's own title or channel names it, or the Host accepted it, so a
 * wrong guess brings nothing else with it.
 */
export const storeProposal = Effect.fn("AutoTags.store")(
  function* storeProposal(
    tx: typeof Database.Service,
    setId: string,
    answer: typeof TagProposalSchema.Type,
    text: SetText
  ) {
    const names = yield* loadNames(tx);
    const added: string[] = [];

    const tagFor = (named: Pick<Tag, "facet" | "name">) =>
      findOrAddTag(tx, names, named).pipe(
        Effect.map((result) => {
          if (result.added) {
            added.push(result.tag.name);
          }

          return result.tag;
        })
      );

    const proposed = yield* Effect.forEach(acceptTags(answer.tags), tagFor, {
      concurrency: 1,
    });

    // bounded-read: the Host's own decisions on one Set.
    const decisions = yield* tx
      .select()
      .from(setAutoTagDecisions)
      .where(eq(setAutoTagDecisions.setId, setId));

    const decidedTags = (state: "accepted" | "rejected") =>
      decisions.flatMap((decision) =>
        decision.state === state ? (names.tag(decision.nameId) ?? []) : []
      );

    const accepted = decidedTags("accepted");
    const rejected = new Set(decidedTags("rejected").map(({ id }) => id));

    const isNamed = (tag: Tag) =>
      ["title", "channel"].includes(
        originOf(tag.facet, names.spellings(tag.id), text, false)
      );

    const named = [...accepted, ...proposed.filter(isNamed)].filter(
      ({ facet, id }) =>
        (facet === "artist" || facet === "series") && !rejected.has(id)
    );

    const subjects = [...new Map(named.map((tag) => [tag.id, tag])).values()];

    const before = yield* loadFacts(tx, names);

    // An artist is looked up once: only the Set that taught Orbis about it can teach it again.
    for (const about of answer.about) {
      const subject =
        names.tag(nameId(about.facet, about.name)) ??
        names.tag(nameId("artist", about.name));

      if (
        subject &&
        subjects.some(({ id }) => id === subject.id) &&
        before.facts.every(
          ({ known, learnedFrom, relation, subject: { id } }) =>
            id !== subject.id ||
            relation !== "plays" ||
            known === "host" ||
            learnedFrom === setId
        )
      ) {
        // A series books many sounds, so what it books says nothing about one Set's.
        const learned = yield* Effect.forEach(
          acceptTags(about.tags).filter(
            ({ facet }) => subject.facet === "artist" || facet !== "sound"
          ),
          tagFor,
          { concurrency: 1 }
        );

        const rows = [
          ...new Map(learned.map((tag) => [tag.id, tag])).keys(),
        ].map((id, rank) => ({
          known: "unverified" as const,
          learnedFrom: setId,
          rank,
          relation: "plays" as const,
          sources: "[]",
          subjectId: subject.id,
          value: id,
          wrong: false,
        }));

        yield* tx
          .delete(autoTagFacts)
          .where(
            and(
              eq(autoTagFacts.subjectId, subject.id),
              eq(autoTagFacts.learnedFrom, setId)
            )
          );

        for (const batch of insertBatches(autoTagFacts, rows)) {
          yield* (
            tx
              .insert(autoTagFacts)
              .values(batch)
              // The Host's word on the same fact stays, right or wrong.
              .onConflictDoNothing()
          );
        }
      }
    }

    const facts = yield* loadFacts(tx, names);

    // The Host's own facts are not stored on the Set: every read applies them as they stand.
    const known = subjects.flatMap(({ id }) =>
      facts.given(id).filter((fact) => fact.known !== "host")
    );

    const taughtElsewhere = new Set(
      known.flatMap(({ learnedFrom, tag }) =>
        learnedFrom === setId ? [] : [tag.id]
      )
    );

    const proposedIds = new Set(proposed.map(({ id }) => id));

    const candidates = new Map(
      [...proposed, ...known.map(({ tag }) => tag)].map((tag) => [tag.id, tag])
    );

    for (const id of rejected) {
      candidates.delete(id);
    }

    const rows = [...candidates.values()].map((tag, rank) => ({
      nameId: tag.id,
      origin: originOf(
        tag.facet,
        names.spellings(tag.id),
        text,
        taughtElsewhere.has(tag.id)
      ),
      proposed: proposedIds.has(tag.id),
      rank,
      setId,
      state: "suggested" as const,
    }));

    yield* tx.delete(setAutoTags).where(eq(setAutoTags.setId, setId));

    for (const batch of insertBatches(setAutoTags, rows)) {
      yield* tx.insert(setAutoTags).values(batch);
    }

    yield* weighAgain(tx, setId, names, facts);

    return added;
  }
);

/** Stores what one Person's Playlists say about a Set. That Person's own decisions stay. */
export const storePersonalTags = Effect.fn("AutoTags.storePersonal")(
  function* storePersonalTags(
    tx: typeof Database.Service,
    input: {
      readonly personId: string;
      readonly setId: string;
      readonly tags: readonly { facet: NamedFacet; name: string }[];
    }
  ) {
    yield* tx
      .delete(personAutoTags)
      .where(
        and(
          eq(personAutoTags.personId, input.personId),
          eq(personAutoTags.setId, input.setId),
          eq(personAutoTags.state, "applied")
        )
      );

    const rows = acceptTags(input.tags).map(({ facet, name }, rank) => ({
      facet,
      key: nameKey(name),
      name,
      personId: input.personId,
      rank,
      setId: input.setId,
      state: "applied" as const,
    }));

    for (const batch of insertBatches(personAutoTags, rows)) {
      yield* tx.insert(personAutoTags).values(batch).onConflictDoNothing();
    }
  }
);
