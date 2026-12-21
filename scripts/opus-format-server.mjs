#!/usr/bin/env node
// Byte-range test server for the Opus container startup benchmark.
//
// Serves the variants made by scripts/opus-format-bench.py under /r/<runId>/<variant>/<set>/<file>
// and /local/<variant>/<set>/<file>, records per-run request and byte totals, and applies a
// first-byte delay plus an aggregate bandwidth cap for the profile selected in /__begin.
// Control endpoints are GET-only except /__result, so the Swift test can drive it with Data(contentsOf:).
//
// Usage: node scripts/opus-format-server.mjs --root <variants> --out-dir <dir> [--port-file <file>]

import { once } from "node:events";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const args = process.argv.slice(2);

const arg = (name, fallback) => {
  const index = args.indexOf(`--${name}`);

  return index === -1 ? fallback : args[index + 1];
};

const root = path.resolve(arg("root", "."));
const outDir = path.resolve(arg("out-dir", root));
const portFile = arg("port-file", "");

fs.mkdirSync(outDir, { recursive: true });

// Wi-Fi is the fast case: 10 ms first-byte delay and 100 Mbit/s. LTE and poor LTE are the
// profiles named in the brief. Bandwidth is shared by all open responses in one run.
const profiles = {
  wifi: { delayMs: 10, bitsPerSecond: 100_000_000 },
  lte: { delayMs: 50, bitsPerSecond: 10_000_000 },
  poor: { delayMs: 150, bitsPerSecond: 1_500_000 },
};

const variantFiles = {
  A: { file: "A_ogg.ogg", type: "audio/ogg" },
  B: { file: "B_mp4.mp4", type: "video/mp4" },
  C: { file: "C_fmp4_6s.mp4", type: "video/mp4" },
  D: { file: "D_caf.caf", type: "audio/x-caf" },
  F: { file: "F_fmp4_sidx_group10.mp4", type: "video/mp4" },
};

const resolveMedia = (variant, setId, name) => {
  if (variant === "E") {
    if (name === "hls.m3u8") {
      return {
        path: path.join(root, setId, "hls", "hls.m3u8"),
        type: "application/vnd.apple.mpegurl",
      };
    }

    if (name === "hls.mp4") {
      return {
        path: path.join(root, setId, "hls", "hls.mp4"),
        type: "video/mp4",
      };
    }

    return null;
  }

  const entry = variantFiles[variant];

  if (!entry || entry.file !== name) {
    return null;
  }

  return { path: path.join(root, setId, entry.file), type: entry.type };
};

const runs = new Map();
const resultFile = path.join(outDir, "results.jsonl");
const requestFile = path.join(outDir, "requests.jsonl");

const writeLine = (file, value) => {
  fs.appendFileSync(file, `${JSON.stringify(value)}\n`);
};

const newRun = (id, profileName) => {
  const profile = profiles[profileName] ?? profiles.wifi;
  const bytesPerSecond = profile.bitsPerSecond / 8;

  const state = {
    id,
    profileName,
    profile,
    requests: [],
    chunks: [],
    bytesPerSecond,
    chunkBytes: Math.max(
      512,
      Math.min(131_072, Math.floor(bytesPerSecond * 0.02))
    ),
    tokens: 0,
    active: 0,
    lastRefill: performance.now(),
    maxBurst: bytesPerSecond * 0.1,
  };

  runs.set(id, state);

  return state;
};

const acquireBytes = async (state, bytes) => {
  while (true) {
    const now = performance.now();
    const elapsed = (now - state.lastRefill) / 1000;
    state.lastRefill = now;
    state.tokens = Math.min(
      state.maxBurst,
      state.tokens + elapsed * state.bytesPerSecond
    );

    if (state.tokens >= bytes) {
      state.tokens -= bytes;

      return;
    }

    const waitMs = ((bytes - state.tokens) / state.bytesPerSecond) * 1000;
    // oxlint-disable-next-line no-await-in-loop -- The token bucket waits for the next slice before refilling.
    await sleep(Math.max(1, waitMs));
  }
};

const parseRange = (header, size) => {
  if (!header) {
    return null;
  }

  const match = /^bytes=(?<start>\d*)-(?<end>\d*)$/u.exec(header.trim());

  if (!match?.groups) {
    return null;
  }

  const { start: startText, end: endText } = match.groups;
  let start;
  let end;

  if (startText === "") {
    const suffix = Number(endText);

    if (!Number.isFinite(suffix) || suffix <= 0) {
      return null;
    }

    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(startText);
    end = endText === "" ? size - 1 : Math.min(Number(endText), size - 1);
  }

  if (
    !Number.isFinite(start) ||
    !Number.isFinite(end) ||
    start > end ||
    start >= size
  ) {
    return null;
  }

  return { start, end };
};

const waitForDrain = async (res) => {
  if (res.destroyed) {
    return false;
  }

  if (!res.writableNeedDrain) {
    return true;
  }

  await Promise.race([once(res, "drain"), once(res, "close")]);

  return !res.destroyed;
};

const serveThrottled = async (req, res, state, file, type, range) => {
  const { size } = fs.statSync(file);
  const selected = range ?? { start: 0, end: Math.max(0, size - 1) };
  const length = size === 0 ? 0 : selected.end - selected.start + 1;

  const request = {
    runId: state.id,
    path: req.url,
    range: req.headers.range ?? null,
    startedAt: Date.now(),
    firstByteAt: null,
    completedAt: null,
    status: range ? 206 : 200,
    bytesSent: 0,
    aborted: false,
  };

  state.requests.push(request);

  const responseHeaders = {
    "Accept-Ranges": "bytes",
    "Cache-Control": "no-store",
    "Content-Length": String(length),
    "Content-Type": type,
  };

  if (range) {
    responseHeaders["Content-Range"] =
      `bytes ${selected.start}-${selected.end}/${size}`;
  }

  res.writeHead(request.status, responseHeaders);
  await sleep(state.profile.delayMs);
  request.firstByteAt = Date.now();

  if (req.method === "HEAD" || length === 0) {
    res.end();
    request.completedAt = Date.now();
    writeLine(requestFile, request);

    return;
  }

  if (state.active === 0) {
    state.tokens = 0;
    state.lastRefill = performance.now();
  }

  state.active += 1;
  const fd = fs.openSync(file, "r");

  try {
    let offset = selected.start;

    while (offset <= selected.end) {
      if (res.destroyed) {
        request.aborted = true;
        break;
      }

      const bytes = Math.min(state.chunkBytes, selected.end - offset + 1);
      const buffer = Buffer.allocUnsafe(bytes);
      fs.readSync(fd, buffer, 0, bytes, offset);
      // Rate-limit before handing the bytes to the socket so a canceled client stops early.
      // oxlint-disable-next-line no-await-in-loop -- Chunks must be serialized through the run's shared token bucket.
      await acquireBytes(state, bytes);

      if (res.destroyed) {
        request.aborted = true;
        break;
      }

      res.write(buffer);
      const now = Date.now();
      request.bytesSent += bytes;
      state.chunks.push({ bytes, t: now });
      offset += bytes;
      // oxlint-disable-next-line no-await-in-loop -- Each chunk waits for the socket to drain before the next allocation.
      const drained = await waitForDrain(res);

      if (!drained) {
        request.aborted = true;
        break;
      }
    }
  } finally {
    fs.closeSync(fd);
    state.active -= 1;

    if (state.active === 0) {
      state.tokens = 0;
      state.lastRefill = performance.now();
    }
  }

  request.completedAt = Date.now();

  if (!res.destroyed) {
    res.end();
  }

  writeLine(requestFile, request);
};

const serveLocal = (req, res, file, type) => {
  const { size } = fs.statSync(file);
  const range = parseRange(req.headers.range, size);
  const selected = range ?? { start: 0, end: Math.max(0, size - 1) };
  const length = size === 0 ? 0 : selected.end - selected.start + 1;

  const responseHeaders = {
    "Accept-Ranges": "bytes",
    "Cache-Control": "no-store",
    "Content-Length": String(length),
    "Content-Type": type,
  };

  if (range) {
    responseHeaders["Content-Range"] =
      `bytes ${selected.start}-${selected.end}/${size}`;
  }

  res.writeHead(range ? 206 : 200, responseHeaders);

  if (req.method === "HEAD" || length === 0) {
    res.end();

    return;
  }

  const stream = fs.createReadStream(file, {
    start: selected.start,
    end: selected.end,
  });

  stream.on("error", () => {
    res.destroy();
  });
  res.on("close", () => {
    stream.destroy();
  });
  stream.pipe(res);
};

const stats = (id, untilText) => {
  const state = runs.get(id);

  if (!state) {
    return { error: "unknown run" };
  }

  const until = untilText ? Number(untilText) : Date.now();
  let bytesBefore = 0;

  for (const chunk of state.chunks) {
    if (chunk.t <= until) {
      bytesBefore += chunk.bytes;
    }
  }

  const requestsBefore = state.requests.filter(
    (request) => request.startedAt <= until
  ).length;

  return {
    runId: id,
    profile: state.profileName,
    until,
    bytesBeforeSound: bytesBefore,
    requestsBeforeSound: requestsBefore,
    requestsTotal: state.requests.length,
    bytesTotal: state.requests.reduce(
      (sum, request) => sum + request.bytesSent,
      0
    ),
  };
};

const handleControl = async (req, res, url) => {
  if (url.pathname === "/__begin") {
    const id = url.searchParams.get("id") ?? "";
    const profile = url.searchParams.get("profile") ?? "wifi";
    newRun(id, profile);
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ ok: true, id, profile }));
  } else if (url.pathname === "/__stats") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(
      JSON.stringify(
        stats(url.searchParams.get("id") ?? "", url.searchParams.get("until"))
      )
    );
  } else if (url.pathname === "/__result" && req.method === "POST") {
    const chunks = [];

    for await (const chunk of req) {
      chunks.push(chunk);
    }

    const body = Buffer.concat(chunks).toString("utf-8");
    fs.appendFileSync(resultFile, `${body.trim()}\n`);
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end('{"ok":true}');
  } else if (url.pathname === "/__result") {
    const body = url.searchParams.get("data") ?? "";

    if (body) {
      fs.appendFileSync(resultFile, `${body.trim()}\n`);
    }

    res.writeHead(200, { "Content-Type": "application/json" });
    res.end('{"ok":true}');
  } else if (url.pathname === "/__health") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end('{"ok":true}');
  } else {
    res.writeHead(404, { "Content-Type": "text/plain" });
    res.end("not found");
  }
};

const handleControlSafely = async (req, res, url) => {
  try {
    await handleControl(req, res, url);
  } catch (error) {
    res.writeHead(500, { "Content-Type": "text/plain" });
    res.end(String(error));
  }
};

const serveSafely = async (req, res, state, media, range) => {
  try {
    await serveThrottled(req, res, state, media.path, media.type, range);
  } catch {
    if (!res.destroyed) {
      res.destroy();
    }
  }
};

const server = http.createServer((req, res) => {
  const url = new URL(req.url ?? "/", "http://127.0.0.1");

  if (url.pathname.startsWith("/__")) {
    void handleControlSafely(req, res, url);

    return;
  }

  const parts = url.pathname.split("/").filter(Boolean);
  const [kind, ...tail] = parts;
  const hasRunId = kind === "r";
  const runId = hasRunId ? tail[0] : "local";
  const variant = hasRunId ? tail[1] : tail[0];
  const setId = hasRunId ? tail[2] : tail[1];
  const name = (hasRunId ? tail.slice(3) : tail.slice(2)).join("/");

  if ((kind !== "r" && kind !== "local") || !variant || !setId || !name) {
    res.writeHead(404, { "Content-Type": "text/plain" });
    res.end("not found");

    return;
  }

  const media = resolveMedia(variant, setId, name);

  if (!media || !fs.existsSync(media.path)) {
    res.writeHead(404, { "Content-Type": "text/plain" });
    res.end("not found");

    return;
  }

  if (kind === "local") {
    serveLocal(req, res, media.path, media.type);

    return;
  }

  const state = runs.get(runId) ?? newRun(runId, "wifi");
  const range = parseRange(req.headers.range, fs.statSync(media.path).size);
  void serveSafely(req, res, state, media, range);
});

server.listen(0, "127.0.0.1", () => {
  const port = server.address()?.port ?? 0;

  if (portFile) {
    fs.writeFileSync(portFile, String(port));
  }

  process.stdout.write(`${JSON.stringify({ port })}\n`);
});

process.on("SIGTERM", () => {
  server.close();
  process.exit(0);
});
