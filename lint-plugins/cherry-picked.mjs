// The outside Oxlint plugins whose named rules `oxlint.config.ts` turns on (PAL-2466, PAL-3243),
// as the factory runs them. The config names each rule it uses; none of these plugins' presets
// runs. `scripts/cherry-picked-rules.test.mjs` lints one fixture per rule with these specifiers.
export const cherryPickedPlugins = [
  { name: "effect", specifier: "oxlint-plugin-effect/plugin" },
  { name: "enfect", specifier: "@enfect/oxlint" },
  { name: "landmines", specifier: "@interfere/landmines" },
  { name: "ai-guard", specifier: "eslint-plugin-ai-guard" },
  {
    name: "anti-slop-effect",
    specifier: "./lint-plugins/anti-slop-effect/index.ts",
  },
];
