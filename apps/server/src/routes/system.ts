import { OrbisApi } from "@orbis/contracts/http-api";
import { Effect } from "effect";
import { HttpApiBuilder } from "effect/http-api";

import type { RouteDeps } from "./deps.js";

export const systemGroup = ({ build }: RouteDeps) =>
  HttpApiBuilder.group(OrbisApi, "system", (handlers) =>
    handlers.handle("health", () =>
      Effect.succeed({ status: "ok" as const, ...build })
    )
  );
