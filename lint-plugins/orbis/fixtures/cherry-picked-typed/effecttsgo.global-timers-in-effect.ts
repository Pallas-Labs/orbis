import { Effect } from "effect";

export const wait = Effect.fn("wait")(function* wait() {
  yield* Effect.void;
  setTimeout(() => undefined, 10); // ✗
});
