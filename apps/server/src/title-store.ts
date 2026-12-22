import { eq, isNotNull } from "drizzle-orm";
import { Effect, Schema } from "effect";

import { loadNames } from "./auto-tag-names.js";
import { sets } from "./db/schema.js";
import type { Database } from "./db/service.js";
import { composeTitles, TitleFactsSchema } from "./title-lines.js";
import type { TitleFacts } from "./title-lines.js";

const StoredFacts = Schema.fromJsonString(TitleFactsSchema);
const decodeFacts = Schema.decodeUnknownOption(StoredFacts);

const loadTitles = Effect.fn("Titles.load")(function* loadTitles(
  db: typeof Database.Service
) {
  // bounded-read: one short row for each Set of the Group, because titles must differ across them.
  const rows = yield* db
    .select({
      artist: sets.artistLine,
      facts: sets.titleFacts,
      id: sets.id,
      title: sets.cleanTitle,
    })
    .from(sets)
    .where(isNotNull(sets.titleFacts));

  return rows.flatMap((row) => {
    const facts = decodeFacts(row.facts);

    return facts._tag === "Some" ? [{ ...row, facts: facts.value }] : [];
  });
});

/** The clean title these facts would give a Set beside the others, with nothing stored. */
export const previewTitle = Effect.fn("Titles.preview")(function* previewTitle(
  db: typeof Database.Service,
  id: string,
  facts: TitleFacts
) {
  const others = (yield* loadTitles(db)).filter((row) => row.id !== id);
  const lines = composeTitles([...others, { facts, id }], yield* loadNames(db));

  return lines.get(id) ?? null;
});

/** Writes every clean title again from its facts, after one of them or a tag's name changed. */
export const storeCleanTitles = Effect.fn("Titles.store")(
  function* storeCleanTitles(tx: typeof Database.Service) {
    const rows = yield* loadTitles(tx);
    const lines = composeTitles(rows, yield* loadNames(tx));

    for (const { artist, id, title } of rows) {
      const line = lines.get(id) ?? null;

      if (
        artist !== (line?.artist ?? null) ||
        title !== (line?.title ?? null)
      ) {
        yield* tx
          .update(sets)
          .set({
            artistLine: line?.artist ?? null,
            cleanTitle: line?.title ?? null,
          })
          .where(eq(sets.id, id));
      }
    }
  }
);
