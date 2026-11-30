import { Cause, Effect } from "effect";
import { HttpServerResponse } from "effect/unstable/http";

const respond = (cause: Cause.Cause<string>) =>
  HttpServerResponse.json({ error: Cause.pretty(cause) }); // ✗

export const handle = Effect.fail("x").pipe(Effect.catchCause(respond));
