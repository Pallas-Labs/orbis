import type { SetId } from "@orbis/contracts";
import {
  ArrowClockwiseIcon,
  ArrowCounterClockwiseIcon,
  PauseIcon,
  PlayIcon,
  QueueIcon,
} from "@phosphor-icons/react";
import * as stylex from "@stylexjs/stylex";
import { Link } from "@tanstack/react-router";
import { useEffect, useState } from "react";
import type { ReactNode } from "react";

import {
  AudioPlayer,
  AudioPlayerMuteButton,
  AudioPlayerVolumeRange,
} from "@/components/ai-elements/audio-player";
import type { Cue } from "@/components/set-page/cues";
import { currentCue } from "@/components/set-page/cues";
import { Scrubber } from "@/components/set-page/scrubber";
import { Button, buttonLook } from "@/components/ui/button";
import { Icon } from "@/components/ui/icon";
import type { SavedSet } from "@/lib/library";
import type { Credentials } from "@/lib/orbis";
import { timeLabel } from "@/lib/time";
import { getTracklist } from "@/lib/tracklists";
import { layout } from "@/styles/layout";
import {
  colors,
  filters,
  radii,
  shadows,
  space,
  text,
  weights,
  widths,
} from "@/styles/tokens.stylex";
import { type } from "@/styles/type";

const WIDE = "@media (min-width: 48rem)";

const styles = stylex.create({
  artwork: {
    aspectRatio: "16 / 9",
    backgroundColor: colors.border,
    borderEndStartRadius: { [WIDE]: 0, default: radii.full },
    borderStartStartRadius: { [WIDE]: 0, default: radii.full },
    flexShrink: 0,
    height: { [WIDE]: space[11], default: space[10] },
    objectFit: "cover",
  },
  bar: {
    alignItems: "center",
    backdropFilter: filters.glass,
    backgroundColor: `color-mix(in oklab, ${colors.background} 90%, transparent)`,
    borderColor: colors.border,
    borderRadius: radii.full,
    borderStyle: "solid",
    borderWidth: space.px,
    boxShadow: shadows.lg,
    display: "flex",
    gap: { [WIDE]: space[2], default: space[2.5] },
    minHeight: space[14],
    paddingInline: { [WIDE]: space[3], default: space[2] },
  },
  controller: { width: "100%" },
  display: {
    alignItems: "center",
    backgroundColor: { [WIDE]: colors.muted, default: null },
    borderRadius: { [WIDE]: radii.lg, default: null },
    display: "flex",
    flexBasis: "0%",
    flexGrow: 1,
    gap: { [WIDE]: 0, default: space[2.5] },
    maxWidth: { [WIDE]: `calc(${widths.xl} - ${space[4]})`, default: null },
    minWidth: 0,
    overflow: "hidden",
    position: "relative",
  },
  displayRow: {
    alignItems: "center",
    display: "flex",
    flexBasis: "0%",
    flexGrow: 1,
    gap: space[3],
    justifyContent: "center",
    minWidth: 0,
  },
  dock: {
    bottom: { [WIDE]: space[4], default: space[3] },
    display: "flex",
    flexDirection: "column",
    gap: space[2],
    marginInline: { [WIDE]: space[6], default: space[3] },
    paddingBottom: { [WIDE]: space[4], default: space[3] },
    position: "sticky",
  },
  group: {
    alignItems: "center",
    display: "flex",
    flexShrink: 0,
    gap: space[1],
    width: { [WIDE]: `calc(${widths.xs} - ${space[16]})`, default: "auto" },
  },
  // Below 48rem the bar is a pill: the display, then Play or Pause.
  groupRight: {
    display: { [WIDE]: "flex", default: "none" },
    justifyContent: "flex-end",
  },
  progress: {
    bottom: 0,
    insetInline: 0,
    position: "absolute",
  },
  sideButton: { display: { [WIDE]: "contents", default: "none" } },
  subtitle: {
    color: colors.mutedForeground,
    fontSize: text.xs,
    lineHeight: text.xsLeading,
  },
  textBlock: {
    flexBasis: "0%",
    flexGrow: 1,
    minWidth: 0,
    paddingBlock: space[1],
    paddingInline: { [WIDE]: space[2], default: 0 },
    textAlign: { [WIDE]: "center", default: "start" },
  },
  time: {
    color: colors.mutedForeground,
    display: { [WIDE]: "block", default: "none" },
    flexShrink: 0,
    fontSize: text.xs,
    fontVariantNumeric: "tabular-nums",
    lineHeight: text.xsLeading,
  },
  title: {
    fontSize: text.sm,
    fontWeight: weights.semibold,
    lineHeight: text.smLeading,
  },
  transport: { order: { [WIDE]: 0, default: 2 } },
});

/** The playing Set's Cues, read once per Set; none while they load or when the read fails. */
const useCues = (credentials: Credentials, setId: SetId): readonly Cue[] => {
  const [cues, setCues] = useState<{ setId: SetId; cues: readonly Cue[] }>({
    cues: [],
    setId,
  });

  useEffect(() => {
    let current = true;
    void (async () => {
      const result = await getTracklist(credentials, setId);

      if (current && result.ok) {
        setCues({ cues: result.value.cues, setId });
      }
    })();

    return () => {
      current = false;
    };
  }, [credentials, setId]);

  return cues.setId === setId ? cues.cues : [];
};

/**
 * The floating player bar of the Set page v2 design: transport, a centre display with the
 * artwork, the current track and its progress, then the queue and volume. Below 48rem it is a
 * pill with the display and Play or Pause. The player's `<audio>` element sits inside it, under
 * a media-chrome controller, so the volume controls act on it.
 */
export const PlayerBar = ({
  audio,
  credentials,
  duration,
  elapsed,
  onRetry,
  onSeek,
  onToggle,
  paused,
  problem,
  set,
}: {
  readonly audio: ReactNode;
  readonly credentials: Credentials;
  readonly duration: number | null;
  readonly elapsed: number;
  readonly onRetry: () => void;
  readonly onSeek: (seconds: number) => void;
  readonly onToggle: () => void;
  readonly paused: boolean;
  readonly problem: string | null;
  readonly set: SavedSet;
}) => {
  const cues = useCues(credentials, set.id);
  const cue = currentCue(cues, elapsed);
  const creator = set.creator ?? "Unknown creator";
  const length = duration ?? set.durationSeconds ?? 0;
  const artworkUrl = set.artworkUrl ?? set.artworkLargeUrl;

  return (
    <section aria-label="Audio player" {...stylex.props(styles.dock)}>
      {problem === null ? null : (
        <div {...stylex.props(layout.rowCenter2)}>
          <p {...stylex.props(type.sm, type.error)} role="alert">
            {problem}
          </p>
          <Button onClick={onRetry} size="sm" variant="outline">
            Retry audio
          </Button>
        </div>
      )}
      <AudioPlayer xstyle={styles.controller}>
        {audio}
        <div {...stylex.props(styles.bar)}>
          <div {...stylex.props(styles.group, styles.transport)}>
            <span {...stylex.props(styles.sideButton)}>
              <Button
                aria-label="Back 15 seconds"
                onClick={() => {
                  onSeek(Math.max(elapsed - 15, 0));
                }}
                size="icon"
                variant="ghost"
              >
                <Icon glyph={ArrowCounterClockwiseIcon} size={5} />
              </Button>
            </span>
            <Button
              aria-label={paused ? "Play" : "Pause"}
              onClick={onToggle}
              size="icon"
              variant="ghost"
            >
              <Icon
                glyph={paused ? PlayIcon : PauseIcon}
                size={6}
                weight="fill"
              />
            </Button>
            <span {...stylex.props(styles.sideButton)}>
              <Button
                aria-label="Forward 30 seconds"
                onClick={() => {
                  onSeek(Math.min(elapsed + 30, length));
                }}
                size="icon"
                variant="ghost"
              >
                <Icon glyph={ArrowClockwiseIcon} size={5} />
              </Button>
            </span>
          </div>
          <div {...stylex.props(styles.displayRow)}>
            <span {...stylex.props(styles.time)}>{timeLabel(elapsed)}</span>
            <div {...stylex.props(styles.display)}>
              {artworkUrl === null ? (
                <div aria-hidden {...stylex.props(styles.artwork)} />
              ) : (
                <img
                  alt=""
                  src={artworkUrl}
                  {...stylex.props(styles.artwork)}
                />
              )}
              <div {...stylex.props(styles.textBlock)}>
                <p {...stylex.props(styles.title, type.truncate)}>
                  {cue?.title ?? set.title}
                </p>
                <p {...stylex.props(styles.subtitle, type.truncate)}>
                  {cue === null ? creator : `${creator} · ${set.title}`}
                </p>
              </div>
              <div {...stylex.props(styles.progress)}>
                <Scrubber
                  label="Seek"
                  max={length}
                  onSeek={onSeek}
                  size="thin"
                  value={elapsed}
                />
              </div>
            </div>
            <span {...stylex.props(styles.time)}>{timeLabel(length)}</span>
          </div>
          <div {...stylex.props(styles.group, styles.groupRight)}>
            <Link
              aria-label="Listening Queue"
              to="/queue"
              {...stylex.props(
                buttonLook({ size: "icon", variant: "ghost" }),
                layout.focusOutline
              )}
            >
              <Icon glyph={QueueIcon} size={5} />
            </Link>
            <AudioPlayerMuteButton />
            <AudioPlayerVolumeRange />
          </div>
        </div>
      </AudioPlayer>
    </section>
  );
};
