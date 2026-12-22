# API

The [typed HTTP contract](../packages/contracts/src/http-api.ts) defines routes, request schemas, responses, and errors. Use it as the route inventory. The application serves its generated description at `/openapi.json`.

For handlers, runtime adapters, and verification, use the [development map](development.md#find-the-implementation).

Library Entries, Listening Queues, and Playback Positions belong to a Person. Sets and Retained Audio are shared according to visibility and retention rules. Read [GLOSSARY.md](../GLOSSARY.md) and the relevant [ADRs](adr) before changing that behavior.

The Group owns production API data; Vanta serves audio through signed stream grants. See [API deployment](../apps/api/README.md) for Group configuration and [audio-node operation](../deploy/orbis-server/README.md) for Vanta.

The JSON GET routes the Apple app reads at launch and on return (`/sets`, `/playlists`, `/queue`, `/collections`, and `/heavy-rotation`) answer with a strong `ETag` over the response body, `Cache-Control: private, no-cache`, and `Vary: Authorization`. A matching `If-None-Match` answers `304 Not Modified` with the same `ETag`, no body, and no extra preflight: the web client is same-origin with the API in production. Errors, non-GET routes, event streams, audio, and Orbis Link pages keep their existing headers. Authorization runs before the conditional check, so a revoked key never receives a `304`.
