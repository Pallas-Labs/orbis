import { Effect } from "effect";

const open = () => ({ close: () => undefined });

export const resource = Effect.gen(function* () {
  const handle = open();
  return yield* Effect.acquireRelease(
    Effect.sync(() => handle), // ✗
    (held) => Effect.sync(() => held.close())
  );
});
