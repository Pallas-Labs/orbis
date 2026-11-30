import { Effect } from "effect";

export const both = Effect.all([Effect.log("a"), Effect.log("b")], {
  // ✗
  concurrency: 1,
  discard: true,
});
