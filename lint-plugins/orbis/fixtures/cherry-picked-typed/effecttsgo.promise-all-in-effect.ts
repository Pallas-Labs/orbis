import { Effect } from "effect";

const ids = [1, 2];

export const all = Effect.fn("all")(function* all() {
  return yield* Effect.promise(
    () => Promise.all(ids.map(async (id) => id)) // ✗
  );
});
