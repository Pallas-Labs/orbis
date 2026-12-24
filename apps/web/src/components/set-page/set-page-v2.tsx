import type { SetAnalysis } from "@orbis/contracts";
import { isDownloadInFlight } from "@orbis/contracts";
import {
  CaretLeftIcon,
  CaretRightIcon,
  ChartBarIcon,
  DotsThreeIcon,
  ExportIcon,
  ListPlusIcon,
  PauseIcon,
  PlayIcon,
  SkipBackIcon,
  TagIcon,
} from "@phosphor-icons/react";
import * as stylex from "@stylexjs/stylex";
import { Link, useNavigate, useRouter } from "@tanstack/react-router";
import { useEffect, useState } from "react";
import type { ReactNode } from "react";

import { AddToPlaylistDialog } from "@/components/library/add-to-playlist-dialog";
import {
  SOURCE_LABELS,
  TextDialog,
  duration,
} from "@/components/library/set-row";
import { useDownloadProgress } from "@/components/library/use-download-progress";
import { usePlayer } from "@/components/player/player";
import { Problem } from "@/components/problem";
import { AboutThisSet } from "@/components/set-page/about-this-set";
import type { Cue } from "@/components/set-page/cues";
import { currentCue } from "@/components/set-page/cues";
import { PasteTracklistDialog } from "@/components/set-page/paste-tracklist-dialog";
import { Scrubber } from "@/components/set-page/scrubber";
import {
  AlertDialog,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { Button, buttonLook } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { Icon } from "@/components/ui/icon";
import { formatDate, formatDay } from "@/lib/dates";
import { detach } from "@/lib/detach";
import {
  removeSet,
  renameSet,
  requestDownload,
  updateTags,
} from "@/lib/library";
import type { SavedSet } from "@/lib/library";
import { FAILURE_MESSAGES } from "@/lib/orbis";
import type { ApiResult, Credentials } from "@/lib/orbis";
import type { Playlist } from "@/lib/playlists";
import { parseTags } from "@/lib/tags";
import { timeLabel } from "@/lib/time";
import { retryTracklist } from "@/lib/tracklists";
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

const WIDE = "@media (min-width: 40rem)";
const RAIL = 4;

/** How long an open page waits before it reads a pending Tracklist again. Each wait is double. */
const FIRST_WAIT_MS = 2000;

const LONGEST_WAIT_MS = 30_000;

const styles = stylex.create({
  art: {
    aspectRatio: "16 / 9",
    backgroundColor: colors.muted,
    borderRadius: { [WIDE]: radii.xl2, default: 0 },
    boxShadow: { [WIDE]: shadows.md, default: null },
    display: "block",
    objectFit: "cover",
    width: "100%",
  },
  artArea: {
    gridColumnEnd: "art",
    gridColumnStart: "art",
    gridRowEnd: "art",
    gridRowStart: "art",
    marginInline: { [WIDE]: 0, default: `calc(-1 * ${space[4]})` },
    marginTop: { [WIDE]: 0, default: `calc(-1 * ${space[4]})` },
    position: "relative",
  },
  // At the narrow width the artwork fades into the page under the heading.
  artFade: {
    backgroundImage: `linear-gradient(to bottom, transparent, ${colors.background})`,
    bottom: 0,
    display: { [WIDE]: "none", default: "block" },
    height: space[16],
    insetInline: 0,
    pointerEvents: "none",
    position: "absolute",
  },
  back: {
    alignItems: "center",
    color: colors.mutedForeground,
    display: { [WIDE]: "inline-flex", default: "none" },
    fontSize: text.sm,
    gap: space[0.5],
    lineHeight: text.smLeading,
    width: "fit-content",
  },
  block: { display: "block" },
  card: {
    color: "inherit",
    display: "flex",
    flexDirection: "column",
    gap: space[0.5],
    minWidth: 0,
  },
  cardArt: {
    borderRadius: radii.lg,
    boxShadow: null,
    marginBottom: space[1.5],
  },
  chip: {
    alignItems: "center",
    backgroundColor: colors.muted,
    borderRadius: radii.full,
    color: colors.foreground,
    display: "inline-flex",
    fontSize: text.sm,
    fontWeight: weights.medium,
    gap: space[0.5],
    lineHeight: text.smLeading,
    paddingInlineEnd: space[1],
    paddingInlineStart: space[2.5],
  },
  controls: {
    alignItems: "center",
    display: "flex",
    gap: space[2],
    gridColumnEnd: "controls",
    gridColumnStart: "controls",
    gridRowEnd: "controls",
    gridRowStart: "controls",
  },
  creator: {
    color: colors.primary,
    fontSize: text.lg,
    lineHeight: text.lgLeading,
    width: "fit-content",
  },
  cue: {
    alignItems: "center",
    borderRadius: radii.lg,
    display: "flex",
    gap: space[3],
    minHeight: space[12],
    paddingBlock: space[1],
    paddingInline: space[2],
    textAlign: "start",
    width: "100%",
  },
  cueArt: {
    alignItems: "center",
    backgroundColor: colors.muted,
    borderRadius: radii.sm,
    color: colors.primary,
    display: "flex",
    flexShrink: 0,
    height: space[11],
    justifyContent: "center",
    objectFit: "cover",
    width: space[11],
  },
  cueArtCurrent: { backgroundColor: colors.background },
  cueButton: {
    backgroundColor: {
      ":hover": { "@media (hover: hover)": colors.accent, default: null },
      default: null,
    },
    boxShadow: {
      ":focus-visible": `0 0 0 3px ${colors.focusHalo}`,
      default: null,
    },
    outlineStyle: "none",
  },
  cueCurrent: { backgroundColor: colors.muted },
  cueTime: {
    color: colors.mutedForeground,
    flexShrink: 0,
    fontSize: text.sm,
    fontVariantNumeric: "tabular-nums",
    lineHeight: text.smLeading,
    textAlign: "end",
    width: space[12],
  },
  cueTimeCurrent: { color: colors.primary, fontWeight: weights.medium },
  cues: {
    display: "flex",
    flexDirection: "column",
    gap: space[1],
    marginInline: `calc(-1 * ${space[2]})`,
  },
  facts: {
    borderTopColor: colors.border,
    borderTopStyle: "solid",
    borderTopWidth: space.px,
    color: colors.mutedForeground,
    fontSize: text.sm,
    lineHeight: text.smLeading,
    paddingTop: space[4],
  },
  // A round tool over the artwork at the narrow width.
  glass: {
    backdropFilter: filters.glass,
    backgroundColor: colors.glassFill,
    color: colors.foreground,
  },
  go: {
    flexGrow: { [WIDE]: 0, default: 1 },
    fontSize: { [WIDE]: text.sm, default: text.base },
    fontWeight: weights.semibold,
    gap: space[2],
    height: { [WIDE]: space[10], default: space[12] },
    minWidth: { [WIDE]: space[32], default: 0 },
    paddingInline: space[5],
  },
  header: {
    alignItems: "center",
    columnGap: space[6],
    display: "grid",
    gridTemplateAreas: {
      [WIDE]: '"art info" "art controls" "scrub scrub"',
      default: '"art" "info" "scrub" "controls"',
    },
    gridTemplateColumns: {
      [WIDE]: `calc(${space[80]} - ${space[8]}) 1fr`,
      default: "1fr",
    },
    rowGap: { [WIDE]: space[4], default: space[3] },
  },
  heading: {
    fontSize: { [WIDE]: text.xl3, default: text.xl2 },
    fontWeight: weights.semibold,
    letterSpacing: text.tight,
    lineHeight: { [WIDE]: text.xl3Leading, default: text.xl2Leading },
    textWrap: "balance",
  },
  info: {
    alignItems: { [WIDE]: "flex-start", default: "center" },
    alignSelf: { [WIDE]: "end", default: null },
    display: "flex",
    flexDirection: "column",
    gap: space[0.5],
    gridColumnEnd: "info",
    gridColumnStart: "info",
    gridRowEnd: "info",
    gridRowStart: "info",
    minWidth: 0,
    textAlign: { [WIDE]: "start", default: "center" },
  },
  linkButton: {
    color: colors.primary,
    fontSize: text.sm,
    fontWeight: weights.medium,
    lineHeight: text.smLeading,
  },
  main: {
    display: "flex",
    flexDirection: "column",
    gap: space[8],
    marginInline: "auto",
    maxWidth: widths.xl3,
    paddingBottom: space[12],
    paddingInline: { [WIDE]: space[6], default: space[4] },
    paddingTop: { [WIDE]: space[6], default: space[4] },
    width: "100%",
  },
  // Over the artwork at the narrow width: Library, then Tags, Share and More.
  overlay: {
    display: { [WIDE]: "none", default: "flex" },
    gap: space[2],
    insetBlockStart: space[3],
    insetInline: space[4],
    position: "absolute",
  },
  progress: {
    backgroundColor: colors.muted,
    borderRadius: radii.full,
    height: space[0.5],
    marginTop: space[2],
    overflow: "hidden",
  },
  progressFill: { backgroundColor: colors.primary, height: "100%" },
  rail: {
    display: { [WIDE]: "grid", default: "flex" },
    gap: { [WIDE]: space[4], default: space[3] },
    gridTemplateColumns: { [WIDE]: `repeat(${RAIL}, 1fr)`, default: null },
    marginInlineEnd: { [WIDE]: 0, default: `calc(-1 * ${space[4]})` },
    overflowX: { [WIDE]: "visible", default: "auto" },
  },
  railItem: {
    flexShrink: 0,
    width: { [WIDE]: "auto", default: `calc(${space[36]} + ${space[2]})` },
  },
  scrub: {
    gridColumnEnd: "scrub",
    gridColumnStart: "scrub",
    gridRowEnd: "scrub",
    gridRowStart: "scrub",
    marginTop: space[2],
  },
  section: { display: "flex", flexDirection: "column", gap: space[3] },
  sectionHead: {
    alignItems: "baseline",
    display: "flex",
    justifyContent: "space-between",
  },
  sectionTitle: {
    fontSize: text.xl,
    fontWeight: weights.semibold,
    lineHeight: text.xlLeading,
  },
  source: {
    alignItems: "center",
    color: colors.mutedForeground,
    display: "flex",
    flexWrap: "wrap",
    fontSize: text.sm,
    fontWeight: weights.medium,
    gap: space[1.5],
    justifyContent: { [WIDE]: "flex-start", default: "center" },
    lineHeight: text.smLeading,
    marginTop: space[1],
  },
  spacer: { flexGrow: 1 },
  tag: {
    backgroundColor: colors.muted,
    borderRadius: radii.full,
    fontSize: text.sm,
    fontWeight: weights.medium,
    lineHeight: text.smLeading,
    paddingBlock: space[1],
    paddingInline: space[2.5],
  },
  tags: {
    alignItems: "center",
    display: "flex",
    flexWrap: "wrap",
    gap: space[2],
  },
  times: {
    color: colors.mutedForeground,
    display: "flex",
    fontSize: text.xs,
    fontVariantNumeric: "tabular-nums",
    justifyContent: "space-between",
    lineHeight: text.xsLeading,
    marginTop: space[2],
  },
  tool: {
    backgroundColor: {
      ":hover": {
        "@media (hover: hover)": `color-mix(in oklch, ${colors.muted}, ${colors.foreground} 6%)`,
        default: null,
      },
      ":is([aria-expanded=true])": `color-mix(in oklch, ${colors.muted}, ${colors.foreground} 6%)`,
      default: colors.muted,
    },
    color: colors.foreground,
    height: { [WIDE]: space[10], default: space[12] },
    width: { [WIDE]: space[10], default: space[12] },
  },
  toolSmall: { height: space[10], width: space[10] },
  // Tags, Share and More sit at the right of the controls above the narrow width.
  wideTools: { display: { [WIDE]: "contents", default: "none" } },
});

const dynamic = stylex.create({
  width: (fraction: string) => ({ width: fraction }),
});

type Dialogs = "about" | "paste" | "playlists" | "remove" | "rename" | "tags";

type TracklistResult = ApiResult<{
  readonly cues: readonly Cue[];
  readonly state: SavedSet["tracklistState"];
}>;

/** The line under the creator: source, length and release year. */
const sourceLine = (set: SavedSet): string =>
  [
    SOURCE_LABELS[set.source],
    duration(set.durationSeconds),
    set.releasedAt === null
      ? null
      : String(new Date(set.releasedAt).getUTCFullYear()),
  ]
    .filter((part) => part !== null)
    .join(" · ");

/** The creator's other Sets in the Library, matched by creator id, else by name. */
const moreFrom = (set: SavedSet, sets: readonly SavedSet[]): SavedSet[] =>
  sets.filter(
    (other) =>
      other.id !== set.id &&
      (set.creatorId === null
        ? set.creator !== null && other.creator === set.creator
        : other.creatorId === set.creatorId)
  );

const Artwork = ({
  url,
  xstyle,
}: {
  readonly url: string | null;
  readonly xstyle?: stylex.StyleXStyles;
}) =>
  url === null || url === "" ? (
    <div aria-hidden {...stylex.props(styles.art, xstyle)} />
  ) : (
    <img alt="" src={url} {...stylex.props(styles.art, xstyle)} />
  );

/** The look of a round tool button: muted, or frosted glass over the artwork. */
const toolLook = (glass: boolean) =>
  [
    buttonLook({ size: "icon", variant: "ghost" }),
    styles.tool,
    glass && styles.toolSmall,
    glass && styles.glass,
  ] as const;

/** A round tool button; `label` names it for screen readers and as its tooltip. */
const ToolButton = ({
  glass = false,
  glyph,
  label,
  onClick,
}: {
  readonly glass?: boolean;
  readonly glyph: typeof TagIcon;
  readonly label: string;
  readonly onClick: () => void;
}) => (
  <button
    aria-label={label}
    onClick={onClick}
    title={label}
    type="button"
    {...stylex.props(toolLook(glass))}
  >
    <Icon glyph={glyph} size={5} weight={glass ? "bold" : "fill"} />
  </button>
);

const ShareMenu = ({
  glass = false,
  onCopy,
  set,
}: {
  readonly glass?: boolean;
  readonly onCopy: (link: string, url: string) => Promise<void>;
  readonly set: SavedSet;
}) => {
  const sourceLink = `${SOURCE_LABELS[set.source]} link`;

  return (
    <DropdownMenu>
      <DropdownMenuTrigger
        render={
          <button
            aria-label="Share"
            title="Share"
            type="button"
            {...stylex.props(toolLook(glass))}
          />
        }
      >
        <Icon glyph={ExportIcon} size={5} weight="bold" />
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end">
        <DropdownMenuItem
          onClick={detach(async () => {
            await onCopy("Orbis link", `${window.location.origin}/s/${set.id}`);
          })}
        >
          Copy Orbis link
        </DropdownMenuItem>
        <DropdownMenuItem
          onClick={detach(async () => {
            await onCopy(sourceLink, set.url);
          })}
        >
          Copy {sourceLink}
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  );
};

const MoreMenu = ({
  canPaste,
  glass = false,
  hasCues,
  onFindTracklist,
  onOpen,
  refreshing,
}: {
  readonly canPaste: boolean;
  readonly glass?: boolean;
  readonly hasCues: boolean;
  readonly onFindTracklist: () => void;
  readonly onOpen: (dialog: Dialogs) => void;
  readonly refreshing: boolean;
}) => (
  <DropdownMenu>
    <DropdownMenuTrigger
      render={
        <button
          aria-label="More"
          title="More"
          type="button"
          {...stylex.props(toolLook(glass))}
        />
      }
    >
      <Icon glyph={DotsThreeIcon} size={5} weight="bold" />
    </DropdownMenuTrigger>
    <DropdownMenuContent align="end">
      <DropdownMenuItem
        onClick={() => {
          onOpen("rename");
        }}
      >
        Rename…
      </DropdownMenuItem>
      <DropdownMenuItem
        onClick={() => {
          onOpen("playlists");
        }}
      >
        Add to Playlist…
      </DropdownMenuItem>
      <DropdownMenuItem disabled={refreshing} onClick={onFindTracklist}>
        {hasCues ? "Refresh Tracklist" : "Find Tracklist"}
      </DropdownMenuItem>
      {canPaste ? (
        <DropdownMenuItem
          onClick={() => {
            onOpen("paste");
          }}
        >
          Paste Tracklist…
        </DropdownMenuItem>
      ) : null}
      <DropdownMenuSeparator />
      <DropdownMenuItem
        onClick={() => {
          onOpen("remove");
        }}
        variant="destructive"
      >
        Remove…
      </DropdownMenuItem>
    </DropdownMenuContent>
  </DropdownMenu>
);

const SectionHead = ({
  action,
  id,
  title,
}: {
  readonly action?: ReactNode;
  readonly id: string;
  readonly title: string;
}) => (
  <div {...stylex.props(styles.sectionHead)}>
    <h2 id={id} {...stylex.props(styles.sectionTitle)}>
      {title}
    </h2>
    {action}
  </div>
);

const CueArt = ({
  cue,
  isCurrent,
}: {
  readonly cue: Cue;
  readonly isCurrent: boolean;
}) => {
  if (isCurrent) {
    return (
      <span aria-hidden {...stylex.props(styles.cueArt, styles.cueArtCurrent)}>
        <Icon glyph={ChartBarIcon} size={5} weight="fill" />
      </span>
    );
  }

  if (cue.artworkUrl !== null && cue.artworkUrl !== "") {
    return <img alt="" src={cue.artworkUrl} {...stylex.props(styles.cueArt)} />;
  }

  return <span aria-hidden {...stylex.props(styles.cueArt)} />;
};

const CueList = ({
  cues,
  currentPosition,
  onSeek,
}: {
  readonly cues: readonly Cue[];
  readonly currentPosition: number | null;
  readonly onSeek: ((seconds: number) => void) | undefined;
}) => (
  <ol aria-label="Tracklist" {...stylex.props(styles.cues)}>
    {cues.map((cue) => {
      const isCurrent = cue.position === currentPosition;
      const { startSeconds } = cue;

      const details = (
        <>
          <span
            {...stylex.props(
              styles.cueTime,
              isCurrent && styles.cueTimeCurrent
            )}
          >
            {startSeconds === null ? "--:--" : timeLabel(startSeconds)}
          </span>
          <CueArt cue={cue} isCurrent={isCurrent} />
          <span {...stylex.props(layout.fill)}>
            <span
              {...stylex.props(
                styles.block,
                type.truncate,
                isCurrent && type.medium
              )}
            >
              {cue.title}
            </span>
            {cue.artist === "" ? null : (
              <span
                {...stylex.props(
                  styles.block,
                  type.truncate,
                  type.sm,
                  type.muted
                )}
              >
                {cue.artist}
              </span>
            )}
          </span>
        </>
      );

      return (
        <li key={cue.position}>
          {startSeconds === null || onSeek === undefined ? (
            <div
              aria-current={isCurrent ? "true" : undefined}
              {...stylex.props(styles.cue, isCurrent && styles.cueCurrent)}
            >
              {details}
            </div>
          ) : (
            <button
              aria-current={isCurrent ? "true" : undefined}
              aria-label={[
                cue.title,
                cue.artist,
                `starts at ${timeLabel(startSeconds)}`,
              ]
                .filter((part) => part !== "")
                .join(", ")}
              onClick={() => {
                onSeek(startSeconds);
              }}
              type="button"
              {...stylex.props(
                styles.cue,
                styles.cueButton,
                isCurrent && styles.cueCurrent
              )}
            >
              {details}
            </button>
          )}
        </li>
      );
    })}
  </ol>
);

const SetCard = ({ set }: { readonly set: SavedSet }) => {
  const played =
    set.durationSeconds === null || set.playbackPositionSeconds <= 0
      ? null
      : Math.min(set.playbackPositionSeconds / set.durationSeconds, 1);

  return (
    <li {...stylex.props(styles.railItem)}>
      <Link
        params={{ id: set.id }}
        to="/sets/$id"
        {...stylex.props(styles.card, layout.focusOutline)}
      >
        <Artwork url={set.artworkUrl} xstyle={styles.cardArt} />
        <span {...stylex.props(type.sm, type.medium, type.truncate)}>
          {set.title}
        </span>
        <span {...stylex.props(type.xs, type.muted)}>
          {duration(set.durationSeconds) ?? SOURCE_LABELS[set.source]}
        </span>
        {played === null ? null : (
          <span
            aria-label={`${Math.round(played * 100)}% played`}
            role="img"
            {...stylex.props(styles.progress)}
          >
            <span
              {...stylex.props(
                styles.block,
                styles.progressFill,
                dynamic.width(`${played * 100}%`)
              )}
            />
          </span>
        )}
      </Link>
    </li>
  );
};

/** Play or Pause for kept audio; otherwise what the Set needs before it can play. */
const PrimaryAction = ({
  onKeep,
  onPlay,
  progress,
  set,
  sounding,
}: {
  readonly onKeep: () => void;
  readonly onPlay: () => void;
  readonly progress: number | undefined;
  readonly set: SavedSet;
  readonly sounding: boolean;
}) => {
  if (set.source === "apple-music") {
    // Web cannot play Apple Music (ADR 0021), and Orbis never keeps its audio.
    return (
      <a
        href={set.url}
        rel="noreferrer"
        target="_blank"
        {...stylex.props(buttonLook(), styles.go)}
      >
        Open in Apple Music
      </a>
    );
  }

  if (set.downloadState === "ready") {
    return (
      <button
        onClick={onPlay}
        type="button"
        {...stylex.props(buttonLook(), styles.go)}
      >
        <Icon glyph={sounding ? PauseIcon : PlayIcon} size={4} weight="fill" />
        {sounding ? "Pause" : "Play"}
      </button>
    );
  }

  if (isDownloadInFlight(set.downloadState)) {
    return (
      <p {...stylex.props(type.sm, type.muted)} role="status">
        {progress === undefined
          ? "Keeping audio…"
          : `Keeping audio ${Math.round(progress * 100)}%`}
      </p>
    );
  }

  return (
    <Button onClick={onKeep} variant="outline">
      Keep audio to play
    </Button>
  );
};

/** The Tracklist when it has Cues, a load failure, or the search while it runs; else nothing. */
const TracklistSection = ({
  currentPosition,
  onRetry,
  onSeek,
  tracklist,
}: {
  readonly currentPosition: number | null;
  readonly onRetry: () => void;
  readonly onSeek: ((seconds: number) => void) | undefined;
  readonly tracklist: TracklistResult;
}) => {
  if (!tracklist.ok) {
    return (
      <div {...stylex.props(layout.rowCenter3)}>
        <p role="alert">{FAILURE_MESSAGES[tracklist.failure]}</p>
        <Button onClick={onRetry} size="sm" variant="outline">
          Try again
        </Button>
      </div>
    );
  }

  const { cues, state } = tracklist.value;

  const finding =
    state === "pending" ? (
      <p role="status" {...stylex.props(type.sm, type.muted)}>
        Finding tracklist…
      </p>
    ) : null;

  if (cues.length === 0) {
    return finding;
  }

  return (
    <section
      aria-labelledby="tracklist-heading"
      {...stylex.props(styles.section)}
    >
      <SectionHead id="tracklist-heading" title="Tracklist" />
      {finding}
      <CueList cues={cues} currentPosition={currentPosition} onSeek={onSeek} />
    </section>
  );
};

const MoreFrom = ({
  creator,
  sets,
}: {
  readonly creator: string;
  readonly sets: readonly SavedSet[];
}) =>
  sets.length === 0 ? null : (
    <section aria-labelledby="more-heading" {...stylex.props(styles.section)}>
      <SectionHead
        action={
          <Link
            search={{ q: creator }}
            to="/"
            {...stylex.props(styles.linkButton, layout.focusOutline)}
          >
            See All
          </Link>
        }
        id="more-heading"
        title={`More from ${creator}`}
      />
      <ul {...stylex.props(styles.rail)}>
        {sets.slice(0, RAIL).map((other) => (
          <SetCard key={other.id} set={other} />
        ))}
      </ul>
    </section>
  );

const Tags = ({
  onEdit,
  tags,
}: {
  readonly onEdit: () => void;
  readonly tags: readonly string[];
}) =>
  tags.length === 0 ? null : (
    <section aria-labelledby="tags-heading" {...stylex.props(styles.section)}>
      <SectionHead id="tags-heading" title="Tags" />
      <ul {...stylex.props(styles.tags)}>
        {tags.map((tag) => (
          <li key={tag} {...stylex.props(styles.tag)}>
            {tag}
          </li>
        ))}
        <li>
          <button
            onClick={onEdit}
            type="button"
            {...stylex.props(styles.linkButton, layout.focusOutline)}
          >
            Edit Tags
          </button>
        </li>
      </ul>
    </section>
  );

/** The facts under the page: release date, date added and Listens. */
const Facts = ({ set }: { readonly set: SavedSet }) => {
  const listens = [
    `${set.listenCount} ${set.listenCount === 1 ? "listen" : "listens"}`,
    set.lastListenedAt === null
      ? null
      : `last ${formatDate(set.lastListenedAt)}`,
  ]
    .filter((part) => part !== null)
    .join(" · ");

  return (
    <div {...stylex.props(styles.facts)}>
      {set.releasedAt === null ? null : <p>{formatDay(set.releasedAt)}</p>}
      <p>Added to Library {formatDate(set.createdAt)}</p>
      {set.listenCount === 0 ? null : <p>{listens}</p>}
    </div>
  );
};

/** Rename, Tags, Add to Playlist and Remove, as the Library row menu offers them. */
const SetDialogs = ({
  credentials,
  cues,
  dialog,
  onClose,
  onRemove,
  playlists,
  set,
  setDialog,
}: {
  readonly credentials: Credentials;
  readonly cues: readonly Cue[];
  readonly dialog: Dialogs | null;
  readonly onClose: () => void;
  readonly onRemove: () => void;
  readonly playlists: readonly Playlist[];
  readonly set: SavedSet;
  readonly setDialog: (dialog: Dialogs | null) => void;
}) => (
  <>
    {dialog === "rename" ? (
      <TextDialog
        label="Title"
        onClose={onClose}
        onSave={async (value) =>
          await renameSet(credentials, set.id, value.trim())
        }
        title={`Rename ${set.title}`}
        value={set.title}
      />
    ) : null}
    {dialog === "tags" ? (
      <TextDialog
        label="Tags, separated by commas"
        onClose={onClose}
        onSave={async (value) =>
          await updateTags(credentials, set.id, parseTags(value))
        }
        title={`Tags for ${set.title}`}
        value={set.tags.join(", ")}
      />
    ) : null}
    {dialog === "paste" ? (
      <PasteTracklistDialog
        credentials={credentials}
        cues={cues}
        onClose={onClose}
        setId={set.id}
        title={set.title}
      />
    ) : null}
    {dialog === "playlists" ? (
      <AddToPlaylistDialog
        credentials={credentials}
        onClose={onClose}
        playlists={playlists}
        set={set}
      />
    ) : null}
    <AlertDialog
      onOpenChange={(open) => {
        setDialog(open ? "remove" : null);
      }}
      open={dialog === "remove"}
    >
      <AlertDialogContent>
        <AlertDialogHeader>
          <AlertDialogTitle>Remove {set.title}?</AlertDialogTitle>
          <AlertDialogDescription>
            It leaves your Library. Other People who saved it keep it.
          </AlertDialogDescription>
        </AlertDialogHeader>
        <AlertDialogFooter>
          <AlertDialogCancel>Keep</AlertDialogCancel>
          <Button onClick={onRemove} variant="destructive">
            Remove
          </Button>
        </AlertDialogFooter>
      </AlertDialogContent>
    </AlertDialog>
  </>
);

/**
 * The page's seek bar, with time played and time left. It moves the audio only while this Set
 * is the one loaded; otherwise it shows the saved place.
 */
const SetScrubber = ({ set }: { readonly set: SavedSet }) => {
  const player = usePlayer();
  const loaded = player.playing?.set.id === set.id;
  const position = loaded ? player.elapsed : set.playbackPositionSeconds;
  const length = (loaded ? player.duration : null) ?? set.durationSeconds ?? 0;

  return (
    <div {...stylex.props(styles.scrub)}>
      <Scrubber
        disabled={!loaded}
        label="Seek"
        max={length}
        onSeek={player.seek}
        value={position}
      />
      <div {...stylex.props(styles.times)}>
        <span>{timeLabel(position)}</span>
        <span>{timeLabel(Math.max(length - position, 0))} left</span>
      </div>
    </div>
  );
};

/** The tempo chip: a measured Set's median BPM, which opens About This Set. */
const TempoChip = ({
  bpm,
  onOpen,
}: {
  readonly bpm: number | null;
  readonly onOpen: () => void;
}) =>
  bpm === null ? null : (
    <button
      aria-label={`${Math.round(bpm)} BPM, About This Set`}
      onClick={onOpen}
      type="button"
      {...stylex.props(styles.chip, layout.focusOutline)}
    >
      {Math.round(bpm)} BPM
      <Icon glyph={CaretRightIcon} size={3.5} weight="bold" />
    </button>
  );

/**
 * The Set page in the iPhone Set page v2 design (PAL-2295): the artwork with the title, creator
 * and source line, one tinted Play, the scrubber, the Tracklist with the current track marked,
 * More from the creator, the Tags and the facts. A measured Set's tempo chip opens About This
 * Set. Below 40rem the artwork runs full-bleed with Tags, Share and More over it.
 */
export const SetPageV2 = ({
  analysis,
  canPaste,
  credentials,
  playlists,
  set,
  sets,
  tracklist,
}: {
  readonly analysis: SetAnalysis | null;
  /** The Host may paste the Tracklist (behind `web-paste-tracklist`). */
  readonly canPaste: boolean;
  readonly credentials: Credentials;
  readonly playlists: readonly Playlist[];
  readonly set: SavedSet;
  readonly sets: readonly SavedSet[];
  readonly tracklist: TracklistResult;
}) => {
  const router = useRouter();
  const navigate = useNavigate();
  const player = usePlayer();
  const [problem, setProblem] = useState<string | null>(null);
  const [status, setStatus] = useState<string | null>(null);
  const [refreshing, setRefreshing] = useState(false);
  const [dialog, setDialog] = useState<Dialogs | null>(null);
  const progress = useDownloadProgress(credentials, [set]).get(set.id);
  const tracklistState = tracklist.ok ? tracklist.value.state : null;

  useEffect(() => {
    if (tracklistState !== "pending") {
      return;
    }

    let timer: number;

    const readAfter = (wait: number) => {
      timer = window.setTimeout(() => {
        void router.invalidate();
        readAfter(Math.min(wait * 2, LONGEST_WAIT_MS));
      }, wait);
    };

    readAfter(FIRST_WAIT_MS);

    return () => {
      clearTimeout(timer);
    };
  }, [router, tracklistState]);

  const loaded = player.playing?.set.id === set.id;

  const playable =
    set.downloadState === "ready" && set.source !== "apple-music";

  const cues = tracklist.ok ? tracklist.value.cues : [];
  const creator = set.creator ?? "Unknown creator";
  const artworkUrl = set.artworkLargeUrl ?? set.artworkUrl;

  const settle = async (result: ApiResult<unknown>, done?: string) => {
    setProblem(result.ok ? null : FAILURE_MESSAGES[result.failure]);
    setStatus(result.ok && done !== undefined ? done : null);

    if (result.ok) {
      await router.invalidate();
    }
  };

  const playFrom = async (seconds: number) => {
    const result = await player.playFrom(set, seconds);
    setProblem(result.ok ? null : FAILURE_MESSAGES[result.failure]);
  };

  const seekFrom = playable
    ? (seconds: number) => {
        void playFrom(seconds);
      }
    : undefined;

  const playOrPause = async () => {
    if (loaded) {
      player.toggle();

      return;
    }

    await settle(await player.play(set));
  };

  const copy = async (link: string, url: string) => {
    try {
      await navigator.clipboard.writeText(url);
      setStatus(`Copied the ${link}`);
      setProblem(null);
    } catch {
      setStatus(null);
      setProblem(`Could not copy the ${link}.`);
    }
  };

  const findTracklist = async () => {
    setRefreshing(true);

    try {
      await settle(await retryTracklist(credentials, set.id));
    } finally {
      setRefreshing(false);
    }
  };

  const close = async () => {
    setDialog(null);
    await router.invalidate();
  };

  const remove = async () => {
    setDialog(null);
    const result = await removeSet(credentials, set.id);

    if (result.ok) {
      await navigate({ to: "/" });

      return;
    }

    setProblem(FAILURE_MESSAGES[result.failure]);
  };

  const openTags = () => {
    setDialog("tags");
  };

  const menu = {
    canPaste,
    hasCues: cues.length > 0,
    onFindTracklist: detach(findTracklist),
    onOpen: setDialog,
    refreshing,
  };

  return (
    <main {...stylex.props(styles.main)}>
      <Link to="/" {...stylex.props(styles.back, layout.focusOutline)}>
        <Icon glyph={CaretLeftIcon} />
        Library
      </Link>
      <header {...stylex.props(styles.header)}>
        <div {...stylex.props(styles.artArea)}>
          <Artwork url={artworkUrl} />
          <div aria-hidden {...stylex.props(styles.artFade)} />
          <div {...stylex.props(styles.overlay)}>
            <Link aria-label="Library" to="/" {...stylex.props(toolLook(true))}>
              <Icon glyph={CaretLeftIcon} size={5} weight="bold" />
            </Link>
            <span {...stylex.props(styles.spacer)} />
            <ToolButton glass glyph={TagIcon} label="Tags" onClick={openTags} />
            <ShareMenu glass onCopy={copy} set={set} />
            <MoreMenu glass {...menu} />
          </div>
        </div>
        <div {...stylex.props(styles.info)}>
          <h1 {...stylex.props(styles.heading)}>{set.title}</h1>
          <Link
            search={{ q: creator }}
            to="/"
            {...stylex.props(styles.creator, layout.focusOutline)}
          >
            {creator}
          </Link>
          <p {...stylex.props(styles.source)}>
            <span>{sourceLine(set)}</span>
            <TempoChip
              bpm={analysis?.medianBpm ?? null}
              onOpen={() => {
                setDialog("about");
              }}
            />
          </p>
        </div>
        <div {...stylex.props(styles.controls)}>
          <PrimaryAction
            onKeep={detach(async () => {
              await settle(await requestDownload(credentials, set.id));
            })}
            onPlay={detach(playOrPause)}
            progress={progress}
            set={set}
            sounding={loaded && !player.paused}
          />
          {playable ? (
            <>
              <ToolButton
                glyph={SkipBackIcon}
                label="Play from the start"
                onClick={detach(async () => {
                  await playFrom(0);
                })}
              />
              <ToolButton
                glyph={ListPlusIcon}
                label="Play Next"
                onClick={detach(async () => {
                  await settle(
                    await player.queue(set, "next"),
                    "Added to Play Next"
                  );
                })}
              />
            </>
          ) : null}
          <span {...stylex.props(styles.wideTools)}>
            <span {...stylex.props(styles.spacer)} />
            <ToolButton glyph={TagIcon} label="Tags" onClick={openTags} />
            <ShareMenu onCopy={copy} set={set} />
            <MoreMenu {...menu} />
          </span>
        </div>
        {playable ? <SetScrubber set={set} /> : null}
      </header>
      {status === null ? null : (
        <p role="status" {...stylex.props(type.sm, type.muted)}>
          {status}
        </p>
      )}
      <Problem message={problem} />
      <TracklistSection
        currentPosition={
          loaded ? (currentCue(cues, player.elapsed)?.position ?? null) : null
        }
        onRetry={detach(async () => {
          await router.invalidate();
        })}
        onSeek={seekFrom}
        tracklist={tracklist}
      />
      <MoreFrom creator={creator} sets={moreFrom(set, sets)} />
      <Tags onEdit={openTags} tags={set.tags} />
      <Facts set={set} />
      {dialog === "about" && analysis !== null ? (
        <AboutThisSet
          analysis={analysis}
          artworkUrl={artworkUrl}
          currentSeconds={loaded ? player.elapsed : null}
          onClose={() => {
            setDialog(null);
          }}
          onPlayFrom={seekFrom}
        />
      ) : null}
      <SetDialogs
        credentials={credentials}
        cues={cues}
        dialog={dialog}
        onClose={detach(close)}
        onRemove={detach(remove)}
        playlists={playlists}
        set={set}
        setDialog={setDialog}
      />
    </main>
  );
};
