import { Effect } from "effect";

export const fetchOnce = Effect.gen(function* () {
  const controller = new AbortController(); // ✗
  yield* Effect.void;
  return controller.signal;
});
