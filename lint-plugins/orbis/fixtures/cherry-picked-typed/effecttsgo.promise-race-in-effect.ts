import { Effect } from "effect";

const ids = [1, 2];

export const first = Effect.fn("first")(function* first() {
  return yield* Effect.promise(
    () => Promise.race(ids.map(async (id) => id)) // ✗
  );
});
