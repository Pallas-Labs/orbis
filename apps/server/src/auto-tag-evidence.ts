import type { AutoTag } from "@orbis/contracts";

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
  /** Enough other Sets carry the tag on evidence of their own (`anchored`). */
  knownTag: 1,
  /** The Sets most like this one do. */
  similarSets: 1,
  /** The measured tempo is far from the sound's usual one, at half and double time too. */
  tempoClash: -1,
  title: 2,
  tracklist: 1,
  /** The run read the Set, knew its artist, and left the tag out. */
  unheard: -2,
} as const;

/** How many other Sets have to carry a tag before that says something about this one. */
export const KNOWN_TAG_SETS = 2;

/** The Sets most like one that are asked. Two of them have to carry the tag. */
const SIMILAR_SETS = 5;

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
): "title" | "channel" | "tracklist" | "artist" | "proposed" => {
  if (holdsName(text.title, names)) {
    return "title";
  }

  if (holdsName(text.channel, names)) {
    return "channel";
  }

  if (facet !== "artist" && holdsName(text.tracklist, names)) {
    return "tracklist";
  }

  return known ? "artist" : "proposed";
};

export interface Candidate {
  /**
   * The tag stands on this Set without a model: its text names it, a checked fact about its artist
   * gives it, or the Host accepted it. Only such a tag is evidence for another Set, or a guess made
   * on a few Sets would confirm itself.
   */
  readonly anchored: boolean;
  /** Two or more sources say the Set's performer plays it. A series never counts: it books many. */
  readonly confident: boolean;
  readonly facet: AutoTag["facet"];
  readonly id: string;
  readonly origin: AutoTag["origin"];
  /** It could be a city or a country, a fact about an artist or an event that similar Sets do not share. */
  readonly place: boolean;
  /** The run named it, and did not only inherit it from an artist or a series. */
  readonly proposed: boolean;
  /** The sound's usual tempo, when research gave one. */
  readonly tempo: readonly [number, number] | null;
  /** Only a fact about the Set's artist gives it, and the run that read the Set did not name it. */
  readonly unheard: boolean;
  /** A series nobody has confirmed and only the channel names: perhaps just who uploaded the Set. */
  readonly uploader: boolean;
}

export interface WeighedSet {
  readonly bpm: number | null;
  readonly id: string;
  readonly tags: readonly Candidate[];
}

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

const textSign = ({ origin, uploader }: Candidate): number => {
  if (uploader) {
    return 0;
  }

  if (origin === "title" || origin === "channel") {
    return SIGNS.title;
  }

  return origin === "tracklist" ? SIGNS.tracklist : 0;
};

/** Sums of the same parts in another order can differ in their last digits. */
const SCORE_STEPS = 1_000_000;

const holdersOf = (
  library: readonly WeighedSet[],
  isHeld: (tag: Candidate) => boolean
) => {
  const holders = new Map<string, Set<WeighedSet>>();

  for (const set of library) {
    for (const tag of set.tags) {
      if (isHeld(tag)) {
        holders.set(tag.id, (holders.get(tag.id) ?? new Set()).add(set));
      }
    }
  }

  return (id: string): ReadonlySet<WeighedSet> => holders.get(id) ?? new Set();
};

/**
 * Scores a Set's tags against the rest of the library. `APPLY_SCORE` applies one. The answer depends
 * on what each Set's tags stand on and never on which of them are applied, so the order the Sets were
 * stored in cannot change it.
 *
 * Two Sets are alike by the tags they share. A shared tag counts by its rarity: next to nothing when
 * every Set has it, the most when two do. The likeness runs from 0 to 1, and leaves out the tag that
 * is scored. Every decision scores every Set, so what two Sets share is added up once for all tags.
 */
export const makeWeigher = (library: readonly WeighedSet[]) => {
  const holders = holdersOf(library, () => true);
  const carriers = holdersOf(library, ({ anchored }) => anchored);

  const rarity = new Map(
    library
      .flatMap(({ tags }) => tags)
      .map(({ id }) => [
        id,
        Math.log((library.length + 1) / holders(id).size) ** 2,
      ])
  );

  const rarityOf = (id: string) => rarity.get(id) ?? 0;

  const totals = new Map(
    library.map((set) => [
      set,
      set.tags.reduce((sum, { id }) => sum + rarityOf(id), 0),
    ])
  );

  const totalOf = (set: WeighedSet) => totals.get(set) ?? 0;

  /** How much each other Set shares with this one, all of its tags counted. */
  const sharedWith = (set: WeighedSet) => {
    const shared = new Map<WeighedSet, number>();

    for (const { id } of set.tags) {
      for (const other of holders(id)) {
        if (other !== set) {
          shared.set(other, (shared.get(other) ?? 0) + rarityOf(id));
        }
      }
    }

    return shared;
  };

  return (set: WeighedSet) => {
    let shared: ReturnType<typeof sharedWith> | undefined;

    /** Whether enough carriers are among the Sets most like this one, or as near as the last of them. */
    const isAgreed = (id: string) => {
      shared ??= sharedWith(set);
      const sums = shared;
      const holding = holders(id);
      const own = rarityOf(id);

      const likeness = (other: WeighedSet) => {
        const less = holding.has(other) ? own : 0;
        const sum = (sums.get(other) ?? 0) - less;

        return sum <= 0
          ? 0
          : Math.round(
              (sum /
                Math.sqrt((totalOf(set) - own) * (totalOf(other) - less))) *
                SCORE_STEPS
            );
      };

      let nearest = 0;
      let second = 0;

      for (const other of carriers(id)) {
        const score = other === set ? 0 : likeness(other);
        second = Math.max(second, Math.min(nearest, score));
        nearest = Math.max(nearest, score);
      }

      if (second === 0) {
        return false;
      }

      let nearer = 0;

      for (const other of sums.keys()) {
        nearer += likeness(other) > second ? 1 : 0;

        // Enough Sets are nearer than the second carrier, so it is not among the most like this one.
        if (nearer >= SIMILAR_SETS) {
          return false;
        }
      }

      return true;
    };

    return (tag: Candidate): number => {
      const others =
        carriers(tag.id).size - (carriers(tag.id).has(set) ? 1 : 0);

      const isKnown = !tag.place && others >= KNOWN_TAG_SETS;

      const score =
        textSign(tag) +
        artistSign(tag) +
        (tag.unheard ? SIGNS.unheard : 0) +
        (isKnown ? SIGNS.knownTag : 0) +
        tempoSign(set.bpm, tag.tempo);

      return isKnown && score < APPLY_SCORE && isAgreed(tag.id)
        ? score + SIGNS.similarSets
        : score;
    };
  };
};
