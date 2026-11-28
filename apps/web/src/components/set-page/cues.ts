import type { Cue } from "@/components/library/tracklist";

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
