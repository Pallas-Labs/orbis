import { Context, Effect, Layer } from "effect";

export class Clock extends Context.Service<
  Clock,
  { readonly now: Effect.Effect<number> }
>()("Clock") {
  static readonly Live = Layer.succeed(Clock)({ now: Effect.succeed(0) });
  static readonly Test = Clock.Live; // ✗
}
