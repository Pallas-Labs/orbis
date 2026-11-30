import { Data, Effect } from "effect";

class Missing extends Data.TaggedError("Missing")<object> {}

export const found = Effect.fail(new Missing()).pipe(
  Effect.catchIf(
    // ✗
    (error) => error._tag === "Missing",
    () => Effect.succeed(0)
  )
);
