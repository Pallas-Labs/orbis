import { timeLabel } from "@/lib/time";

export interface Cue {
  readonly position: number;
  readonly startSeconds: number | null;
  readonly artist: string;
  readonly title: string;
  readonly artworkUrl: string | null;
}

/** The Cue playing at `seconds`: the last timed Cue that starts at or before it. */
export const currentCue = <Item extends Cue>(
  cues: readonly Item[],
  seconds: number | null
): Item | null => {
  if (seconds === null) {
    return null;
  }

  let current: Item | null = null;

  for (const cue of cues) {
    if (cue.startSeconds !== null && cue.startSeconds <= seconds) {
      current = cue;
    }
  }

  return current;
};

/** One Cue as a pasted line: an optional start time, then `Artist - Title`. */
const cueLine = (cue: Cue): string =>
  [
    cue.startSeconds === null ? null : timeLabel(cue.startSeconds),
    cue.artist === "" ? cue.title : `${cue.artist} - ${cue.title}`,
  ]
    .filter((part) => part !== null)
    .join(" ");

/** The Cues as the text the Host pastes, one line each, to edit and paste again. */
export const cueLines = (cues: readonly Cue[]): string =>
  cues.map(cueLine).join("\n");
