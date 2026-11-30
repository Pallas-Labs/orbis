import { Effect, Schedule } from "effect";

export const forever = Effect.fail("x").pipe(Effect.retry(Schedule.forever)); // ✗
