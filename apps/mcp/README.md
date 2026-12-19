# Orbis Code Mode

`@orbis/mcp` is an MCP server on stdio with three tools, `search`, `execute` and `feedback`. An agent finds functions with `search`, then runs one JavaScript program with `execute` that reads and curates the caller's own Orbis library. `feedback` sends a report about the server to `agent-feedback submit --json -` and never fails. It copies the shape of the factory's `factory mcp` (PAL-3046) and runs programs on [psychoscript](https://github.com/anomalyco/psychoscript)'s confined VM.

It serves MCP `2026-07-28`, `2025-11-25`, `2025-06-18` and `2025-03-26`, and the skill `skill://orbis/orbis-codemode/SKILL.md` with `references/declarations.md` and `references/recipes.md` (SEP-2640). The repository copy is in `.agents/skills/orbis-codemode/`; after a change to the catalog or the skill text, write it again with `bun run --filter @orbis/mcp skill`.

## Run

```sh
ORBIS_URL=https://orbis.example.test ORBIS_DEVICE_TOKEN=<device key> bun apps/mcp/src/main.ts
```

`ORBIS_URL` is the Orbis API, and `ORBIS_DEVICE_TOKEN` is a device key of the Person whose library the programs read. The server sends the key only in the `authorization` header. It never logs it, and an error message names only the function, the status and the service's own message. Stdout carries the protocol, so logs and a startup error go to stderr.

## Programs

A program is an async function body: it can `await` and `return`. It reaches Orbis only through these namespaces. It has no file system, network, process or timers. A run stops after `timeoutMs` (default 15000, at most 60000), and its result and logs are cut at 64 KB.

| Namespace | Functions |
| --- | --- |
| `sets` | `list`, `read`, `tracklist`, `audioState` |
| `playlists` | `list`, `shared`, `read` |
| `library` | `tags`, `heavyRotation`, `collections`, `collectionSets` |
| `queue` | `read` |
| `people` | `me`, `list`, `sets`, `playlists`, `listens` |
| `curate` | `setTags`, `setTracklist`, `setPlaylists`, `createPlaylist`, `renamePlaylist`, `setPlaylistSets`, `createCollection`, `updateCollection` |

Each function calls one `OrbisApi` endpoint with the device key, so the service applies the same rules as it does for the web and Raycast clients. `search` returns each function's TypeScript declaration, made from its `@orbis/contracts` Schemas.

```js
const { sets } = await sets.list({ tag: ["techno"] });
const stuck = [];
for (const set of sets) {
  const { state } = await sets.audioState({ id: set.id });
  if (state === "failed") stuck.push(set.title);
}
return stuck;
```

A call to a name that is not in the catalog fails with the nearest names: `sets.lsit()` gives the message `Error: sets.lsit is not a function` with the stack line `at <program>:1:14`, and the suggestion `sets.list`.

## What `curate` leaves out

Each `curate` write can be undone by another `curate` write. The catalog has no delete of any kind, no download cancel, no queue change, and nothing from the admin, sign-in, device-key or presence endpoints. It cannot change whether a Playlist is collaborative or who edits it. `curate.setPlaylistSets` refuses a Playlist the caller did not create, although the service lets an editor change it.

Playback diagnostics go only to SigNoz, and the API has no read for them. A playback check reads audio state, resume positions, the queue and Listens.

## Tests

`apps/server/src/codemode-http.test.ts` runs the engine and each skill recipe against `createApp` with a real database and a real device key, and prints each step into an inline snapshot. It also checks that the catalog and `search` offer no forbidden function.

`apps/mcp/src/mcp.test.ts` sends each served protocol version to `tools/list`, `tools/call`, `resources/read`, `skills/list`, `skills/get` and `resources/directory/read`, checks the answer to an unknown version, checks the exact tool list, compares the served skill with the repository copy byte for byte, and runs `feedback` against a stub `agent-feedback`.

```sh
bun run --filter @orbis/server test -- src/codemode-http.test.ts
bun run --filter @orbis/mcp test
```
