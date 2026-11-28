import * as stylex from "@stylexjs/stylex";

import { timeLabel } from "@/components/library/tracklist";
import { colors, radii, shadows, space } from "@/styles/tokens.stylex";

const styles = stylex.create({
  fill: {
    backgroundColor: colors.primary,
    borderRadius: radii.full,
    height: "100%",
    insetBlockStart: 0,
    insetInlineStart: 0,
    position: "absolute",
  },
  // A native range input over the drawn track takes the pointer and the keyboard.
  input: {
    cursor: { ":disabled": "default", default: "pointer" },
    height: "100%",
    inset: 0,
    margin: 0,
    opacity: 0,
    position: "absolute",
    width: "100%",
  },
  root: {
    alignItems: "center",
    borderRadius: radii.full,
    boxShadow: {
      ":has(input:focus-visible)": `0 0 0 3px ${colors.focusHalo}`,
      default: null,
    },
    display: "flex",
    position: "relative",
  },
  thumb: {
    backgroundColor: colors.background,
    borderRadius: radii.full,
    boxShadow: `0 0 0 ${space.px} ${colors.border}, ${shadows.sm}`,
    height: space[4],
    pointerEvents: "none",
    position: "absolute",
    translate: "-50% 0",
    width: space[4],
  },
  track: {
    backgroundColor: colors.muted,
    borderRadius: radii.full,
    overflow: "hidden",
    position: "relative",
    width: "100%",
  },
});

const sizes = stylex.create({
  page: { height: space[5] },
  thin: { height: space[2] },
});

const trackSizes = stylex.create({
  page: { height: space[1.5] },
  thin: { height: space[0.5] },
});

const dynamic = stylex.create({
  at: (fraction: string) => ({ insetInlineStart: fraction }),
  width: (fraction: string) => ({ width: fraction }),
});

/**
 * A seek bar: a drawn track and fill under a native range input, so it reads and moves like any
 * slider. `page` draws a thumb; `thin` is the hairline under the player bar's display.
 */
export const Scrubber = ({
  disabled = false,
  label,
  max,
  onSeek,
  size = "page",
  value,
}: {
  readonly disabled?: boolean;
  readonly label: string;
  readonly max: number;
  readonly onSeek: (seconds: number) => void;
  readonly size?: keyof typeof sizes;
  readonly value: number;
}) => {
  const end = Math.max(max, 1);
  const at = Math.min(Math.max(value, 0), end);
  const fraction = `${(at / end) * 100}%`;
  return (
    <div {...stylex.props(styles.root, sizes[size])}>
      <div {...stylex.props(styles.track, trackSizes[size])}>
        <div {...stylex.props(styles.fill, dynamic.width(fraction))} />
      </div>
      {size === "page" ? (
        <div {...stylex.props(styles.thumb, dynamic.at(fraction))} />
      ) : null}
      <input
        aria-label={label}
        aria-valuetext={`${timeLabel(at)} of ${timeLabel(end)}`}
        disabled={disabled}
        max={end}
        min={0}
        onChange={(event) => {
          onSeek(Number(event.currentTarget.value));
        }}
        step={1}
        type="range"
        value={Math.floor(at)}
        {...stylex.props(styles.input)}
      />
    </div>
  );
};
