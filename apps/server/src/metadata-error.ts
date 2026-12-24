import { Schema } from "effect";

// TaggedError is a curried schema factory, not an Error constructor.
const { TaggedError: taggedFailure } = Schema;

export const MetadataReason = Schema.Literals([
  "not-configured",
  "not-found",
  "provider-rejected",
  "provider-unavailable",
  // Nobody was there to read, which says nothing about the Set.
  "reader-offline",
  "unexpected-response",
  "unsupported-source",
]);

export class MetadataError extends taggedFailure<MetadataError>()(
  "MetadataError",
  {
    message: Schema.String,
    reason: MetadataReason,
  }
) {}
