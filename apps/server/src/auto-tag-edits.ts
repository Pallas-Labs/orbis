import type { AutoTagDetail } from "@orbis/contracts";
import type {
  DecideAutoTagsPayload,
  DefineAutoTagPayload,
} from "@orbis/contracts/http-api";
import { and, eq, sql } from "drizzle-orm";
import { Effect } from "effect";

import { decodeSources, factOf, loadFacts } from "./auto-tag-facts.js";
import {
  findOrAddTag,
  forgetNames,
  loadNames,
  oneOf,
} from "./auto-tag-names.js";
import type { Names, Tag } from "./auto-tag-names.js";
import {
  acceptTags,
  cleanName,
  isBroad,
  keyOf,
  nameId,
  PERSONAL_PREFIX,
} from "./auto-tag-rules.js";
import { weighTags } from "./auto-tag-weigh.js";
import { readOwnPlaylists } from "./auto-tags.js";
import {
  autoTagNames,
  personAutoTags,
  setAutoTagDecisions,
  setAutoTags,
} from "./db/schema.js";
import { Database } from "./db/service.js";
import { LibraryError } from "./errors.js";
import { storeCleanTitles } from "./title-store.js";

const tagNotFound = () =>
  new LibraryError({ message: "Tag not found.", statusCode: 404 });

const refused = (message: string) =>
  new LibraryError({ message, statusCode: 400 });

/** The refusal of a name that `acceptTags` keeps out of the vocabulary. */
const nameRefused = () => refused("Name a tag this facet can have.");

type Decision = (typeof DecideAutoTagsPayload.Type)["decisions"][number];

/**
 * Decides on a tag the Person's own Playlists gave, by a run or by a Playlist's name. False when the
 * tag is not theirs to decide.
 */
const decidePersonal = Effect.fn("AutoTags.decidePersonal")(
  function* decidePersonal(
    tx: typeof Database.Service,
    names: Names,
    input: {
      readonly id: string;
      readonly personId: string;
      readonly setId: string;
      readonly state: Decision["state"];
    }
  ) {
    const own = and(
      eq(personAutoTags.personId, input.personId),
      eq(personAutoTags.setId, input.setId)
    );

    // bounded-read: one Person's own tags on one Set.
    const rows = yield* tx
      .select({ key: personAutoTags.key })
      .from(personAutoTags)
      .where(own);

    const row = rows.find(
      ({ key }) =>
        (names.tag(key)?.id ?? `${PERSONAL_PREFIX}${key}`) === input.id
    );

    const playlistTag = (yield* readOwnPlaylists(input.personId, [
      input.setId,
    ]).pipe(Effect.provideService(Database, tx))).find(
      ({ tag }) => tag?.id === input.id
    )?.tag;

    if (row && playlistTag && input.state === "undecided") {
      // The Playlist speaks again, and a row left here would outlast it.
      yield* tx
        .delete(personAutoTags)
        .where(and(own, eq(personAutoTags.key, row.key)));
    } else if (row) {
      yield* tx
        .update(personAutoTags)
        .set({ state: input.state === "undecided" ? "applied" : input.state })
        .where(and(own, eq(personAutoTags.key, row.key)));
    } else if (playlistTag && input.state !== "undecided") {
      yield* tx.insert(personAutoTags).values({
        facet: playlistTag.facet,
        key: playlistTag.id,
        name: playlistTag.name,
        personId: input.personId,
        rank: 0,
        setId: input.setId,
        state: input.state,
      });
    }

    return row !== undefined || playlistTag !== undefined;
  }
);

/**
 * Records decisions on a Set's tags. A tag that only the caller's Playlists gave is theirs to
 * decide. Every other tag is shared, so the Host alone decides on it.
 */
export const decideTags = Effect.fn("AutoTags.decide")(function* decideTags(
  caller: { readonly isHost: boolean; readonly personId: string },
  setId: string,
  decisions: readonly Decision[]
) {
  const db = yield* Database;

  yield* db.transaction((tx) =>
    Effect.gen(function* decide() {
      const names = yield* loadNames(tx);

      // bounded-read: the shared tags of one Set.
      const found = yield* tx
        .select()
        .from(setAutoTags)
        .where(eq(setAutoTags.setId, setId));

      for (const decision of decisions) {
        const { state } = decision;

        if ("id" in decision) {
          const id = names.tag(keyOf(decision.id))?.id ?? decision.id;

          const isShared = found.some(
            (row) => names.tag(row.nameId)?.id === id
          );

          if (
            !(caller.isHost && isShared) &&
            (yield* decidePersonal(tx, names, {
              id,
              personId: caller.personId,
              setId,
              state,
            }))
          ) {
            continue;
          }
        }

        if (!caller.isHost) {
          return yield* new LibraryError({
            message: "Only the Host can do this.",
            statusCode: 403,
          });
        }

        let tag: Tag | undefined;

        if ("id" in decision) {
          tag = names.tag(decision.id);
        } else {
          const [named] = acceptTags([decision]);

          if (!named) {
            return yield* nameRefused();
          }

          ({ tag } = yield* findOrAddTag(tx, names, named));
        }

        if (!tag) {
          return yield* tagNotFound();
        }

        const { id } = tag;

        const spellings = names.idsOf(id);

        yield* tx
          .delete(setAutoTagDecisions)
          .where(
            and(
              eq(setAutoTagDecisions.setId, setId),
              oneOf(setAutoTagDecisions.nameId, spellings)
            )
          );

        if (state !== "undecided") {
          yield* tx.insert(setAutoTagDecisions).values({
            nameId: id,
            origin:
              found.find((row) => names.tag(row.nameId)?.id === id)?.origin ??
              "correction",
            setId,
            state,
          });
        }
      }

      if (caller.isHost) {
        yield* weighTags(tx, names, yield* loadFacts(tx, names));
      }
    })
  );
});

export const readTag = Effect.fn("AutoTags.readTag")(function* readTag(
  id: string
) {
  const db = yield* Database;
  const names = yield* loadNames(db);
  const tag = names.tag(id);

  if (!tag) {
    return yield* tagNotFound();
  }

  const { facts } = yield* loadFacts(db, names);

  return {
    ...tag,
    aliases: names.spellings(tag.id).slice(1),
    facts: facts.flatMap((row) =>
      row.subject.id === tag.id ? [factOf(names, row)] : []
    ),
    sources: decodeSources(names.byId.get(tag.id)?.sources ?? "[]"),
  } satisfies AutoTagDetail;
});

/**
 * Renames a tag, moves its facet, and joins or splits its aliases. Every Set, artist and decision
 * points at a name rather than at the tag, so moving the pointers fixes them all at once.
 */
export const defineTag = Effect.fn("AutoTags.define")(function* defineTag(
  id: string,
  input: typeof DefineAutoTagPayload.Type
) {
  const db = yield* Database;

  yield* db.transaction((tx) =>
    Effect.gen(function* define() {
      const names = yield* loadNames(tx);
      const tag = names.tag(id);

      if (!tag) {
        return yield* tagNotFound();
      }

      if (
        tag.facet !== input.facet &&
        [tag.facet, input.facet].some(
          (facet) => facet === "artist" || facet === "kind"
        )
      ) {
        return yield* refused("An artist or a kind cannot change its facet.");
      }

      if (tag.facet === "kind") {
        return yield* refused("The kinds are a fixed list.");
      }

      if (isBroad(input.facet, input.name)) {
        return yield* nameRefused();
      }

      const wanted = new Map<string, string>();

      for (const raw of [...input.aliases, tag.name, input.name]) {
        const name = cleanName(raw);

        if (name === null) {
          return yield* refused("A tag's name needs a letter or a number.");
        }

        wanted.set(nameId(input.facet, name), name);
      }

      const newId = nameId(input.facet, cleanName(input.name) ?? input.name);

      // An alias brings the names it already had. This tag's own names stay only when listed.
      const joining = new Set(
        [...wanted.keys()].flatMap((name) => {
          const joined = names.tag(name)?.id;

          return joined === undefined || joined === tag.id
            ? []
            : names.idsOf(joined);
        })
      );

      const members = new Set([newId, ...wanted.keys(), ...joining]);

      // Each row the tag loses becomes a tag of its own before the rest move, unless it is too broad.
      yield* tx
        .update(autoTagNames)
        .set({ canonicalId: sql`${autoTagNames.id}` })
        .where(eq(autoTagNames.canonicalId, tag.id));

      // The tag's own row comes first: the others point at it.
      for (const name of members) {
        const spelling =
          (name === newId ? wanted.get(name) : names.byId.get(name)?.name) ??
          wanted.get(name) ??
          name;

        const row = {
          canonicalId: newId,
          facet: input.facet,
          name: spelling,
        };

        yield* tx
          .insert(autoTagNames)
          .values({ ...row, id: name })
          .onConflictDoUpdate({ set: row, target: autoTagNames.id });
      }

      yield* forgetNames(
        tx,
        names
          .idsOf(tag.id)
          .filter((name) => !members.has(name) && isBroad(tag.facet, name))
      );

      const renamed = yield* loadNames(tx);
      yield* weighTags(tx, renamed, yield* loadFacts(tx, renamed));

      // A clean title shows the names of its performers and series.
      yield* storeCleanTitles(tx);
    })
  );

  return yield* readTag(
    nameId(input.facet, cleanName(input.name) ?? input.name)
  );
});
