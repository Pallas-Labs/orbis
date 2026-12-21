import { Schema } from "effect";

// TaggedError is a curried schema factory, not an Error constructor.
const { TaggedError: taggedFailure } = Schema;

export class TagProposerError extends taggedFailure<TagProposerError>()(
  "TagProposerError",
  {
    reason: Schema.Literals([
      "not-configured",
      "timed-out",
      "unavailable",
      "unexpected-response",
      "wrong-set",
    ]),
  }
) {}
