// Writes the served `orbis-codemode` skill to `.agents/skills/orbis-codemode/` (PAL-4205), so the
// repository copy matches what `orbis-mcp` serves. Run it after a catalog or skill text change:
// `bun run --filter @orbis/mcp skill`.
import { mkdir, writeFile } from "node:fs/promises";
import nodePath from "node:path";

import { skillFiles } from "./skills.js";

const root = nodePath.resolve(
  import.meta.dirname,
  "../../../.agents/skills/orbis-codemode"
);

// oxlint-disable-next-line orbis/bounded-concurrency -- The skill has three files.
await Promise.all(
  Object.entries(skillFiles()).map(async ([file, text]) => {
    const target = nodePath.join(root, file);
    await mkdir(nodePath.dirname(target), { recursive: true });
    await writeFile(target, text);
  })
);
