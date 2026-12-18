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
