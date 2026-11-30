import { Effect, Layer, ManagedRuntime } from "effect";

export const program = Effect.gen(function* () {
  const runtime = ManagedRuntime.make(Layer.empty); // ✗
  yield* Effect.void;
  return runtime;
});
