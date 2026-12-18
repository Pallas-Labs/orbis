import { Effect } from "effect";

declare const readConfig: Effect.Effect<string, Error>;

export const program = readConfig.pipe(
  Effect.catch((error) => Effect.die(error)) // ✗
);
