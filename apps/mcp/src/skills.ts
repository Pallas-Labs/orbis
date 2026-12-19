// The Agent Skill served by `orbis-mcp` (SEP-2640, PAL-4205): Orbis Code Mode, with its generated
// declarations and recipes. The text is embedded so the built server serves it from any working
// directory; `bun run --filter @orbis/mcp skill` writes the repository copy in
// `.agents/skills/orbis-codemode/`, and a test asserts the two match byte for byte.
import { Effect, Layer } from "effect";
import { McpServer } from "effect/ai";

import { defaultTimeoutMs } from "./engine.js";
import { declarations } from "./search.js";

export const skillUri = "skill://orbis/orbis-codemode/SKILL.md";

const skill = `---
name: orbis-codemode
description: The caller's Orbis library over MCP. Use search and execute to read Sets, Playlists, Collections, the queue and People in one program and make reversible curation changes, and feedback to report bugs or friction.
---

# Orbis Code Mode

Orbis Code Mode is an MCP server for one Person's Orbis library. It has three tools:

- \`search\` finds Code Mode functions by words in their name or description, optionally in one namespace. Each hit carries its TypeScript declaration.
- \`execute\` runs a JavaScript program against the Orbis namespaces. The program has top-level \`await\` and \`return\`, and no file system, network, process, modules or timers. It returns \`{ ok, value | error, logs, warnings, toolCalls }\`, stops after ${defaultTimeoutMs} ms, and accepts \`timeoutMs\` up to 60000.
- \`feedback\` reports a bug, a confusing step, a missing feature or praise about orbis-mcp through \`agent-feedback\`. Never put a secret in the text or input.

Namespaces: \`sets\`, \`playlists\`, \`library\`, \`queue\` and \`people\` read; \`curate\` makes reversible changes to the caller's own Sets, Playlists and Collections. Nothing deletes.

## Use it

1. Read \`references/declarations.md\` for the complete TypeScript surface, or call \`search\` with a word such as \`tags\` or \`playlist\`.
2. Write one \`execute\` program that calls the functions it needs and returns only the fields you want. One program with several awaits is cheaper than several tool calls.
3. Read \`references/recipes.md\` for programs to adapt: Sets that cannot play, a tag added to every Set with another tag, and a Playlist made from Heavy Rotation.
`;

const recipes = `# Orbis Code Mode recipes

Each recipe is one \`execute\` program. A program may call several namespaces in one run.

## Sets that cannot play

\`\`\`js
const { sets: library } = await sets.list();
return library
  .filter((set) => set.downloadState === "failed" || set.downloadState === "canceled")
  .map((set) => ({ id: set.id, state: set.downloadState, title: set.title }));
\`\`\`

## Add a tag to every Set with another tag

\`curate.setTags\` replaces a Set's tags, so keep the tags it has. \`sets.list\` also takes \`q\`, words in the title or creator.

\`\`\`js
const { sets: found } = await sets.list({ tag: ["techno"] });
const changed = [];
for (const set of found) {
  if (set.tags.includes("dance")) continue;
  await curate.setTags({ id: set.id, tags: [...set.tags, "dance"] });
  changed.push(set.title);
}
return changed;
\`\`\`

## A Playlist from Heavy Rotation

\`\`\`js
const { sets: heard } = await library.heavyRotation({ range: "quarter" });
const playlist = await curate.createPlaylist({ name: "Quarter in rotation" });
const { sets: placed } = await curate.setPlaylistSets({
  id: playlist.id,
  setIds: heard.slice(0, 20).map((set) => set.id),
});
return { name: playlist.name, sets: placed.length };
\`\`\`
`;

/** The skill's files by path from its root, as served and as written to `.agents/skills/`. */
export const skillFiles = () => ({
  "SKILL.md": skill,
  "references/declarations.md": `${declarations()}\n`,
  "references/recipes.md": recipes,
});

/** The SEP-2640 skill, as `McpServer.layerStdio` and `McpTest.makeClient` take it. */
export const skillRegistrations = McpServer.skill({
  files: skillFiles(),
  uri: skillUri,
}).pipe(Layer.catchCause((cause) => Layer.effectDiscard(Effect.die(cause))));
