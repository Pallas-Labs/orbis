import type { SetAnalysis } from "@orbis/contracts";
import * as stylex from "@stylexjs/stylex";

import { duration } from "@/components/library/set-row";
import {
  Dialog,
  DialogContent,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { timeLabel } from "@/lib/time";
import { layout } from "@/styles/layout";
import { colors, radii, space, text, weights } from "@/styles/tokens.stylex";
import { type } from "@/styles/type";

const BARS = 24;
const WIDE = "@media (min-width: 40rem)";

const styles = stylex.create({
  block: { display: "block" },
  bpm: {
    fontSize: `calc(${text.xl3} * 2)`,
    fontVariantNumeric: "tabular-nums",
    fontWeight: weights.semibold,
    lineHeight: text.leadingNone,
  },
  bpmLabel: {
    fontSize: text.xs,
    fontWeight: weights.semibold,
    letterSpacing: text.widest,
    lineHeight: text.xsLeading,
    opacity: 0.75,
  },
  card: {
    backgroundColor: colors.muted,
    borderRadius: radii.xl2,
    display: "flex",
    flexDirection: "column",
    gap: space[3],
    padding: space[4],
  },
  cardTitle: { fontWeight: weights.semibold },
  factValue: {
    fontSize: text.xl,
    fontVariantNumeric: "tabular-nums",
    fontWeight: weights.semibold,
    lineHeight: text.xlLeading,
  },
  facts: { display: "grid", gap: space[4], gridTemplateColumns: "1fr 1fr" },
  grid: {
    display: "grid",
    gap: space[4],
    gridTemplateColumns: { [WIDE]: "1fr 1fr", default: "1fr" },
  },
  heard: { stroke: colors.primary },
  intensity: {
    backgroundColor: colors.border,
    borderRadius: radii.full,
    display: "block",
    flexShrink: 0,
    height: space[1],
    overflow: "hidden",
    width: space[32],
  },
  intensityCurrent: { backgroundColor: colors.primary },
  intensityFill: {
    backgroundColor: colors.mutedForeground,
    display: "block",
    height: "100%",
  },
  line: { fill: "none", strokeLinecap: "round", strokeWidth: 2.5 },
  rest: { stroke: colors.border },
  row: {
    alignItems: "center",
    backgroundColor: {
      ":hover": { "@media (hover: hover)": colors.accent, default: null },
      default: null,
    },
    borderRadius: radii.lg,
    boxShadow: {
      ":focus-visible": `0 0 0 3px ${colors.focusHalo}`,
      default: null,
    },
    display: "flex",
    gap: space[3],
    outlineStyle: "none",
    paddingBlock: space[1.5],
    paddingInline: space[2.5],
    textAlign: "start",
    width: "100%",
  },
  rowCurrent: { backgroundColor: colors.muted },
  rows: {
    display: "flex",
    flexDirection: "column",
    marginInline: `calc(-1 * ${space[2.5]})`,
  },
  sectionsHead: {
    alignItems: "baseline",
    display: "flex",
    justifyContent: "space-between",
  },
  sparkline: { display: "block", height: space[10], width: "100%" },
  tempo: {
    alignItems: "center",
    aspectRatio: { [WIDE]: "1 / 1", default: "2 / 1" },
    backgroundColor: colors.artworkScrim,
    backgroundPosition: "center",
    backgroundSize: "cover",
    borderRadius: radii.xl2,
    color: colors.onArtwork,
    display: "flex",
    flexDirection: "column",
    justifyContent: "center",
    overflow: "hidden",
    position: "relative",
  },
  tempoImage: {
    height: "100%",
    inset: 0,
    objectFit: "cover",
    opacity: 0.55,
    position: "absolute",
    width: "100%",
  },
  tempoText: {
    alignItems: "center",
    display: "flex",
    flexDirection: "column",
    position: "relative",
  },
  time: {
    color: colors.mutedForeground,
    flexShrink: 0,
    fontSize: text.sm,
    fontVariantNumeric: "tabular-nums",
    lineHeight: text.smLeading,
    textAlign: "end",
    width: space[12],
  },
  timeCurrent: { color: colors.primary, fontWeight: weights.medium },
});

const dynamic = stylex.create({
  width: (fraction: string) => ({ width: fraction }),
});

/** How loud, then how even, as the iPhone sheet words it: above -14 LUFS is loud, below -20 quiet. */
const energyLabel = (lufs: number, readings: readonly number[]): string => {
  let level = "Moderate";

  if (lufs > -14) {
    level = "Loud";
  } else if (lufs < -20) {
    level = "Quiet";
  }

  const mean =
    readings.reduce((sum, value) => sum + value, 0) / readings.length;

  const spread = Math.sqrt(
    readings.reduce((sum, value) => sum + (value - mean) ** 2, 0) /
      readings.length
  );

  return `${level}, ${spread > 3 ? "varied" : "even"}`;
};

/** Loudness in 24 steps across the Set, each 0 to 1: -24 LUFS and below is 0, -11 and above 1. */
const energySteps = (analysis: SetAnalysis): number[] => {
  const length = Math.max(analysis.durationSeconds, 1);
  const buckets = Array.from({ length: BARS }, () => ({ count: 0, sum: 0 }));

  for (const reading of analysis.loudnessCurve) {
    const index = Math.min(
      Math.max(Math.floor((reading.seconds / length) * BARS), 0),
      BARS - 1
    );

    const bucket = buckets[index];

    if (bucket !== undefined) {
      bucket.sum += reading.lufs;
      bucket.count += 1;
    }
  }

  return buckets.map(({ count, sum }) =>
    count === 0 ? 0 : Math.min(Math.max((sum / count + 24) / 13, 0), 1)
  );
};

/** The tempo range: the slowest to the fastest section, or of the 30 s windows without sections. */
const tempoRange = (analysis: SetAnalysis): string | null => {
  const bpms =
    analysis.sections.length > 0
      ? analysis.sections.map((section) => section.bpm)
      : analysis.bpmCurve.map((point) => point.bpm);

  if (bpms.length === 0) {
    return null;
  }

  const low = Math.round(Math.min(...bpms));
  const high = Math.round(Math.max(...bpms));

  return low === high ? String(low) : `${low}–${high}`;
};

const Sparkline = ({
  played,
  steps,
}: {
  readonly played: number;
  readonly steps: readonly number[];
}) => {
  const points = steps.map((step, index) => ({
    x: (index / (steps.length - 1)) * 100,
    y: 36 - step * 32,
  }));

  const path = (from: number, to: number) =>
    points
      .slice(from, to)
      .map((point) => `${point.x},${point.y}`)
      .join(" ");

  const split = Math.min(
    Math.max(Math.round(played * (steps.length - 1)), 0),
    steps.length - 1
  );

  return (
    <svg
      aria-hidden
      preserveAspectRatio="none"
      viewBox="0 0 100 40"
      {...stylex.props(styles.sparkline)}
    >
      <polyline
        points={path(split, steps.length)}
        vectorEffect="non-scaling-stroke"
        {...stylex.props(styles.line, styles.rest)}
      />
      {split > 0 ? (
        <polyline
          points={path(0, split + 1)}
          vectorEffect="non-scaling-stroke"
          {...stylex.props(styles.line, styles.heard)}
        />
      ) : null}
    </svg>
  );
};

/**
 * About This Set: the tempo, the energy card, the tempo range and length, then the sections. On
 * the web a section plays from its start when selected, since there are no haptics to feel it.
 */
export const AboutThisSet = ({
  analysis,
  artworkUrl,
  currentSeconds,
  onClose,
  onPlayFrom,
}: {
  readonly analysis: SetAnalysis;
  readonly artworkUrl: string | null;
  /** Where the Set is playing, or null when another Set or none is loaded. */
  readonly currentSeconds: number | null;
  readonly onClose: () => void;
  /** Absent when this page cannot play the Set, so no section is a button. */
  readonly onPlayFrom?: ((seconds: number) => void) | undefined;
}) => {
  const { integratedLufs, medianBpm, sections } = analysis;
  const lufsReadings = analysis.loudnessCurve.map((point) => point.lufs);

  const played =
    currentSeconds === null
      ? 0
      : currentSeconds / Math.max(analysis.durationSeconds, 1);

  const range = tempoRange(analysis);
  const bpms = sections.map((section) => section.bpm);
  const lowest = Math.min(...bpms);
  const highest = Math.max(...bpms);
  let current: (typeof sections)[number] | null = null;

  for (const section of sections) {
    if (currentSeconds !== null && section.startSeconds <= currentSeconds) {
      current = section;
    }
  }

  return (
    <Dialog
      onOpenChange={(open) => {
        if (!open) {
          onClose();
        }
      }}
      open
    >
      <DialogContent wide>
        <DialogHeader>
          <DialogTitle>About This Set</DialogTitle>
        </DialogHeader>
        <div {...stylex.props(styles.grid)}>
          <div {...stylex.props(styles.tempo)}>
            {artworkUrl === null ? null : (
              <img
                alt=""
                src={artworkUrl}
                {...stylex.props(styles.tempoImage)}
              />
            )}
            <p {...stylex.props(styles.tempoText)}>
              {medianBpm === null ? (
                <span {...stylex.props(type.lg, type.medium)}>
                  No steady beat
                </span>
              ) : (
                <>
                  <span {...stylex.props(styles.bpm)}>
                    {Math.round(medianBpm)}
                  </span>
                  <span {...stylex.props(styles.bpmLabel)}>BPM</span>
                </>
              )}
            </p>
          </div>
          <div {...stylex.props(layout.stack4)}>
            {integratedLufs === null || lufsReadings.length === 0 ? null : (
              <section aria-label="Energy" {...stylex.props(styles.card)}>
                <div>
                  <p {...stylex.props(styles.cardTitle)}>
                    {energyLabel(integratedLufs, lufsReadings)}
                  </p>
                  <p {...stylex.props(type.xs, type.muted)}>
                    Energy · {integratedLufs.toFixed(1)} LUFS
                  </p>
                </div>
                <Sparkline played={played} steps={energySteps(analysis)} />
              </section>
            )}
            <dl {...stylex.props(styles.card, styles.facts)}>
              {range === null ? null : (
                <div>
                  <dd {...stylex.props(styles.factValue)}>{range}</dd>
                  <dt {...stylex.props(type.xs, type.muted)}>Tempo range</dt>
                </div>
              )}
              <div>
                <dd {...stylex.props(styles.factValue)}>
                  {duration(analysis.durationSeconds)}
                </dd>
                <dt {...stylex.props(type.xs, type.muted)}>Length</dt>
              </div>
            </dl>
          </div>
        </div>
        {sections.length === 0 ? null : (
          <section
            aria-labelledby="about-sections"
            {...stylex.props(layout.stack2)}
          >
            <div {...stylex.props(styles.sectionsHead)}>
              <h3
                id="about-sections"
                {...stylex.props(type.xs, type.medium, type.muted)}
              >
                Sections
              </h3>
              {onPlayFrom === undefined ? null : (
                <p {...stylex.props(type.xs, type.muted)}>
                  Select one to play from there
                </p>
              )}
            </div>
            <ol {...stylex.props(styles.rows)}>
              {sections.map((section) => {
                const isCurrent = section === current;
                const span = highest - lowest;

                const fill =
                  span <= 0 ? 0.6 : 0.2 + ((section.bpm - lowest) / span) * 0.8;

                const minutes = Math.max(
                  1,
                  Math.round((section.endSeconds - section.startSeconds) / 60)
                );

                const content = (
                  <>
                    <span
                      {...stylex.props(
                        styles.time,
                        isCurrent && styles.timeCurrent
                      )}
                    >
                      {timeLabel(section.startSeconds)}
                    </span>
                    <span {...stylex.props(layout.fill)}>
                      <span
                        {...stylex.props(
                          styles.block,
                          type.truncate,
                          isCurrent && type.medium
                        )}
                      >
                        {section.name}
                      </span>
                      <span
                        {...stylex.props(styles.block, type.xs, type.muted)}
                      >
                        {Math.round(section.bpm)} BPM · {minutes} min
                      </span>
                    </span>
                    <span aria-hidden {...stylex.props(styles.intensity)}>
                      <span
                        {...stylex.props(
                          styles.intensityFill,
                          isCurrent && styles.intensityCurrent,
                          dynamic.width(`${fill * 100}%`)
                        )}
                      />
                    </span>
                  </>
                );

                return (
                  <li key={section.startSeconds}>
                    {onPlayFrom === undefined ? (
                      <div
                        {...stylex.props(
                          styles.row,
                          isCurrent && styles.rowCurrent
                        )}
                      >
                        {content}
                      </div>
                    ) : (
                      <button
                        aria-current={isCurrent ? "true" : undefined}
                        onClick={() => {
                          onPlayFrom(section.startSeconds);
                        }}
                        type="button"
                        {...stylex.props(
                          styles.row,
                          isCurrent && styles.rowCurrent
                        )}
                      >
                        {content}
                      </button>
                    )}
                  </li>
                );
              })}
            </ol>
          </section>
        )}
      </DialogContent>
    </Dialog>
  );
};
