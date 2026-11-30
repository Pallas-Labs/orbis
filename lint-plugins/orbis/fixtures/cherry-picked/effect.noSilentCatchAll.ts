import { Effect } from "effect";

export const quiet = Effect.fail("x").pipe(Effect.catch(() => Effect.void)); // ✗
