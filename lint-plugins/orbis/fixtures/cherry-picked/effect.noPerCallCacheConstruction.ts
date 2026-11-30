import { Cache, Effect } from "effect";

export const lookup = Effect.fnUntraced(function* (key: string) {
  const cache = yield* Cache.make({
    // ✗
    capacity: 10,
    lookup: (k: string) => Effect.succeed(k),
  });
  return yield* Cache.get(cache, key);
});
