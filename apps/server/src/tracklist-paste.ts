import type { Cue } from "@orbis/contracts";

/**
 * Parses a Tracklist the Host pasted, one Cue per line, keeping every artist and title as typed.
 *
 * It takes two rules from Versos's description parser: a leading start time, and the first
 * spaced ` - ` splitting the artist from the title. It leaves out the rules that rewrite text,
 * such as keeping only the first artist, so a `feat.` credit, an `ID` artist and a title such as
 * "To - K" survive.
 */

export type PasteParse =
  | { readonly kind: "parsed"; readonly cues: readonly Cue[] }
  | { readonly kind: "refused"; readonly message: string };

// A start time, optionally in brackets or parentheses, then a space or a dash before the track.
const LEADING_TIME =
  /^[[(]?(?<time>\d{1,2}:\d{2}(?::\d{2})?)[\])]?(?:\s*[-–—]\s+|\s+|$)/u;

const SEPARATOR = " - ";

const secondsOf = (time: string): number | null => {
  const parts = time.split(":").map(Number);
  const [first = 0, second = 0, third] = parts;

  if (third === undefined) {
    return second < 60 ? first * 60 + second : null;
  }

  return second < 60 && third < 60 ? first * 3600 + second * 60 + third : null;
};

const quote = (line: string) => JSON.stringify(line);

export const parsePastedTracklist = (
  text: string,
  durationSeconds: number | null
): PasteParse => {
  const cues: Cue[] = [];

  for (const raw of text.split(/\r\n|\r|\n/u)) {
    const line = raw.trim();

    if (line === "") {
      continue;
    }

    const match = LEADING_TIME.exec(line);
    const time = match?.groups?.time;
    const startSeconds = time === undefined ? null : secondsOf(time);

    if (time !== undefined && startSeconds === null) {
      return {
        kind: "refused",
        message: `The start time in line ${quote(line)} is not m:ss or h:mm:ss.`,
      };
    }

    if (
      startSeconds !== null &&
      durationSeconds !== null &&
      startSeconds > durationSeconds
    ) {
      return {
        kind: "refused",
        message: `The start time in line ${quote(line)} is past the end of the Set.`,
      };
    }

    const track = match ? line.slice(match[0].length).trim() : line;

    if (track === "") {
      return {
        kind: "refused",
        message: `Line ${quote(line)} has a start time but no track.`,
      };
    }

    const split = track.indexOf(SEPARATOR);

    cues.push({
      appleMusicId: null,
      // A line with no ` - ` is all title: nothing in it says which part is the artist.
      artist: split === -1 ? "" : track.slice(0, split).trim(),
      artworkUrl: null,
      position: cues.length,
      startSeconds,
      title:
        split === -1 ? track : track.slice(split + SEPARATOR.length).trim(),
    });
  }

  if (cues.length === 0) {
    return { kind: "refused", message: "The text has no Cues." };
  }

  return { cues, kind: "parsed" };
};
