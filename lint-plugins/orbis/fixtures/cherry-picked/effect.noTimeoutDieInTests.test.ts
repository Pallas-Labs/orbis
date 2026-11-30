import { expect, it } from "bun:test";

import { Duration, Effect } from "effect";

it("waits", async () => {
  const value = await Effect.runPromise(
    Effect.succeed(1).pipe(
      Effect.timeoutOrElse({
        duration: Duration.seconds(1),
        orElse: () => Effect.die("timed out"), // ✗
      })
    )
  );
  expect(value).toBe(1);
});
