import type { AutoTag, AutoTagCount } from "@orbis/contracts";
import {
  AUTO_TAG_FACETS,
  MAX_AUTO_TAG_LENGTH,
  SET_KINDS,
} from "@orbis/contracts/http-api";
import { Array as Arr, Order } from "effect";

type Facet = AutoTag["facet"];

export type NamedFacet = Exclude<Facet, "tempo">;

/** The most tags of one facet that one answer keeps. */
const MAX_TAGS_PER_FACET = 12;

/** The words of a text, without case, accents, ligatures, styled letters or punctuation. */
export const wordsOf = (text: string): string[] =>
  text
    .normalize("NFKD")
    .replaceAll(/[\u0300-\u036F]/gu, "")
    .normalize("NFC")
    .toLowerCase()
    .replaceAll("æ", "ae")
    .replaceAll("œ", "oe")
    .split(/[^\p{L}\p{M}\p{N}]+/u)
    .filter((word) => word !== "");

/**
 * What two spellings of one name share: "Hard Groove", "hard-groove" and "hardgroove" are one key,
 * and so are "drum & bass" and "drum and bass". Words that differ need an alias.
 */
export const nameKey = (name: string): string =>
  wordsOf(name.replaceAll("&", " and ")).join("");

/** The name as a list shows it: one line, no control characters. Null when nothing is left. */
export const cleanName = (raw: string): string | null => {
  const name = raw
    .normalize("NFC")
    .replaceAll(/\s+/gu, " ")
    .replaceAll(/\p{C}/gu, "")
    .trim();

  return name.length > MAX_AUTO_TAG_LENGTH || nameKey(name) === ""
    ? null
    : name;
};

/**
 * A name's id. Series, sound, vibe and scene share one space, so a name has one home facet however
 * a run files it. Artists have their own, because an act can be called Jungle; so do the kinds.
 */
export const nameId = (facet: NamedFacet, name: string): string =>
  facet === "artist" || facet === "kind"
    ? `${facet}:${nameKey(name)}`
    : nameKey(name);

/** Whether a text names a tag: one of its names, as whole words. */
export const holdsName = (
  text: string | null,
  names: readonly string[]
): boolean => {
  const words = spokenWordsOf(text ?? "");
  const keys = new Set(names.map(nameKey));
  const longest = Math.max(0, ...[...keys].map((key) => key.length));

  return words.some((_, start) => {
    let run = "";

    for (const word of words.slice(start)) {
      run += word;

      if (keys.has(run)) {
        return true;
      }

      if (run.length >= longest) {
        return false;
      }
    }

    return false;
  });
};

/** The words of a name, with "&" as the word it stands for. */
const spokenWordsOf = (name: string): string[] =>
  wordsOf(name.replaceAll("&", " and "));

/**
 * Whether a tag's name holds the words searched for from the start of one of its own: "house" finds
 * "Deep house" and not "Warehouse".
 */
export const answersSearch = (name: string, search: string): boolean => {
  const wanted = spokenWordsOf(search).join(" ");
  const words = spokenWordsOf(name);

  return (
    wanted !== "" &&
    words.some((_, start) => words.slice(start).join(" ").startsWith(wanted))
  );
};

/** Marks a tag that only its Person sees, because no shared tag has its name. */
export const PERSONAL_PREFIX = "mine:";

/** The id a shared tag of the same name has. */
export const keyOf = (id: string): string =>
  id.startsWith(PERSONAL_PREFIX) ? id.slice(PERSONAL_PREFIX.length) : id;

export const TEMPO_PREFIX = "tempo:";

/**
 * A name made only of words that fit nearly every Set, in any spelling: "mix", "DJ-set", "Full live
 * set", "electronic music". Such a tag sorts nothing.
 */
const BROAD_NAME =
  /^(?:dance|dj|electronic|full|live|mix(?:es|tape)?|music|sets?)+$/u;

/** An act can be called anything, so an artist's name is never too broad. */
export const isBroad = (facet: NamedFacet, name: string): boolean =>
  facet !== "artist" && BROAD_NAME.test(nameKey(name));

const kindByKey = new Map<string, string>(
  SET_KINDS.map((kind) => [nameKey(kind), kind])
);

interface Named {
  readonly facet: NamedFacet;
  readonly name: string;
}

/**
 * The tags of an answer worth storing: clean names, each once, none too broad to sort by, a kind only
 * from the fixed list, and a bounded number in each facet. The order stays.
 */
export const acceptTags = <Tag extends Named>(tags: readonly Tag[]): Tag[] => {
  const seen = new Set<string>();
  const counts = new Map<Facet, number>();

  return tags.flatMap((tag) => {
    const clean = cleanName(tag.name);

    const name =
      clean !== null && tag.facet === "kind"
        ? (kindByKey.get(nameKey(clean)) ?? null)
        : clean;

    if (name === null || isBroad(tag.facet, name)) {
      return [];
    }

    const id = nameId(tag.facet, name);
    const count = counts.get(tag.facet) ?? 0;
    const most = tag.facet === "kind" ? 1 : MAX_TAGS_PER_FACET;

    if (seen.has(id) || count >= most) {
      return [];
    }

    seen.add(id);
    counts.set(tag.facet, count + 1);

    return [{ ...tag, name }];
  });
};

/** The tempo bands, each from its first whole BPM up to the next band. */
const TEMPO_BANDS = [
  { from: 0, name: "Under 100 BPM" },
  { from: 100, name: "100–119 BPM" },
  { from: 120, name: "120–129 BPM" },
  { from: 130, name: "130–139 BPM" },
  { from: 140, name: "140–149 BPM" },
  { from: 150, name: "150 BPM and up" },
] as const;

/** The tag of a measured tempo, so a tempo filters and counts as every other tag does. */
export const tempoTag = (bpm: number): AutoTag => {
  const [band = TEMPO_BANDS[0]] = TEMPO_BANDS.filter(
    ({ from }) => Math.round(bpm) >= from
  ).slice(-1);

  return {
    facet: "tempo",
    id: `${TEMPO_PREFIX}${band.from}`,
    name: band.name,
    origin: "audio",
    state: "applied",
  };
};

const byFacet = Order.mapInput(
  Order.Number,
  ({ facet }: { readonly facet: Facet }) => AUTO_TAG_FACETS.indexOf(facet)
);

const byRank = Order.combineAll<AutoTag & { readonly rank: number }>([
  byFacet,
  Order.mapInput(Order.Number, ({ rank }) => rank),
  Order.mapInput(Order.String, ({ id }) => id),
]);

const byUse = Order.combineAll<Omit<AutoTagCount, "aliases">>([
  byFacet,
  Order.mapInput(Order.flip(Order.Number), ({ setCount }) => setCount),
  Order.mapInput(Order.String, ({ name }) => name),
]);

/** Tags in facet order, the lowest rank first in each. */
export const orderAutoTags = <Tag extends AutoTag & { readonly rank: number }>(
  tags: readonly Tag[]
): AutoTag[] =>
  Arr.sort(tags, byRank).map(({ facet, id, name, origin, state }) => ({
    facet,
    id,
    name,
    origin,
    state,
  }));

/** How many suggestions a Set's page asks about. */
const LEAD_LIMIT = 3;

/** A Set's facets, the one that tells most of how it feels first. */
const LEAD_FACETS = [
  "vibe",
  "sound",
  "scene",
  "artist",
  "series",
  "kind",
] as const satisfies readonly Facet[];

/**
 * The suggestions a Set's page asks about, out of the ordered ones: the best of each facet in turn,
 * then the next best, because the rank counts only within a facet.
 */
export const leadSuggestions = (suggested: readonly AutoTag[]): AutoTag[] => {
  const ranked = LEAD_FACETS.map((facet) =>
    suggested.filter((tag) => tag.facet === facet)
  );

  return Arr.range(0, LEAD_LIMIT - 1)
    .flatMap((rank) => ranked.flatMap((tags) => tags.slice(rank, rank + 1)))
    .slice(0, LEAD_LIMIT);
};

export interface AutoTagSelection {
  readonly maxBpm?: number | undefined;
  readonly minBpm?: number | undefined;
  /** The chosen tags. An id that names no tag stands in a facet of its own, so it matches nothing. */
  readonly tags: readonly { readonly facet: string; readonly id: string }[];
}

interface TaggedSet {
  readonly autoTags?: readonly AutoTag[];
  readonly bpm?: number;
}

const inRange = (
  { bpm }: TaggedSet,
  { maxBpm, minBpm }: AutoTagSelection
): boolean =>
  (minBpm === undefined && maxBpm === undefined) ||
  (bpm !== undefined &&
    bpm >= (minBpm ?? Number.NEGATIVE_INFINITY) &&
    bpm <= (maxBpm ?? Number.POSITIVE_INFINITY));

const chosenByFacet = (
  tags: AutoTagSelection["tags"]
): Map<string, Set<string>> => {
  const chosen = new Map<string, Set<string>>();

  for (const { facet, id } of tags) {
    chosen.set(facet, (chosen.get(facet) ?? new Set()).add(id));
  }

  return chosen;
};

const matches = (
  set: TaggedSet,
  chosen: ReadonlyMap<string, ReadonlySet<string>>,
  except?: Facet
): boolean =>
  [...chosen].every(
    ([facet, ids]) =>
      facet === except || (set.autoTags ?? []).some((tag) => ids.has(tag.id))
  );

/** The Sets that carry a chosen tag in every facet chosen from, and whose tempo is in range. */
export const filterByAutoTags = <Item extends TaggedSet>(
  sets: readonly Item[],
  selection: AutoTagSelection
): Item[] => {
  const chosen = chosenByFacet(selection.tags);

  return sets.filter((set) => inRange(set, selection) && matches(set, chosen));
};

/**
 * Every tag of `library` with its counts, the most used first in each facet. `listed` holds the Sets
 * the request's other filters leave. A facet's own choices do not narrow its `matchCount`, because
 * choosing a second tag there widens the answer.
 */
export const countAutoTags = (
  library: readonly TaggedSet[],
  listed: readonly TaggedSet[],
  selection: AutoTagSelection
) => {
  const chosen = chosenByFacet(selection.tags);
  const inTempo = listed.filter((set) => inRange(set, selection));
  const current = inTempo.filter((set) => matches(set, chosen));

  const tally = (sets: readonly TaggedSet[]) => {
    const counts = new Map<string, number>();

    for (const set of sets) {
      for (const { id } of set.autoTags ?? []) {
        counts.set(id, (counts.get(id) ?? 0) + 1);
      }
    }

    return counts;
  };

  const currentCounts = tally(current);
  const setCounts = tally(library);

  const matchCounts = new Map(
    AUTO_TAG_FACETS.map((facet) => [
      facet,
      tally(inTempo.filter((set) => matches(set, chosen, facet))),
    ])
  );

  const tags = new Map(
    library.flatMap(({ autoTags = [] }) => autoTags).map((tag) => [tag.id, tag])
  );

  const counted = [...tags.values()].map(({ facet, id, name }) => ({
    currentCount: currentCounts.get(id) ?? 0,
    facet,
    id,
    matchCount: matchCounts.get(facet)?.get(id) ?? 0,
    name,
    setCount: setCounts.get(id) ?? 0,
  }));

  return {
    autoTags: Arr.sort(counted, byUse),
    currentSetCount: current.length,
  };
};
