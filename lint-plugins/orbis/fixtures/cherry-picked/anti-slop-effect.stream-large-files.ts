import { Effect, FileSystem } from "effect";

export const read = Effect.gen(function* () {
  const fs = yield* FileSystem.FileSystem;
  return yield* fs.readFileString("events.jsonl"); // ✗
});
