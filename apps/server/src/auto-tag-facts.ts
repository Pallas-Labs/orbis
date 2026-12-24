import type { Fact, FactCheck, FactList } from "@orbis/contracts";
import { and, eq } from "drizzle-orm";
import { Array as Arr, Clock, Effect, Order, Schema } from "effect";

import {
  findOrAddTag,
  forgetNames,
  loadNames,
  oneOf,
} from "./auto-tag-names.js";
import type { Names, Tag } from "./auto-tag-names.js";
import { acceptTags, cleanName, isBroad, nameId } from "./auto-tag-rules.js";
import { weighTags } from "./auto-tag-weigh.js";
import { autoTagFacts, autoTagNames } from "./db/schema.js";
import { Database } from "./db/service.js";
import { LibraryError } from "./errors.js";
import { storeCleanTitles } from "./title-store.js";
import { isoOf } from "./wall-clock.js";

export const decodeSources = Schema.decodeUnknownSync(
  Schema.fromJsonString(Schema.Array(Schema.String))
);

const refused = (message: string) =>
  new LibraryError({ message, statusCode: 400 });

/** Where a `host` fact says it was learned, by the Sets it reaches. */
const LEARNED_FROM = { all: "host", heard: "host-heard" } as const;

/** A fact that an artist or a series is known for a tag. */
interface GivenTag {
  readonly known: Fact["known"];
  /** The Set a run read it from, `seed`, or one of `LEARNED_FROM`. */
  readonly learnedFrom: string;
  /** `all` when the Host put the tag on every Set of the subject's. */
  readonly reach: keyof typeof LEARNED_FROM;
  readonly tag: Tag;
}

const reachOf = ({
  known,
  learnedFrom,
}: Pick<GivenTag, "known" | "learnedFrom">): GivenTag["reach"] =>
  known === "host" && learnedFrom === LEARNED_FROM.all ? "all" : "heard";

const byAuthority = Order.mapInput(
  Order.Boolean,
  ({ known }: Pick<Fact, "known">) => known !== "host"
);

/** Everything Orbis knows about its artists and series, the Host's word first. */
export const loadFacts = Effect.fn("AutoTags.loadFacts")(function* loadFacts(
  db: typeof Database.Service,
  names: Names
) {
  // bounded-read: a few dozen facts for each artist and series the Group knows.
  const rows = yield* db.select().from(autoTagFacts).orderBy(autoTagFacts.rank);

  const facts = Arr.sort(
    rows.flatMap((row) => {
      const subject = names.tag(row.subjectId);
      const tag = row.relation === "is-not" ? undefined : names.tag(row.value);

      // A spelling the Host has since split off or moved is no longer this name's.
      const holds =
        row.relation === "is-not" ||
        (row.relation === "plays" && tag !== undefined) ||
        row.wrong ||
        tag?.id === subject?.id;

      return subject && holds ? [{ ...row, subject, tag }] : [];
    }),
    byAuthority
  );

  const bySubject = Arr.groupBy(facts, ({ subject }) => subject.id);

  const tagsWhere = (subjectId: string, wrong: boolean): GivenTag[] => {
    const seen = new Set<string>();

    return (bySubject[subjectId] ?? []).flatMap(
      ({ known, learnedFrom, relation, tag, wrong: isWrong }) => {
        if (relation !== "plays" || !tag || seen.has(tag.id)) {
          return [];
        }

        // Two spellings of one fact can both be kept; the Host's is read first and settles it.
        seen.add(tag.id);

        return isWrong === wrong
          ? [
              {
                known,
                learnedFrom,
                reach: reachOf({ known, learnedFrom }),
                tag,
              },
            ]
          : [];
      }
    );
  };

  return {
    facts,
    /** The tags an artist or a series is known for. */
    given: (subjectId: string) => tagsWhere(subjectId, false),
    /** What the name must not be taken for. */
    isNot: (subjectId: string): string[] =>
      (bySubject[subjectId] ?? []).flatMap(({ relation, value, wrong }) =>
        relation === "is-not" && !wrong ? [value] : []
      ),
    /** The tags the Host said it is not known for. */
    refused: (subjectId: string) => tagsWhere(subjectId, true),
  };
});

export type Facts = Effect.Success<ReturnType<typeof loadFacts>>;

export const factOf = (names: Names, row: Facts["facts"][number]): Fact => ({
  checkedAt: row.checkedAt,
  known: row.known,
  name:
    row.relation === "plays"
      ? (row.tag?.name ?? row.value)
      : (names.byId.get(row.value)?.name ?? row.value),
  relation: row.relation,
  sources: decodeSources(row.sources),
  subject: row.subject,
  value: row.value,
  wrong: row.wrong,
});

/** Facts of one standing, those that affect the most Sets first. `counts` holds Sets by tag. */
export const listFacts = Effect.fn("AutoTags.listFacts")(function* listFacts(
  counts: ReadonlyMap<string, number>,
  { known, limit }: { readonly known: Fact["known"]; readonly limit: number }
) {
  const db = yield* Database;
  const names = yield* loadNames(db);

  const found = (yield* loadFacts(db, names)).facts
    .filter((row) => row.known === known)
    .map((row) => ({
      ...factOf(names, row),
      setCount: counts.get(row.subject.id) ?? 0,
    }));

  return {
    facts: Arr.sort(
      found,
      Order.combineAll<(typeof found)[number]>([
        Order.mapInput(Order.flip(Order.Number), ({ setCount }) => setCount),
        Order.mapInput(Order.String, ({ subject }) => subject.name),
      ])
    ).slice(0, limit),
    total: found.length,
  } satisfies FactList;
});

/** Joins a spelling to its artist or series, or makes it a name of its own again. */
const moveSpelling = Effect.fn("AutoTags.moveSpelling")(function* moveSpelling(
  tx: typeof Database.Service,
  names: Names,
  { id, name, subject }: { id: string; name: string; subject: Tag },
  joined: boolean
) {
  const owner = names.tag(id);

  const isOthers = owner !== undefined && owner.id !== subject.id;

  if (id === subject.id || (isOthers && joined)) {
    return yield* refused(`${name} is a name of its own.`);
  }

  // Refusing a name this one never had moves nothing.
  if (!joined && (isOthers || !owner)) {
    return;
  }

  if (!joined && isBroad(subject.facet, name)) {
    return yield* forgetNames(tx, [id]);
  }

  const row = { canonicalId: joined ? subject.id : id, facet: subject.facet };

  yield* tx
    .insert(autoTagNames)
    .values({ ...row, id, name })
    .onConflictDoUpdate({ set: row, target: autoTagNames.id });
});

/** The value a fact is kept under: a tag's id, a spelling's own id, or the words themselves. */
const valueOf = Effect.fn("AutoTags.factValue")(function* valueOf(
  tx: typeof Database.Service,
  names: Names,
  subject: Tag,
  { facet, name, relation }: Pick<FactCheck, "facet" | "name" | "relation">
) {
  const clean = cleanName(name);

  if (clean === null) {
    return yield* refused("A fact needs a letter or a number.");
  }

  if (relation === "is-not") {
    return clean;
  }

  if (relation === "spelled") {
    return nameId(subject.facet, clean);
  }

  const known = names.tag(nameId(facet ?? "sound", clean));

  if (!known && facet === undefined) {
    return yield* refused(
      "Say whether a new tag is a sound, a vibe or a scene."
    );
  }

  const [named] = acceptTags([{ facet: facet ?? "sound", name: clean }]);

  if (!named) {
    return yield* refused("Name a tag this facet can have.");
  }

  return (yield* findOrAddTag(tx, names, named)).tag.id;
});

/**
 * Records the Host's word on one fact, which no run or research changes. `right` confirms or adds
 * it, `wrong` keeps it as wrong so nothing brings it back, and `instead` also adds the right one.
 * A fact Orbis had keeps to the Sets where it is heard. One nobody had reaches them all, since the
 * model may know only a namesake.
 */
export const checkFact = Effect.fn("AutoTags.checkFact")(function* checkFact(
  subjectId: string,
  check: FactCheck
) {
  const db = yield* Database;
  const checkedAt = isoOf(yield* Clock.currentTimeMillis);

  yield* db.transaction((tx) =>
    Effect.gen(function* storeCheck() {
      const names = yield* loadNames(tx);
      const subject = names.tag(subjectId);

      if (!subject || !["artist", "series"].includes(subject.facet)) {
        return yield* new LibraryError({
          message: "Artist or series not found.",
          statusCode: 404,
        });
      }

      const { facts } = yield* loadFacts(tx, names);

      const settle = Effect.fn("AutoTags.settleFact")(function* settleFact(
        name: string,
        wrong: boolean,
        reach?: GivenTag["reach"]
      ) {
        const { relation } = check;
        const value = yield* valueOf(tx, names, subject, { ...check, name });

        const same = facts.filter(
          (row) =>
            row.subject.id === subject.id &&
            row.relation === relation &&
            (row.value === value ||
              (relation === "plays" && row.tag?.id === value))
        );

        if (relation === "spelled") {
          yield* moveSpelling(tx, names, { id: value, name, subject }, !wrong);
        }

        yield* tx
          .delete(autoTagFacts)
          .where(
            and(
              oneOf(autoTagFacts.subjectId, names.idsOf(subject.id)),
              eq(autoTagFacts.relation, relation),
              oneOf(autoTagFacts.value, [
                value,
                ...same.map((row) => row.value),
              ])
            )
          );

        const [had] = same;

        yield* tx.insert(autoTagFacts).values({
          checkedAt,
          known: "host",
          learnedFrom: LEARNED_FROM[reach ?? (had ? reachOf(had) : "all")],
          rank: had?.rank ?? 0,
          relation,
          sources: had?.sources ?? "[]",
          subjectId: subject.id,
          value,
          wrong,
        });
      });

      yield* settle(check.name, check.verdict === "wrong", check.reach);

      if (check.verdict === "wrong" && check.instead !== undefined) {
        yield* settle(check.instead, false, check.reach ?? "all");
      }

      const checkedNames = yield* loadNames(tx);
      yield* weighTags(tx, checkedNames, yield* loadFacts(tx, checkedNames));

      // A clean title shows the names of its performers and series.
      yield* storeCleanTitles(tx);
    })
  );
});
