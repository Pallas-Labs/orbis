import type { SetId } from "@orbis/contracts";
import * as stylex from "@stylexjs/stylex";
import { useState } from "react";

import { Problem } from "@/components/problem";
import type { Cue } from "@/components/set-page/cues";
import { cueLines } from "@/components/set-page/cues";
import { Button } from "@/components/ui/button";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { field } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { detach } from "@/lib/detach";
import { problemFor } from "@/lib/orbis";
import type { ApiResult, Credentials } from "@/lib/orbis";
import { timeLabel } from "@/lib/time";
import { pasteTracklist, previewTracklist } from "@/lib/tracklists";
import { layout } from "@/styles/layout";
import { colors, radii, space, text } from "@/styles/tokens.stylex";
import { type } from "@/styles/type";

// The service's limit on pasted text (PasteTracklistPayload).
const MAX_TEXT = 100_000;

const styles = stylex.create({
  cue: { display: "flex", gap: space[3] },
  cues: {
    borderColor: colors.border,
    borderRadius: radii.xl,
    borderStyle: "solid",
    borderWidth: space.px,
    display: "flex",
    flexDirection: "column",
    gap: space[1],
    maxHeight: "50dvh",
    overflowY: "auto",
    paddingBlock: space[2],
    paddingInline: space[3],
  },
  text: {
    borderRadius: radii.xl,
    fontFamily: "inherit",
    // An iPhone zooms into a field whose text is under 16px, as `Input` avoids too.
    fontSize: { "@media (min-width: 48rem)": text.sm, default: text.base },
    height: "50dvh",
    lineHeight: {
      "@media (min-width: 48rem)": text.smLeading,
      default: text.baseLeading,
    },
    paddingBlock: space[2],
    paddingInline: space[3],
    resize: "vertical",
  },
  time: {
    color: colors.mutedForeground,
    flexShrink: 0,
    fontVariantNumeric: "tabular-nums",
    textAlign: "end",
    width: space[16],
  },
});

const CuePreview = ({ cues }: { readonly cues: readonly Cue[] }) => (
  <ol aria-label="Preview" {...stylex.props(styles.cues, type.sm)}>
    {cues.map((cue) => (
      <li key={cue.position} {...stylex.props(styles.cue)}>
        <span {...stylex.props(styles.time)}>
          {cue.startSeconds === null ? "" : timeLabel(cue.startSeconds)}
        </span>
        <span {...stylex.props(layout.fill)}>
          {cue.artist === "" ? cue.title : `${cue.artist} – ${cue.title}`}
        </span>
      </li>
    ))}
  </ol>
);

/**
 * The Host pastes a Set's Tracklist, one Cue per line, previews the Cues the service reads,
 * then saves them. Versos never replaces a pasted Tracklist (ADR 0017).
 */
export const PasteTracklistDialog = ({
  credentials,
  cues,
  onClose,
  setId,
  title,
}: {
  readonly credentials: Credentials;
  readonly cues: readonly Cue[];
  readonly onClose: () => void;
  readonly setId: SetId;
  readonly title: string;
}) => {
  const [value, setValue] = useState(() => cueLines(cues));
  const [preview, setPreview] = useState<readonly Cue[] | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [pending, setPending] = useState(false);

  const send = async <A,>(
    call: () => Promise<ApiResult<A>>,
    then: (value: A) => void
  ) => {
    setPending(true);

    try {
      const result = await call();

      if (result.ok) {
        setProblem(null);
        then(result.value);
      } else {
        setProblem(problemFor(result));
      }
    } finally {
      setPending(false);
    }
  };

  const showPreview = async () => {
    await send(
      async () => await previewTracklist(credentials, setId, value),
      (tracklist) => {
        setPreview(tracklist.cues);
      }
    );
  };

  const save = async () => {
    await send(
      async () => await pasteTracklist(credentials, setId, value),
      onClose
    );
  };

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
          <DialogTitle>Paste Tracklist for {title}</DialogTitle>
          <DialogDescription>
            One track per line: a start time if you have one, then Artist -
            Title.
          </DialogDescription>
        </DialogHeader>
        {preview === null ? (
          <div {...stylex.props(layout.stack2)}>
            <Label htmlFor="paste-tracklist-text">Tracklist</Label>
            <textarea
              id="paste-tracklist-text"
              maxLength={MAX_TEXT}
              onChange={(event) => {
                setValue(event.target.value);
                setProblem(null);
              }}
              placeholder="0:00 Artist - Title"
              spellCheck={false}
              value={value}
              {...stylex.props(field.base, styles.text)}
            />
          </div>
        ) : (
          <CuePreview cues={preview} />
        )}
        <Problem message={problem} />
        <DialogFooter>
          {preview === null ? (
            <Button
              disabled={pending}
              key="preview"
              onClick={detach(showPreview)}
            >
              Preview
            </Button>
          ) : (
            <>
              <Button
                disabled={pending}
                key="edit"
                onClick={() => {
                  setPreview(null);
                }}
                variant="outline"
              >
                Edit
              </Button>
              <Button disabled={pending} onClick={detach(save)}>
                Save
              </Button>
            </>
          )}
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
};
