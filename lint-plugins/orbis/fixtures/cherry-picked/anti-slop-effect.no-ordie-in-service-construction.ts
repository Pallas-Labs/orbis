import { Context, Effect, Layer } from "effect";

class Db extends Context.Service<Db, { readonly ping: Effect.Effect<void> }>()(
  "Db"
) {}

const make = Effect.succeed({ ping: Effect.void });

export const DbLive = Layer.effect(Db)(make).pipe(Layer.orDie); // ✗
