import { readFileSync } from "node:fs";
import path from "node:path";

import { Effect } from "effect";
import { evalite } from "evalite";

import { acceptTitleFacts, composeTitles } from "../src/title-lines";
import { TitleReviser } from "../src/title-reviser";

// The eval runs the production reviser against the server's credential file, and
// holds its answer to the same word check as a Set's own run.
const envPath = path.join(import.meta.dirname, "../.env.local");

try {
  for (const line of readFileSync(envPath, "utf-8").split("\n")) {
    const separator = line.indexOf("=");

    if (separator <= 0) {
      continue;
    }

    const key = line.slice(0, separator).trim();
    const value = line.slice(separator + 1).trim();

    if (/^[A-Z0-9_]+$/u.test(key) && process.env[key] === undefined) {
      process.env[key] = value;
    }
  }
} catch {
  // Missing credentials file: the reviser stays unconfigured and every case
  // fails with the same not-configured error the server would report.
}

interface RevisionCase {
  readonly creator: string | null;
  readonly source: "youtube" | "soundcloud";
  readonly title: string;
  readonly expected: string;
}

const CASES: readonly RevisionCase[] = [
  {
    creator: "KETTAMA",
    expected: "KETTAMA / Creamfields 2026",
    source: "youtube",
    title: "KETTAMA @ Creamfields 2026 | Full Set 4K",
  },
  {
    creator: "Fred again..",
    expected: "Fred again.. / Boiler Room: London, Place",
    source: "soundcloud",
    title: "Fred again.. | Place (Boiler Room London)",
  },
  {
    creator: "Boiler Room",
    expected: "Skin On Skin / Boiler Room: Sydney",
    source: "youtube",
    title: "Skin On Skin - Boiler Room: Sydney",
  },
  {
    creator: "Boiler Room",
    expected: "DJ Heartstring / Boiler Room: AVA Festival 2023",
    source: "youtube",
    title: "DJ Heartstring | Boiler Room x AVA Festival 2023",
  },
  {
    creator: "Boiler Room",
    expected: "Chris Stussy / Boiler Room: Edinburgh",
    source: "youtube",
    title: "Chris Stussy | Boiler Room: Edinburgh",
  },
  {
    creator: "skeler.",
    expected: "SKELER x YTHO / ARCADIA ONLINE 2",
    source: "youtube",
    title: "SKELER X YTHO - ARCADIA ONLINE 2 (Wave/Phonk/DnB ID Live Mix)",
  },
  {
    creator: "Boiler Room",
    expected:
      "Interplanetary Criminal b2b Main Phase / Boiler Room: Festival Berlin, SYSTEM",
    source: "youtube",
    title:
      "Interplanetary Criminal b2b Main Phase | Boiler Room Festival Berlin: SYSTEM",
  },
  {
    creator: "Pizza Hotline",
    expected: "Pizza Hotline / Low Poly Breaks Disc 1",
    source: "youtube",
    title:
      "VIDEO GAME DNB & JUNGLE MIX 🕹️ Low Poly Breaks [DISC. 1] // PS1/PS2 Nostalgia, 90s Drum & Bass",
  },
  {
    creator: "Pizza Hotline",
    expected: "Pizza Hotline / Low Poly Breaks Disc 2",
    source: "youtube",
    title:
      "Intelligent Video Game D&B 💾 Low Poly Breaks [DISC. 2] – Dreamy Jungle Mix from the 90s/Y2K Era",
  },
  {
    creator: "skeler.",
    expected: "skeler / NightDrive Part II",
    source: "youtube",
    title: "skeler - NightDrive PART II",
  },
  {
    creator: null,
    expected: "keeps its title",
    source: "youtube",
    title: "Apple Music mix",
  },
];

const runRevision = (input: {
  creator: string | null;
  source: "youtube" | "soundcloud";
  title: string;
}) =>
  Effect.runPromise(
    Effect.gen(function* revise() {
      const reviser = yield* TitleReviser;

      const facts = acceptTitleFacts(yield* reviser.readTitle(input), input);

      if (!facts) {
        return "refused: a word its source lacks";
      }

      const vocabulary = new Map<string, { facet: string; name: string }>();

      const line = composeTitles([{ facts, id: "" }], {
        tag: (id) => vocabulary.get(id),
      }).get("");

      return line ? `${line.artist} / ${line.title}` : "keeps its title";
    }).pipe(Effect.provide(TitleReviser.layerConfig()))
  );

const NOISE =
  /\| SoundCloud|\| YouTube|OUT NOW|Free Download|4K Video|\[.*\]/iu;

evalite("Title revision", {
  data: () =>
    CASES.map(({ expected, ...input }) => ({
      expected,
      input,
    })),
  scorers: [
    ({ output, expected }) => {
      const text = String(output).trim();
      let score = 0;
      const notes: string[] = [];

      if (text.length > 0 && text.length <= 60) {
        score += 0.25;
      } else {
        notes.push(`length ${text.length}`);
      }

      if (NOISE.test(text)) {
        notes.push("platform noise kept");
      } else {
        score += 0.25;
      }

      if (text.toLowerCase() === expected.trim().toLowerCase()) {
        score += 0.5;
      } else {
        notes.push(`expected "${expected}"`);
      }

      return { metadata: notes.length > 0 ? { notes } : undefined, score };
    },
  ],
  task: async (input) => {
    const output = await runRevision(input);

    return output;
  },
});
