// A floating Effect: the program builds it and never runs it. The fixture's tsconfig makes this
// diagnostic a warning, and tsrs must still fail on it. scripts/fence.test.mjs type-checks this file.
import { Effect } from "effect";

export const run = (): void => {
  Effect.log("never logged");
};
