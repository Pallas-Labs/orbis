import type { AutoTag } from "@orbis/contracts";
import { Array as Arr, Order } from "effect";

import { holdsName } from "./auto-tag-rules.js";

/**
 * How much evidence applies a tag without asking. A name in the Set's own title or channel is enough
 * alone; anything else needs two signs that agree. A model's own confidence never counts.
 */
export const APPLY_SCORE = 2;

/** What each sign is worth. */
const SIGNS = {
  /** Two or more sources agree the Set's performer plays it. */
  confidentArtist: 1,
  /** The run proposed it as well, without being told. */
  confidentArtistAndRun: 2,
  /** Enough other Sets already carry the tag. */
  knownTag: 1,
  /** The Sets most like this one carry it. */
  similarSets: 1,
  /** The measured tempo is far from the sound's usual one, at half and double time too. */
  tempoClash: -1,
  title: 2,
  tracklist: 1,
} as const;

const KNOWN_TAG_SETS = 2;

const SIMILAR_SETS = 5;

const SIMILAR_SETS_AGREEING = 2;

const TEMPO_MARGIN_BPM = 4;

export interface SetText {
  readonly channel: string | null;
  readonly title: string | null;
  readonly tracklist: string;
}

/** Where the service itself finds a tag. The played artists of a Tracklist are not the Set's own. */
export const originOf = (
  facet: AutoTag["facet"],
  names: readonly string[],
  text: SetText,
  known: boolean
): "title" | "channel" | "tracklist" | "artist" | "web" => {
  if (holdsName(text.title, names)) {
    return "title";
  }

  if (holdsName(text.channel, names)) {
    return "channel";
  }

  if (facet !== "artist" && holdsName(text.tracklist, names)) {
    return "tracklist";
  }

  return known ? "artist" : "web";
};

export interface Candidate {
  /** Two or more sources say the Set's performer plays it. A series never counts: it books many. */
  readonly confident: boolean;
  readonly facet: AutoTag["facet"];
  readonly id: string;
  readonly origin: AutoTag["origin"];
  /** The run named it, and did not only inherit it from an artist or a series. */
  readonly proposed: boolean;
  /** The sound's usual tempo, when research gave one. */
  readonly tempo: readonly [number, number] | null;
}

export interface WeighedSet {
  readonly bpm: number | null;
  readonly id: string;
  readonly tags: readonly Candidate[];
}

interface Tagged {
  readonly tags: readonly { readonly id: string }[];
}

/**
 * Compares Sets of one library by their tags. A shared tag counts by its rarity: next to nothing when
 * every Set has it, the most when two do. The answer runs from 0 to 1, and `except` leaves one tag out.
 */
export const makeSimilarity = <Item extends Tagged>(
  library: readonly Item[]
) => {
  const counts = new Map<string, number>();

  for (const { tags } of library) {
    for (const { id } of tags) {
      counts.set(id, (counts.get(id) ?? 0) + 1);
    }
  }

  const weightOf = (id: string) =>
    Math.log((library.length + 1) / (counts.get(id) ?? library.length)) ** 2;

  const indexed = new Map<Tagged, { ids: Set<string>; weight: number }>();

  const indexOf = (item: Tagged) => {
    const known = indexed.get(item);

    if (known) {
      return known;
    }

    const ids = new Set(item.tags.map(({ id }) => id));

    const entry = {
      ids,
      weight: [...ids].reduce((sum, id) => sum + weightOf(id), 0),
    };

    indexed.set(item, entry);

    return entry;
  };

  return (a: Item, b: Item, except?: string): number => {
    const left = indexOf(a);
    const right = indexOf(b);
    let shared = 0;

    for (const id of left.ids) {
      if (id !== except && right.ids.has(id)) {
        shared += weightOf(id);
      }
    }

    const without = ({ ids, weight }: typeof left) =>
      except !== undefined && ids.has(except)
        ? weight - weightOf(except)
        : weight;

    return shared === 0
      ? 0
      : shared / Math.sqrt(without(left) * without(right));
  };
};

const tempoSign = (bpm: number | null, tempo: Candidate["tempo"]): number => {
  if (bpm === null || tempo === null) {
    return 0;
  }

  const [from, to] = tempo;

  return [bpm / 2, bpm, bpm * 2].some(
    (beat) => beat >= from - TEMPO_MARGIN_BPM && beat <= to + TEMPO_MARGIN_BPM
  )
    ? 0
    : SIGNS.tempoClash;
};

const artistSign = ({ confident, proposed }: Candidate): number => {
  if (!confident) {
    return 0;
  }

  return proposed ? SIGNS.confidentArtistAndRun : SIGNS.confidentArtist;
};

const textSign = (origin: AutoTag["origin"]): number => {
  if (origin === "title" || origin === "channel") {
    return SIGNS.title;
  }

  return origin === "tracklist" ? SIGNS.tracklist : 0;
};

const mostSimilar = Order.mapInput(
  Order.flip(Order.Number),
  ({ score }: { readonly score: number }) => score
);

/** Scores one tag of a Set against the rest of the library. `APPLY_SCORE` applies it. */
export const makeWeigher = (library: readonly WeighedSet[]) => {
  const similarity = makeSimilarity(library);

  return (set: WeighedSet, tag: Candidate): number => {
    const others = library.filter(({ id }) => id !== set.id);

    const carriers = new Set(
      others.filter(({ tags }) => tags.some(({ id }) => id === tag.id))
    );

    const similar = others.flatMap((other) => {
      const score = similarity(set, other, tag.id);

      return score > 0 ? [{ other, score }] : [];
    });

    const agreeing = Arr.sort(similar, mostSimilar)
      .slice(0, SIMILAR_SETS)
      .filter(({ other }) => carriers.has(other)).length;

    return (
      textSign(tag.origin) +
      artistSign(tag) +
      (carriers.size >= KNOWN_TAG_SETS ? SIGNS.knownTag : 0) +
      (agreeing >= SIMILAR_SETS_AGREEING ? SIGNS.similarSets : 0) +
      tempoSign(set.bpm, tag.tempo)
    );
  };
};
