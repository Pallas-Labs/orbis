import { Effect, Ref } from "effect";

export const read = Effect.gen(function* read() {
  const ref = yield* Ref.make(0);
  return yield* ref; // ✗
});
