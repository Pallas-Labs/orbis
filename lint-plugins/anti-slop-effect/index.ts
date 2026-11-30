import { definePlugin } from "@oxlint/plugins";

import { noOrDieInServiceConstructionRule } from "./rules/no-ordie-in-service-construction.ts";
import { noUnboundedRetryRule } from "./rules/no-unbounded-retry.ts";
import { streamLargeFilesRule } from "./rules/stream-large-files.ts";
import { throwInEffectGenRule } from "./rules/throw-in-effect-gen.ts";

export default definePlugin({
  meta: { name: "anti-slop-effect" },
  rules: {
    "no-ordie-in-service-construction": noOrDieInServiceConstructionRule,
    "no-unbounded-retry": noUnboundedRetryRule,
    "stream-large-files": streamLargeFilesRule,
    "throw-in-effect-gen": throwInEffectGenRule,
  },
});
