import { Data } from "effect";

/** The model endpoint failed, timed out, or answered something that is not a `PageRead`. */
export class ModelError extends Data.TaggedError("ModelError")<{
  readonly detail: string;
}> {}
