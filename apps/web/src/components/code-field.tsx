import { codeFromText } from "@orbis/contracts";
import type { CodeFormat } from "@orbis/contracts";
import * as stylex from "@stylexjs/stylex";
import { OTPInputContext } from "input-otp";
import { useRef, useState } from "react";
import { flushSync } from "react-dom";

import { Button } from "@/components/ui/button";
import {
  InputOTP,
  InputOTPGroup,
  InputOTPSlot,
} from "@/components/ui/input-otp";
import { detach } from "@/lib/detach";
import { useCopy } from "@/lib/use-copy";
import { layout } from "@/styles/layout";
import { type } from "@/styles/type";

/** Each group's slot indexes, such as `[[0, 1, 2, 3], [4, 5, 6, 7]]` for `[4, 4]`. */
const slotGroups = (format: CodeFormat) =>
  format.groups.map((size, group) => {
    const start = format.groups
      .slice(0, group)
      .reduce((sum, each) => sum + each, 0);

    return Array.from({ length: size }, (_, offset) => start + offset);
  });

const groupStyles = stylex.create({
  group: { flexGrow: 1, minWidth: 0 },
});

const styles = stylex.create({
  shown: { alignItems: "center" },
});

const Slots = ({
  format,
  size,
}: {
  readonly format: CodeFormat;
  readonly size: "field" | "shown";
}) =>
  slotGroups(format).map((indexes) => (
    <InputOTPGroup key={indexes[0]} xstyle={groupStyles.group}>
      {indexes.map((index) => (
        <InputOTPSlot index={index} key={index} size={size} />
      ))}
    </InputOTPGroup>
  ));

/**
 * Types a code into one slot per character. Characters outside the format's
 * alphabet never enter, lower case becomes capitals, and a pasted `abcd-efgh`
 * or link fills every slot, even when the slots already hold a code.
 * `onComplete` runs when the last slot fills or a whole new code is pasted.
 * `initialCode` fills the slots when the field first appears.
 */
export const CodeField = ({
  format,
  id,
  initialCode = "",
  label,
  name,
  onComplete,
}: {
  readonly format: CodeFormat;
  readonly id: string;
  readonly initialCode?: string | undefined;
  readonly label: string;
  readonly name: string;
  readonly onComplete: () => void;
}) => {
  const [code, setCode] = useState(() => codeFromText(format, initialCode));
  // input-otp pastes at the selection, which is the last slot of a full field,
  // so a whole pasted code is kept here and replaces the field.
  const pastedCode = useRef<string | null>(null);

  const change = (text: string) => {
    const next = pastedCode.current ?? codeFromText(format, text);
    pastedCode.current = null;

    if (next === code) {
      return;
    }

    // The form reads the hidden input, so it must hold the code before submit.
    flushSync(() => {
      setCode(next);
    });

    if (next.length === format.length) {
      onComplete();
    }
  };

  return (
    <InputOTP
      aria-label={label}
      autoCapitalize="characters"
      id={id}
      inputMode={/^\d+$/u.test(format.alphabet) ? "numeric" : "text"}
      maxLength={format.length}
      name={name}
      onChange={change}
      pasteTransformer={(text) => {
        const pasted = codeFromText(format, text);
        pastedCode.current = pasted.length === format.length ? pasted : null;

        return pasted;
      }}
      pattern={`^[${format.alphabet}${format.alphabet.toLowerCase()}]*$`}
      value={code}
    >
      <Slots format={format} size="field" />
    </InputOTP>
  );
};

/**
 * A code to read from across a table, in the slots `CodeField` types it into,
 * with a button that copies it. Screen readers hear it one character at a time.
 */
export const ShownCode = ({
  code,
  copyLabel,
  format,
  label,
}: {
  readonly code: string;
  readonly copyLabel: string;
  readonly format: CodeFormat;
  readonly label: string;
}) => {
  const { copy, copyText } = useCopy(code);
  const characters = code.split("");

  const spoken = slotGroups(format)
    .map((indexes) => indexes.map((index) => characters[index]).join(" "))
    .join(", ");

  return (
    <div {...stylex.props(layout.stack3, styles.shown)}>
      <div aria-label={label} role="status">
        <span {...stylex.props(layout.srOnly)}>{spoken}</span>
        <OTPInputContext.Provider
          value={{
            isFocused: false,
            isHovering: false,
            slots: characters.map((char) => ({
              char,
              hasFakeCaret: false,
              isActive: false,
              placeholderChar: null,
            })),
          }}
        >
          <div aria-hidden="true" {...stylex.props(layout.rowCenter2)}>
            <Slots format={format} size="shown" />
          </div>
        </OTPInputContext.Provider>
      </div>
      <Button onClick={detach(copyText)} size="sm" variant="outline">
        {copy === "copied" ? "Copied" : copyLabel}
      </Button>
      {copy === "failed" ? (
        <p {...stylex.props(type.error, type.sm)} role="alert">
          Could not copy the code. Type it instead.
        </p>
      ) : null}
    </div>
  );
};
