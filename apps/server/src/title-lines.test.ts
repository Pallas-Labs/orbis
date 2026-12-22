import { expect, test } from "bun:test";

import { Array as Arr } from "effect";
import { array, assert, constantFrom, property, record } from "fast-check";

import { nameId } from "./auto-tag-rules.js";
import { transcript } from "./test-http.js";
import { acceptTitleFacts, composeTitles } from "./title-lines.js";
import type { TitleFacts } from "./title-lines.js";

const by = (name: string, connector: string | null = null) => ({
  connector,
  name,
});

const factsOf = (facts: Partial<TitleFacts>): TitleFacts => ({
  event: null,
  mixName: null,
  month: null,
  numbers: [],
  performers: [],
  series: null,
  year: null,
  ...facts,
});

const KNOWN = new Map(
  (
    [
      ["artist", "Skeler"],
      ["artist", "Ytho"],
      ["artist", "Interplanetary Criminal"],
      ["artist", "Main Phase"],
      ["artist", "Aestral"],
      ["artist", "Chris Stassy", "Chris Stussy"],
      ["artist", "Tommy Holohan", "Samba Boys"],
      ["series", "Boiler Room"],
      ["series", "Arcadia Online", "ARCADIA ONLINE 2"],
      ["scene", "Y2K game DnB", "Low Poly Breaks"],
    ] as const
  ).flatMap(([facet, name, alias = name]) => [
    [nameId(facet, name), { facet, name }],
    [nameId(facet, alias), { facet, name }],
  ])
);

const known = { tag: (id: string) => KNOWN.get(id) };

const BOILER_ROOM = { creator: "Boiler Room", series: "Boiler Room" };

const LOW_POLY = {
  creator: "Pizza Hotline",
  performers: [by("Pizza Hotline")],
  series: "Low Poly Breaks",
};

/** Public titles as their sources write them, with the facts a reader finds in each. */
const CASES: readonly (Parameters<typeof factsOf>[0] & {
  readonly creator: string | null;
  readonly title: string;
})[] = [
  {
    ...BOILER_ROOM,
    event: "Sydney",
    performers: [by("Skin On Skin")],
    title: "Skin On Skin - Boiler Room: Sydney",
  },
  {
    ...BOILER_ROOM,
    event: "AVA Festival",
    performers: [by("DJ Heartstring")],
    title: "DJ Heartstring | Boiler Room x AVA Festival 2023",
    year: "2023",
  },
  {
    ...BOILER_ROOM,
    event: "Boiler Room x AVA Festival 2023",
    performers: [by("Interplanetary Criminal")],
    title: "Interplanetary Criminal | Boiler Room x AVA Festival 2023",
    year: "2023",
  },
  {
    ...BOILER_ROOM,
    event: "Edinburgh",
    performers: [by("Chris Stussy")],
    title: "Chris Stussy | Boiler Room: Edinburgh",
  },
  {
    creator: "CHRIS STASSY",
    mixName: "Essential Mix",
    performers: [by("CHRIS STASSY")],
    series: "BBC1",
    title: "Chris Stussy - BBC1 Essential Mix 2024",
    year: "2024",
  },
  {
    creator: "skeler.",
    mixName: "ARCADIA ONLINE 2",
    performers: [by("SKELER"), by("YTHO", "X")],
    title: "SKELER X YTHO - ARCADIA ONLINE 2 (Wave/Phonk/DnB ID Live Mix)",
  },
  {
    creator: "skeler.",
    mixName: "NightDrive",
    numbers: [{ kind: "part", value: "II" }],
    performers: [by("skeler")],
    title: "skeler - NightDrive PART II",
  },
  {
    creator: "Close Contact",
    event: "Sub Club",
    performers: [by("INTERPLANETARY CRIMINAL"), by("MAIN PHASE", "x")],
    title:
      "INTERPLANETARY CRIMINAL x MAIN PHASE | Sub Club Debut for acrosstheboard (Interactive VR 360 DJ Set)",
  },
  {
    creator: "KETTAMA",
    event: "ADE",
    performers: [by("Samba Boys"), by("KETTAMA"), by("Tommy Holohan", "&")],
    series: "Intercell",
    title:
      "Samba Boys (KETTAMA & Tommy Holohan) at Intercell x Charlie Sparks & Parfait Invite | ADE 2023",
    year: "2023",
  },
  {
    creator: "heds",
    mixName: "Trance Dance Music in a Car",
    numbers: [{ kind: null, value: "194" }],
    performers: [by("DJ HEARTSTRING")],
    series: "carRADIO",
    title: "DJ HEARTSTRING | Trance Dance Music in a Car | carRADIO 194",
  },
  {
    ...LOW_POLY,
    numbers: [{ kind: "disc", value: "1" }],
    title:
      "VIDEO GAME DNB & JUNGLE MIX 🕹️ Low Poly Breaks [DISC. 1] // PS1/PS2 Nostalgia, 90s Drum & Bass",
  },
  {
    ...LOW_POLY,
    numbers: [{ kind: "disc", value: "2" }],
    title:
      "Intelligent Video Game D&B 💾 Low Poly Breaks [DISC. 2] – Dreamy Jungle Mix from the 90s/Y2K Era",
  },
  {
    creator: "ÆSTRAL",
    mixName: "CONCRETE FOREST",
    numbers: [{ kind: "part", value: "II" }],
    performers: [by("AESTRAL")],
    title: "ÆSTRAL - CONCRETE FOREST PT. II 艾斯崔爾 [Wave/Phonk Mix]",
  },
  {
    creator: "MRJay",
    mixName: "TOKYO 4AM",
    numbers: [{ kind: "volume", value: "3" }],
    performers: [by("MRJay")],
    title: "MRJay - T O K Y O 4AM 東京 Vol.3",
  },
  {
    creator: "MRJay",
    mixName: "Tokyo 4AM",
    numbers: [{ kind: "volume", value: "4" }],
    performers: [by("MRJay")],
    title: "Tokyo 4AM Volume 4",
  },
  { creator: null, title: "Apple Music mix" },
];

test("real titles keep their series, their connector and one spelling of each name", () => {
  const steps = transcript();

  const sets = CASES.map(({ creator, title, ...facts }) => ({
    facts: acceptTitleFacts(factsOf(facts), { creator, title }),
    id: title,
  })).flatMap(({ facts, id }) => (facts ? [{ facts, id }] : []));

  const lines = composeTitles(sets, known);

  for (const { title } of CASES) {
    const line = lines.get(title);

    steps.step(
      title.length > 60 ? `${title.slice(0, 60)}…` : title,
      line ? `${line.artist} / ${line.title}` : "keeps its title"
    );
  }

  expect(sets.length).toBe(CASES.length);
  expect(steps.text()).toMatchInlineSnapshot(`
    "
    Skin On Skin - Boiler Room: Sydney  -> Skin On Skin / Boiler Room: Sydney
    DJ Heartstring | Boiler Room x AVA Festival 2023  -> DJ Heartstring / Boiler Room: AVA Festival 2023
    Interplanetary Criminal | Boiler Room x AVA Festival 2023  -> Interplanetary Criminal / Boiler Room: AVA Festival 2023
    Chris Stussy | Boiler Room: Edinburgh  -> Chris Stassy / Boiler Room: Edinburgh
    Chris Stussy - BBC1 Essential Mix 2024  -> Chris Stassy / BBC1, Essential Mix 2024
    SKELER X YTHO - ARCADIA ONLINE 2 (Wave/Phonk/DnB ID Live Mix…  -> Skeler x Ytho / ARCADIA ONLINE 2
    skeler - NightDrive PART II  -> Skeler / NightDrive Part II
    INTERPLANETARY CRIMINAL x MAIN PHASE | Sub Club Debut for ac…  -> Interplanetary Criminal x Main Phase / Sub Club
    Samba Boys (KETTAMA & Tommy Holohan) at Intercell x Charlie …  -> KETTAMA & Tommy Holohan / Intercell: ADE 2023
    DJ HEARTSTRING | Trance Dance Music in a Car | carRADIO 194  -> DJ Heartstring / carRADIO 194, Trance Dance Music in a Car
    VIDEO GAME DNB & JUNGLE MIX 🕹️ Low Poly Breaks [DISC. 1] //…  -> Pizza Hotline / Low Poly Breaks Disc 1
    Intelligent Video Game D&B 💾 Low Poly Breaks [DISC. 2] – Dr…  -> Pizza Hotline / Low Poly Breaks Disc 2
    ÆSTRAL - CONCRETE FOREST PT. II 艾斯崔爾 [Wave/Phonk Mix]  -> Aestral / CONCRETE FOREST Part II
    MRJay - T O K Y O 4AM 東京 Vol.3  -> MRJay / Tokyo 4AM Vol. 3
    Tokyo 4AM Volume 4  -> MRJay / Tokyo 4AM Vol. 4
    Apple Music mix  -> keeps its title
    "
  `);
});

test("an invented word, connector, number or year is refused", () => {
  const source = {
    creator: "skeler.",
    title: "SKELER X YTHO - ARCADIA ONLINE 2",
  };

  const facts = { mixName: "Arcadia Online", performers: [by("Skeler")] };

  const accepts = (changed: Parameters<typeof factsOf>[0]) =>
    acceptTitleFacts(factsOf({ ...facts, ...changed }), source) !== null;

  expect(accepts({})).toBe(true);
  expect(
    accepts({
      performers: [by("Skeler"), by("Ytho", "x")],
    })
  ).toBe(true);
  expect(
    accepts({
      performers: [by("Skeler"), by("Ytho", "b2b")],
    })
  ).toBe(false);
  expect(
    accepts({
      performers: [by("Skeler"), by("Oppidan")],
    })
  ).toBe(false);
  expect(accepts({ event: "Tokyo" })).toBe(false);
  expect(accepts({ numbers: [{ kind: null, value: "2" }] })).toBe(true);
  expect(accepts({ numbers: [{ kind: "volume", value: "2" }] })).toBe(false);
  expect(accepts({ year: "2024" })).toBe(false);
});

test("Sets that would share a name get their month or side, or keep their own title", () => {
  const show = {
    performers: [by("Skin On Skin")],
    series: "Stay On Sight",
  };

  const lines = composeTitles(
    [
      { facts: factsOf({ ...show, month: "October", year: "2026" }), id: "a" },
      { facts: factsOf({ ...show, month: "August", year: "2026" }), id: "b" },
      { facts: factsOf({ ...show, year: "2025" }), id: "c" },
      { facts: factsOf({ ...show, series: "Rinse" }), id: "d" },
      { facts: factsOf({ ...show, series: "RINSE" }), id: "e" },
    ],
    known
  );

  expect([...lines.values()].map((line) => line?.title ?? null)).toEqual([
    "Stay On Sight October 2026",
    "Stay On Sight August 2026",
    "Stay On Sight 2025",
    null,
    null,
  ]);
});

test("no two Sets share both lines, and the order of the Sets changes nothing", () => {
  const word = constantFrom("Rinse", "RINSE", "Skeler", "SKELER", "Night");

  const facts = record({
    month: constantFrom(null, "May", "June"),
    performer: word,
    series: constantFrom(null, "Rinse", "RINSE", "Night"),
    year: constantFrom(null, "2025"),
  }).map(({ performer, ...rest }) =>
    factsOf({ ...rest, performers: [by(performer)] })
  );

  assert(
    property(array(facts, { maxLength: 8 }), (all) => {
      const sets = all.map((item, index) => ({ facts: item, id: `${index}` }));
      const lines = composeTitles(sets, known);

      const shown = [...lines.values()].flatMap((line) =>
        line ? [`${line.artist} / ${line.title}`.toLowerCase()] : []
      );

      expect(new Set(shown).size).toBe(shown.length);
      const reversed = composeTitles(Arr.reverse(sets), known);

      for (const [id, line] of lines) {
        expect(reversed.get(id)).toEqual(line);
      }
    })
  );
});
