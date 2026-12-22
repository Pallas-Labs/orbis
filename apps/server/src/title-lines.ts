import { Order, Schema, Array as Arr } from "effect";

import { holdsName, nameId, nameKey } from "./auto-tag-rules.js";

/** How titles write each kind of number, the way a clean title writes it first. */
const NUMBER_WORDS = {
  disc: ["Disc", "Disk", "CD"],
  episode: ["Episode", "Ep"],
  part: ["Part", "Pt"],
  side: ["Side"],
  volume: ["Vol.", "Volume", "V"],
} as const;

const NumberSchema = Schema.Struct({
  kind: Schema.NullOr(
    Schema.Literals(["volume", "part", "episode", "disc", "side"])
  ),
  value: Schema.String,
});

/** What a source's own title and channel say about a Set. A model finds these; code writes the title. */
export const TitleFactsSchema = Schema.Struct({
  event: Schema.NullOr(Schema.String),
  mixName: Schema.NullOr(Schema.String),
  month: Schema.NullOr(Schema.String),
  numbers: Schema.Array(NumberSchema),
  /** `connector` is the source's own word between this performer and the one before. */
  performers: Schema.Array(
    Schema.Struct({
      connector: Schema.NullOr(Schema.String),
      name: Schema.String,
    })
  ),
  series: Schema.NullOr(Schema.String),
  year: Schema.NullOr(Schema.String),
});

export type TitleFacts = typeof TitleFactsSchema.Type;

/** The two lines a Set shows. */
export interface CleanTitle {
  readonly artist: string;
  readonly title: string;
}

interface TitleSource {
  readonly creator: string | null;
  readonly title: string;
}

type SetNumber = TitleFacts["numbers"][number];

const spellingsOf = ({ kind, value }: SetNumber): string[] =>
  kind === null
    ? [value]
    : NUMBER_WORDS[kind].map((word) => `${word} ${value}`);

const plain = (text: string) => text.normalize("NFKC").toLowerCase();

const isJoinedAsSaid = (
  performers: TitleFacts["performers"],
  texts: readonly (string | null)[]
) =>
  performers.every(({ connector, name }, index) => {
    const before = performers[index - 1];

    return (
      connector === null ||
      before === undefined ||
      texts.some(
        (text) =>
          text !== null &&
          plain(text).includes(plain(connector).trim()) &&
          holdsName(text, [`${before.name} ${connector} ${name}`])
      )
    );
  });

/**
 * The facts of an answer, or null when one of them is not in the source's title or channel. Letter
 * case, spacing, accents and styled letters may differ; a word may not.
 */
export const acceptTitleFacts = (
  facts: TitleFacts,
  { creator, title }: TitleSource
): TitleFacts | null => {
  const isSaid = (...names: string[]) =>
    holdsName(title, names) || holdsName(creator, names);

  const names = [
    ...facts.performers.map(({ name }) => name),
    ...[facts.series, facts.event, facts.mixName, facts.month].flatMap(
      (name) => name ?? []
    ),
  ];

  return names.every((name) => isSaid(name)) &&
    facts.numbers.every((number) => isSaid(...spellingsOf(number))) &&
    (facts.year === null ||
      (/^(?:19|20)\d{2}$/u.test(facts.year) && isSaid(facts.year))) &&
    isJoinedAsSaid(facts.performers, [title, creator])
    ? facts
    : null;
};

/** Finds the tag a name belongs to: `loadNames` in the service. */
export interface KnownNames {
  readonly tag: (
    id: string
  ) => { readonly facet: string; readonly name: string } | undefined;
}

/** A name without styled letters or line breaks. */
const tidy = (name: string) =>
  name.normalize("NFKC").replaceAll(/\s+/gu, " ").trim();

/** Upper and lower case first, then the shortest: "Tokyo 4AM" before "TOKYO 4AM". */
const bestSpelling = Order.combineAll<string>([
  Order.mapInput(
    Order.Boolean,
    (name) => name === name.toUpperCase() || name === name.toLowerCase()
  ),
  Order.mapInput(Order.Number, (name) => name.length),
  Order.String,
]);

type Speller = (facet: "artist" | "series", name: string) => string;

/** The words that number a name: "2", "001", "v2" and "II". */
const numbersIn = (name: string) =>
  plain(name)
    .split(/[^\p{L}\p{N}]+/u)
    .filter((word) => /^(?:v?\d+|[ivx]{2,})$/u.test(word));

/**
 * The vocabulary joins the editions of a series, so its name can lack the number of this one:
 * "Arcadia Online 2" is a spelling of "Arcadia Online".
 */
const losesNumber = (name: string, tagName: string) =>
  numbersIn(name).some((word) => !numbersIn(tagName).includes(word));

/** One spelling for each name: the vocabulary's own, or the best one these titles use. */
const makeSpeller = (
  all: readonly TitleFacts[],
  known: KnownNames
): Speller => {
  const used = all
    .flatMap(({ event, mixName, performers, series }) => [
      ...performers.map(({ name }) => name),
      ...[series, event, mixName].flatMap((name) => name ?? []),
    ])
    .map(tidy);

  const best = new Map(
    Arr.sort(used, Order.flip(bestSpelling)).map((name) => [
      nameKey(name),
      name,
    ])
  );

  return (facet, name) => {
    const tag = known.tag(nameId(facet, name));

    return tag?.facet === facet &&
      !(facet === "series" && losesNumber(name, tag.name))
      ? tag.name
      : (best.get(nameKey(name)) ?? tidy(name));
  };
};

const connected = (connector: string | null) => {
  const word = plain(connector ?? "").trim();

  return word === "" || /^[,|/]$/u.test(word) ? ", " : ` ${word} `;
};

/** An event without the series an answer repeats at its start: "Boiler Room x AVA" is "AVA". */
const withoutSeries = (event: string, series: string | null) => {
  const words = event.split(/\s+/u);

  const length = words.findIndex(
    (_, index) =>
      series !== null &&
      nameKey(words.slice(0, index + 1).join(" ")) === nameKey(series)
  );

  return length === -1
    ? event
    : words
        .slice(length + 1)
        .join(" ")
        .replace(/^(?:x\s|[^\p{L}\p{N}]+)+/iu, "");
};

/** The two lines of a Set's facts, or null when they name no performer or nothing to call the Set. */
const linesOf = (
  facts: TitleFacts,
  spell: Speller,
  detailed: boolean
): CleanTitle | null => {
  // Two names can be one act: "Samba Boys" is a spelling of who is in it.
  const performers = facts.performers
    .map(({ connector, name }) => ({ connector, name: spell("artist", name) }))
    .filter(
      ({ name }, index, all) =>
        !all.slice(index + 1).some((other) => other.name === name)
    );

  const names = facts.performers.map(({ name }) => name);

  // A title that only repeats its performer says nothing.
  const named = (name: string | null) =>
    name === null ||
    name === "" ||
    names.some((performer) => nameKey(performer) === nameKey(name))
      ? []
      : [spell("series", name)];

  const numbered = (lead: string) =>
    facts.numbers.flatMap((number) =>
      (number.kind === "side" && !detailed) ||
      holdsName(lead, spellingsOf(number))
        ? []
        : spellingsOf(number).slice(0, 1)
    );

  // A number belongs to the series, unless its name ends in one: "carRADIO 194", "BOXED 96".
  const series = named(facts.series).map((name) =>
    /\p{N}$/u.test(name) ? name : [name, ...numbered(name)].join(" ")
  );

  const place = [
    ...series,
    ...named(
      facts.event === null ? null : withoutSeries(facts.event, facts.series)
    ),
  ].join(": ");

  const lead = [...(place === "" ? [] : [place]), ...named(facts.mixName)].join(
    ", "
  );

  if (names.length === 0 || lead === "") {
    return null;
  }

  const dates = [detailed ? facts.month : null, facts.year].flatMap((date) =>
    date === null || holdsName(lead, [date]) ? [] : [date]
  );

  return {
    artist: performers
      .map(
        ({ connector, name }, index) =>
          `${index === 0 ? "" : connected(connector)}${name}`
      )
      .join(""),
    title: [lead, ...numbered(lead), ...dates].join(" "),
  };
};

interface TitledSet {
  readonly facts: TitleFacts;
  readonly id: string;
}

type Lines = ReadonlyMap<string, CleanTitle | null>;

/** The Sets whose two lines another Set has as well. */
const sharedBy = (lines: Lines): Set<string> => {
  const groups = Arr.groupBy(
    [...lines].flatMap(([id, line]) =>
      line
        ? [{ id, key: `${nameKey(line.artist)}/${nameKey(line.title)}` }]
        : []
    ),
    ({ key }) => key
  );

  return new Set(
    Object.values(groups).flatMap((group) =>
      group.length > 1 ? group.map(({ id }) => id) : []
    )
  );
};

/**
 * Every Set's clean title, from the facts of all of them, so the same facts always read the same.
 * Sets that would share a name get their month and side as well. Null keeps the source's title:
 * the facts are too few, or nothing tells the Set from another one.
 */
export const composeTitles = (
  sets: readonly TitledSet[],
  known: KnownNames
): Lines => {
  const spell = makeSpeller(
    sets.map(({ facts }) => facts),
    known
  );

  const short = new Map(
    sets.map(({ facts, id }) => [id, linesOf(facts, spell, false)])
  );

  const alike = sharedBy(short);

  const detailed = new Map(
    sets.map(({ facts, id }) => [
      id,
      alike.has(id) ? linesOf(facts, spell, true) : (short.get(id) ?? null),
    ])
  );

  const still = sharedBy(detailed);

  return new Map(
    [...detailed].map(([id, line]) => [id, still.has(id) ? null : line])
  );
};
