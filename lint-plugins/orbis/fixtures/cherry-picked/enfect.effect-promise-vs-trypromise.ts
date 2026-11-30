import { readdir } from "node:fs/promises";

import { Effect } from "effect";

export const names = Effect.promise(async () => await readdir(".")); // ✗
