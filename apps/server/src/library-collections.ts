import type { Collection, CollectionInput, SavedSet } from "@orbis/contracts";
import { and, asc, eq, ne, sql } from "drizzle-orm";
import { DateTime, Effect } from "effect";

import { collections, sets } from "./db/schema.js";
import type { DatabaseClient } from "./db/service.js";
import { asLibraryError, LibraryError } from "./errors.js";
import type { ListeningRange, RankingOptions } from "./heavy-rotation.js";

const execute = asLibraryError("Could not complete the library request.");

const collectionNotFound = () =>
  new LibraryError({ message: "Collection not found.", statusCode: 404 });

/** The most Collections one Person keeps, so the list reads in one page. */
const COLLECTION_LIMIT = 200;

const collectionNameTaken = () =>
  new LibraryError({
    message: "A collection with this name already exists.",
    statusCode: 409,
  });

const toCollection = (row: typeof collections.$inferSelect): Collection => ({
  createdAt: row.createdAt,
  creator: row.creator,
  creatorId: row.creatorId,
  id: row.id,
  minimumMinutes: row.minimumMinutes,
  name: row.name,
  range: row.range,
  source: row.source,
  tag: row.tag,
  updatedAt: row.updatedAt,
});

interface CollectionsDeps {
  readonly db: DatabaseClient;
  readonly personId: string;
  /** The Library's ranking, which a Collection narrows with its filter and minimums. */
  readonly rankedSets: (
    range: ListeningRange,
    filter?: Pick<Collection, "creatorId" | "source" | "tag">,
    ranking?: RankingOptions
  ) => Effect.Effect<SavedSet[], LibraryError>;
}

/** One Person's Collections: the part of the Library service that keeps saved filters. */
export const makeCollections = ({
  db,
  personId,
  rankedSets,
}: CollectionsDeps) => {
  const ownCollection = Effect.fn("Library.ownCollection")(
    function* ownCollectionEffect(id: string) {
      const [row] = yield* db
        .select()
        .from(collections)
        .where(and(eq(collections.id, id), eq(collections.personId, personId)))
        .limit(1);

      if (!row) {
        return yield* collectionNotFound();
      }

      return row;
    }
  );

  /** The columns a Collection's filter is stored as, checked and settled. */
  const collectionValues = Effect.fn("Library.collectionValues")(
    function* collectionValuesEffect(input: CollectionInput) {
      const name = input.name.trim();

      if (name === "") {
        return yield* Effect.fail(
          new LibraryError({
            message: "Enter a collection name.",
            statusCode: 400,
          })
        );
      }

      const tag = input.tag?.trim().toLowerCase() ?? "";
      const creatorId = input.creatorId?.trim() ?? "";
      let creator: string | null = null;

      if (creatorId !== "") {
        // The name is kept for display; the filter matches the id, which a rename keeps.
        const [named] = yield* db
          .select({ creator: sets.creator })
          .from(sets)
          .where(
            and(eq(sets.creatorId, creatorId), sql`${sets.creator} IS NOT NULL`)
          )
          .limit(1);

        if (!named) {
          return yield* Effect.fail(
            new LibraryError({
              message: "No Set is by that creator.",
              statusCode: 400,
            })
          );
        }

        ({ creator } = named);
      }

      return {
        creator,
        creatorId: creatorId === "" ? null : creatorId,
        minimumMinutes: input.minimumMinutes,
        name,
        range: input.range,
        source: input.source,
        tag: tag === "" ? null : tag,
      };
    }
  );

  const collectionsList = Effect.suspend(() =>
    execute(
      db
        .select()
        .from(collections)
        .where(eq(collections.personId, personId))
        .orderBy(asc(sql`${collections.name} COLLATE NOCASE`))
        .limit(COLLECTION_LIMIT)
    )
  ).pipe(
    Effect.map((rows) => rows.map(toCollection)),
    Effect.withSpan("Library.collections")
  );

  const createCollection = Effect.fn("Library.createCollection")(
    (input: CollectionInput) =>
      execute(
        Effect.gen(function* createCollectionEffect() {
          const values = yield* collectionValues(input);

          const [held] = yield* db
            .select({ total: sql<number>`count(*)` })
            .from(collections)
            .where(eq(collections.personId, personId));

          if ((held?.total ?? 0) >= COLLECTION_LIMIT) {
            return yield* new LibraryError({
              message: `You have ${COLLECTION_LIMIT} collections. Delete one before you make another.`,
              statusCode: 409,
            });
          }

          const now = DateTime.formatIso(yield* DateTime.now);

          const [row] = yield* db
            .insert(collections)
            .values({
              ...values,
              createdAt: now,
              id: crypto.randomUUID(),
              personId,
              updatedAt: now,
            })
            .onConflictDoNothing()
            .returning();

          if (!row) {
            return yield* Effect.fail(collectionNameTaken());
          }

          return toCollection(row);
        })
      )
  );

  const updateCollection = Effect.fn("Library.updateCollection")(
    (id: string, input: CollectionInput) =>
      execute(
        Effect.gen(function* updateCollectionEffect() {
          yield* ownCollection(id);
          const values = yield* collectionValues(input);

          const [taken] = yield* db
            .select({ id: collections.id })
            .from(collections)
            .where(
              and(
                eq(collections.personId, personId),
                sql`${collections.name} = ${values.name} COLLATE NOCASE`,
                ne(collections.id, id)
              )
            )
            .limit(1);

          if (taken) {
            return yield* Effect.fail(collectionNameTaken());
          }

          const [row] = yield* db
            .update(collections)
            .set({
              ...values,
              updatedAt: DateTime.formatIso(yield* DateTime.now),
            })
            .where(
              and(eq(collections.id, id), eq(collections.personId, personId))
            )
            .returning();

          if (!row) {
            return yield* Effect.fail(collectionNotFound());
          }

          return toCollection(row);
        })
      )
  );

  const removeCollection = Effect.fn("Library.removeCollection")((id: string) =>
    execute(
      Effect.gen(function* removeCollectionEffect() {
        const [row] = yield* db
          .delete(collections)
          .where(
            and(eq(collections.id, id), eq(collections.personId, personId))
          )
          .returning();

        if (!row) {
          return yield* Effect.fail(collectionNotFound());
        }

        return toCollection(row);
      })
    )
  );

  /** A Collection's Sets, most heard first. One Set is enough: a filter can be narrow. */
  const collectionSets = Effect.fn("Library.collectionSets")((id: string) =>
    execute(
      Effect.gen(function* collectionSetsEffect() {
        const collection = toCollection(yield* ownCollection(id));

        return yield* rankedSets(collection.range, collection, {
          minimumSeconds: collection.minimumMinutes * 60,
          minimumSets: 1,
        });
      })
    )
  );

  return {
    collectionSets,
    collections: collectionsList,
    createCollection,
    removeCollection,
    updateCollection,
  };
};
