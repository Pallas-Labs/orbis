import { Data } from "effect";

/** An `agent-browser` step failed, timed out, or answered something unreadable. */
export class BrowserError extends Data.TaggedError("BrowserError")<{
  readonly step: string;
  readonly detail: string;
}> {}
