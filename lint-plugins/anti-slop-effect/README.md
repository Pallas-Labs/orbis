# anti-slop Effect rules

Four Effect rules of [K-Mistele/anti-slop](https://github.com/K-Mistele/anti-slop), copied at `13b020367525e8c6efe6cede8f387697b2a8d907` with the helpers they use (`shared/effect-modules.ts`), because the package is not published. MIT licensed; see [LICENSE](LICENSE). Orbis copies them unchanged from the factory's `scripts/lint/anti-slop-effect` (PAL-2466, PAL-3243). The rules run as `anti-slop-effect/<rule>`, apart from Ultracite's `anti-slop/*` preset.

| Rule | Scope in `oxlint.config.ts` |
| --- | --- |
| `no-unbounded-retry`, `throw-in-effect-gen`, `no-ordie-in-service-construction`, `stream-large-files` | `apps` and `packages`, not tests |

The rules are unchanged; their index file is new, and the helpers no rule calls are gone. Lint skips this folder, as it skips `lint-plugins/t3code`: fix a rule upstream, not here.
