import { sql } from "drizzle-orm";
import { alias } from "drizzle-orm/sqlite-core";
import type { AnySQLiteColumn } from "drizzle-orm/sqlite-core";
import { Array as Arr, Effect, Order } from "effect";

import { nameId } from "./auto-tag-rules.js";
import type { NamedFacet } from "./auto-tag-rules.js";
import {
  autoTagFacts,
  autoTagNames,
  setAutoTagDecisions,
  setAutoTags,
} from "./db/schema.js";
import type { Database } from "./db/service.js";

/** The tag itself, joined to the name a row holds. */
export const canonical = alias(autoTagNames, "canonical");

/** Any number of ids in one bound value, since the Group binds at most 100 to a statement. */
export const oneOf = (column: AnySQLiteColumn, ids: readonly string[]) =>
  sql`${column} IN (SELECT value FROM json_each(${JSON.stringify(ids)}))`;

/** One tag of the Group: its own row in `auto_tag_names`. */
export interface Tag {
  readonly facet: NamedFacet;
  readonly id: string;
  readonly name: string;
}

type NameRow = typeof autoTagNames.$inferSelect;

const ownNameFirst = Order.combineAll<NameRow>([
  Order.mapInput(
    Order.flip(Order.Boolean),
    (row) => row.id === row.canonicalId
  ),
  Order.mapInput(Order.String, ({ name }) => name),
]);

/** Every name the Group has, by id and by tag. */
export const loadNames = Effect.fn("AutoTags.loadNames")(function* loadNames(
  db: typeof Database.Service
) {
  // bounded-read: the vocabulary, one row for each name a tag goes by.
  const rows = yield* db.select().from(autoTagNames);
  const byId = new Map<string, NameRow>(rows.map((row) => [row.id, row]));

  return {
    byId,
    /** The tag an id or one of its aliases names. */
    tag: (id: string): Tag | undefined => {
      const row = byId.get(byId.get(id)?.canonicalId ?? "");

      return row && { facet: row.facet, id: row.id, name: row.name };
    },
    /** The usual tempo of a tag, or null when no one knows it. */
    tempoOf: (id: string): readonly [number, number] | null => {
      const row = byId.get(id);

      return row && row.bpmFrom !== null && row.bpmTo !== null
        ? [row.bpmFrom, row.bpmTo]
        : null;
    },
    /** The ids of every name of one tag. */
    idsOf: (id: string): string[] =>
      [...byId.values()].flatMap((row) =>
        row.canonicalId === id ? [row.id] : []
      ),
    /** Every spelling of one tag, its own name first. */
    spellings: (id: string): string[] =>
      Arr.sort(
        [...byId.values()].filter((row) => row.canonicalId === id),
        ownNameFirst
      ).map(({ name }) => name),
  };
});

export type Names = Effect.Success<ReturnType<typeof loadNames>>;

/** Forgets names that can be no tag of their own, with everything that points at them. */
export const forgetNames = Effect.fn("AutoTags.forgetNames")(
  function* forgetNames(tx: typeof Database.Service, ids: readonly string[]) {
    yield* tx.delete(setAutoTags).where(oneOf(setAutoTags.nameId, ids));
    yield* tx
      .delete(setAutoTagDecisions)
      .where(oneOf(setAutoTagDecisions.nameId, ids));
    yield* tx.delete(autoTagFacts).where(oneOf(autoTagFacts.subjectId, ids));
    yield* tx.delete(autoTagNames).where(oneOf(autoTagNames.id, ids));
  }
);

/** Finds the tag a name belongs to, or adds the name as a tag of its own. */
export const findOrAddTag = Effect.fn("AutoTags.findOrAdd")(
  function* findOrAddTag(
    tx: typeof Database.Service,
    names: Names,
    { facet, name }: Pick<Tag, "facet" | "name">
  ) {
    // A channel that is a known artist and also names a series is one tag: the artist.
    const artist =
      facet === "series" ? names.tag(nameId("artist", name)) : undefined;

    const id = nameId(facet, name);
    const known = artist ?? names.tag(id);

    if (known) {
      return { added: false, tag: known };
    }

    const row = {
      bpmFrom: null,
      bpmTo: null,
      canonicalId: id,
      facet,
      id,
      name,
      place: facet === "scene",
      sources: "[]",
    };

    yield* tx.insert(autoTagNames).values(row);
    names.byId.set(id, row);

    return { added: true, tag: { facet, id, name } };
  }
);
