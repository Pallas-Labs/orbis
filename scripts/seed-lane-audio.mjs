import { Database } from "bun:sqlite";
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  mkdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createServer } from "node:http";
import path from "node:path";
import { Readable } from "node:stream";
import { json } from "node:stream/consumers";

import {
  decodePlaybackDiagnosticsBatch,
  playbackLosses,
} from "../packages/contracts/dist/playback-diagnostics.js";
import { makeAudioFaults } from "./lane-audio-faults.mjs";
import { laneCover } from "./lane-covers.mjs";

const [dataDirectory, fixture, port, serviceAddress] = process.argv.slice(2);

if (!dataDirectory || !fixture || !port) {
  throw new Error("Expected a lane data directory, audio fixture, and port");
}

const db = new Database(path.join(dataDirectory, "library.sqlite"));

// The lane service writes to the same file while journeys run in parallel. Without a wait, a seed
// that meets one of its writes fails with SQLITE_BUSY and takes this server down with it.
db.run("PRAGMA busy_timeout = 5000");

const audioDirectory = path.join(dataDirectory, "audio");

// A five-minute AAC Set for the paused-body fault. AVPlayer starts a short file on a slow path
// only once the whole rest of it has arrived, so a stall needs a long one. `afconvert` ships
// with macOS, where the lane runs; ffmpeg is not on every lane host.
const LONG_SECONDS = 300;
const LONG_SAMPLE_RATE = 44_100;
let m4a;

const longM4a = () => {
  if (m4a) {
    return m4a;
  }

  const samples = LONG_SECONDS * LONG_SAMPLE_RATE;
  const wav = Buffer.alloc(44 + samples * 2);
  wav.write("RIFF", 0);
  wav.writeUInt32LE(36 + samples * 2, 4);
  wav.write("WAVEfmt ", 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(LONG_SAMPLE_RATE, 24);
  wav.writeUInt32LE(LONG_SAMPLE_RATE * 2, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write("data", 36);
  wav.writeUInt32LE(samples * 2, 40);

  for (let index = 0; index < samples; index += 1) {
    const value = Math.sin((2 * Math.PI * 440 * index) / LONG_SAMPLE_RATE);
    wav.writeInt16LE(Math.round(value * 8000), 44 + index * 2);
  }

  const source = path.join(dataDirectory, "streaming-fixture.wav");
  const destination = path.join(dataDirectory, "streaming-fixture.m4a");
  writeFileSync(source, wav);
  execFileSync("/usr/bin/afconvert", [
    "-f",
    "m4af",
    "-d",
    "aac",
    "-b",
    "64000",
    source,
    destination,
  ]);
  rmSync(source, { force: true });
  m4a = destination;

  return m4a;
};

const slowSets = new Map();
const downloads = new Map();
const audio = readFileSync(fixture);
const streams = new Map();
let ogg;

const longOgg = () => {
  if (ogg) {
    return ogg;
  }

  const destination = path.join(dataDirectory, "streaming-fixture.ogg");
  execFileSync("ffmpeg", [
    "-hide_banner",
    "-loglevel",
    "error",
    "-y",
    "-f",
    "lavfi",
    "-i",
    "sine=frequency=440:sample_rate=48000",
    "-t",
    "600",
    "-c:a",
    "libopus",
    "-b:a",
    "96k",
    "-vbr",
    "off",
    destination,
  ]);
  ogg = readFileSync(destination);

  return ogg;
};

/** Makes a Set ready with an Ogg file as its audio. */
const seedOgg = (setId, bytes, seconds) => {
  mkdirSync(audioDirectory, { recursive: true });
  writeFileSync(path.join(audioDirectory, `${setId}.ogg`), bytes);
  db.query(
    "UPDATE sets SET download_state = 'ready', retained_audio_format = 'ogg', retained_audio_bytes = ?, duration_seconds = ? WHERE id = ?"
  ).run(bytes.length, seconds, setId);
};

const audioFaults = makeAudioFaults({
  audioDirectory,
  longAudio: longM4a,
  seedOgg: (setId) => {
    seedOgg(setId, longOgg(), 600);
  },
  serviceAddress,
});

const streamState = (setId) => {
  if (!streams.has(setId)) {
    streams.set(setId, {
      bytesSent: 0,
      held: false,
      requests: 0,
      waiting: new Set(),
    });
  }

  return streams.get(setId);
};

const streamAudio = (setId, request, response) => {
  const bytes = longOgg();

  const range = /^bytes=(?<start>\d*)-(?<end>\d*)$/u.exec(
    request.headers.range ?? ""
  )?.groups;

  if (request.headers.range && (!range || (!range.start && !range.end))) {
    response.writeHead(416, { "content-range": `bytes */${bytes.length}` });

    return response.end();
  }

  let start = 0;

  if (range) {
    start = range.start
      ? Number(range.start)
      : Math.max(0, bytes.length - Number(range.end));
  }

  const end =
    range?.start && range.end
      ? Math.min(Number(range.end), bytes.length - 1)
      : bytes.length - 1;

  if (start >= bytes.length || start > end) {
    response.writeHead(416, { "content-range": `bytes */${bytes.length}` });

    return response.end();
  }

  const headers = {
    "accept-ranges": "bytes",
    "cache-control": "no-store",
    "content-length": String(end - start + 1),
    "content-type": "audio/ogg",
  };

  if (range) {
    headers["content-range"] = `bytes ${start}-${end}/${bytes.length}`;
  }

  response.writeHead(range ? 206 : 200, headers);
  response.flushHeaders();

  if (request.method === "HEAD") {
    return response.end();
  }

  const state = streamState(setId);
  state.requests += 1;

  const chunks = async function* chunks() {
    for (let offset = start; offset <= end; offset += 4096) {
      while (state.held && !response.destroyed) {
        const gate = Promise.withResolvers();
        state.waiting.add(gate);
        const closed = () => gate.resolve();
        response.once("close", closed);
        // oxlint-disable-next-line no-await-in-loop -- Explicit per-response body gate.
        await gate.promise;
        response.off("close", closed);
        state.waiting.delete(gate);
      }

      if (response.destroyed) {
        return;
      }

      const chunk = bytes.subarray(offset, Math.min(offset + 4096, end + 1));
      state.bytesSent += chunk.length;
      yield chunk;
      // oxlint-disable-next-line no-await-in-loop -- Keep the asset from completing before a hold.
      await Bun.sleep(50);
    }
  };

  Readable.from(chunks()).pipe(response);
};

const slowAudio = (setId, response) => {
  const completion = Promise.withResolvers();
  downloads.set(setId, completion);
  const aborted = () => completion.resolve();
  response.once("close", aborted);

  const chunks = async function* chunks() {
    try {
      for (let offset = 0; offset < audio.length; offset += 4096) {
        if (offset >= audio.length / 2) {
          // oxlint-disable-next-line no-await-in-loop -- Each attempt holds at partial progress until the journey releases it.
          await completion.promise;
        }

        // oxlint-disable-next-line no-await-in-loop -- Pace sequential audio chunks.
        await Bun.sleep(250);

        if (response.destroyed) {
          return;
        }

        yield audio.subarray(offset, offset + 4096);
      }
    } finally {
      response.off("close", aborted);

      if (downloads.get(setId) === completion) {
        downloads.delete(setId);
      }
    }
  };

  response.writeHead(200, {
    "content-length": String(audio.length),
    "content-type": "audio/mp4",
  });
  Readable.from(chunks()).pipe(response);
};

const respond = (response, status, body) => {
  response.writeHead(
    status,
    body ? { "content-type": "application/json" } : {}
  );
  response.end(body ? JSON.stringify(body) : undefined);
};

const handleStream = (route, request, response) => {
  // `ready-ogg-overstated` stores the audio with trailing bytes that hold no audio, so the player
  // estimates a longer duration from the byte count, and records 607 s, 4 s past the decoded
  // end. A retained Set in production ended 4.35 s before its service duration, while the
  // player's estimate ran 241 s past it.
  const ready =
    /^\/ready-ogg(?<overstated>-overstated)?\/(?<setId>[a-zA-Z0-9-]+)$/u.exec(
      route
    );

  if (ready?.groups && request.method === "POST") {
    const { overstated, setId } = ready.groups;

    if (!db.query("SELECT id FROM sets WHERE id = ?").get(setId)) {
      respond(response, 404);

      return true;
    }

    const audioBytes = longOgg();

    const bytes = overstated
      ? Buffer.concat([
          audioBytes,
          Buffer.alloc(Math.round(audioBytes.length * 0.03)),
        ])
      : audioBytes;

    seedOgg(setId, bytes, overstated ? 607 : 600);
    respond(response, 204);

    return true;
  }

  const stream = /^\/stream\/sets\/(?<setId>[a-zA-Z0-9-]+)\/audio$/u.exec(
    route
  );

  if (
    stream?.groups &&
    (request.method === "GET" || request.method === "HEAD")
  ) {
    const set = db
      .query("SELECT retained_audio_format FROM sets WHERE id = ?")
      .get(stream.groups.setId);

    if (!set || set.retained_audio_format !== "ogg") {
      respond(response, 404);

      return true;
    }

    streamAudio(stream.groups.setId, request, response);

    return true;
  }

  const control =
    /^\/(?<action>hold-stream|release-stream|stream-state)\/(?<setId>[a-zA-Z0-9-]+)$/u.exec(
      route
    );

  if (control?.groups) {
    const { action, setId } = control.groups;
    const state = streamState(setId);

    if (action === "stream-state" && request.method === "GET") {
      respond(response, 200, {
        bytesSent: state.bytesSent,
        held: state.held,
        requests: state.requests,
        waiting: state.waiting.size,
      });

      return true;
    }

    if (request.method !== "POST") {
      respond(response, 404);

      return true;
    }

    state.held = action === "hold-stream";

    if (!state.held) {
      for (const gate of state.waiting) {
        gate.resolve();
      }
    }

    respond(response, 204);

    return true;
  }

  return false;
};

// `fault` misbehaves the way a phone's connection can: `close-before-body` drops the socket
// before reading the batch, and `close-after-body` keeps the batch, as the collector would,
// then drops the socket without a response. `times` limits the fault, status, retry-after,
// and hold to the first requests; later requests get 200. `delivered` and `lost` are what
// the relay would write to SigNoz: every entry of a kept batch and its loss ranges.
const freshDiagnostics = (control = {}) => ({
  bodies: [],
  delivered: [],
  fault: control.fault ?? null,
  held: control.held ?? false,
  lost: [],
  requests: 0,
  retryAfter: control.retryAfter ?? null,
  status: control.status ?? 200,
  times: control.times ?? Number.POSITIVE_INFINITY,
  waiting: new Set(),
});

let diagnostics = freshDiagnostics();

const keep = (state, body) => {
  for (const entry of body.entries) {
    state.delivered.push({
      event: Object.keys(entry.event)[0],
      sequence: entry.sequence,
    });
  }

  state.lost.push(...playbackLosses(body));
};

const diagnosticsRequest = async (route, request, response) => {
  if (route === "/diagnostics-state") {
    respond(response, 200, {
      bodies: diagnostics.bodies,
      delivered: diagnostics.delivered,
      lost: diagnostics.lost,
      requests: diagnostics.requests,
      waiting: diagnostics.waiting.size,
    });

    return true;
  }

  if (route === "/diagnostics-control" && request.method === "POST") {
    const control = await new Response(Readable.toWeb(request)).json();

    for (const pending of diagnostics.waiting) {
      pending.end();
    }

    diagnostics = freshDiagnostics(control);
    respond(response, 204);

    return true;
  }

  if (route !== "/diagnostics/playback" || request.method !== "POST") {
    return false;
  }

  if (request.headers.authorization !== "Bearer native-probe-token") {
    respond(response, 401);

    return true;
  }

  const state = diagnostics;
  const faulted = state.requests < state.times;

  if (faulted && state.fault === "close-before-body") {
    state.requests += 1;
    request.socket.destroy();

    return true;
  }

  const body = decodePlaybackDiagnosticsBatch(
    await new Response(Readable.toWeb(request)).json()
  );

  state.requests += 1;

  if (state.bodies.length < 32) {
    state.bodies.push(body);
  }

  if (faulted && state.fault === "close-after-body") {
    keep(state, body);
    request.socket.destroy();

    return true;
  }

  if (faulted && state.held) {
    state.waiting.add(response);
    response.once("close", () => state.waiting.delete(response));

    return true;
  }

  const status = faulted ? state.status : 200;

  if (faulted && state.retryAfter) {
    response.setHeader("Retry-After", state.retryAfter);
  }

  if (status === 200) {
    keep(state, body);
  }

  respond(response, status, {
    accepted: Math.max(0, body.entries.length - 1),
    rejected: Math.min(1, body.entries.length),
  });

  return true;
};

const routeDiagnostics = async (route, request, response) => {
  if (route === "/health") {
    respond(response, 204);

    return true;
  }

  if (!route.startsWith("/diagnostics")) {
    return false;
  }

  try {
    return await diagnosticsRequest(route, request, response);
  } catch {
    respond(response, 400);

    return true;
  }
};

const seedTracklist = (action, setId) => {
  if (action === "no-tracklist") {
    // Versos looked and found nothing. The lane has no yt-dlp, so a new Set never gets there.
    db.query(
      "UPDATE sets SET tracklist_state = 'none', tracklist_run_id = NULL, tracklist_run_started_at = NULL WHERE id = ?"
    ).run(setId);

    return true;
  }

  if (action === "running-tracklist") {
    // A run that holds its lease, as one does while Versos scans, so a refresh starts
    // nothing and the Set stays pending with its Cues.
    db.query(
      "UPDATE sets SET tracklist_state = 'pending', tracklist_run_id = 'lane-run', tracklist_run_started_at = ? WHERE id = ?"
    ).run(new Date().toISOString(), setId);

    return true;
  }

  if (action !== "tracklist" && action !== "late-tracklist") {
    return false;
  }

  db.transaction(() => {
    db.query(
      "UPDATE sets SET tracklist_state = 'ready', tracklist_run_id = NULL, tracklist_run_started_at = NULL WHERE id = ?"
    ).run(setId);

    const insert = db.query(
      "INSERT INTO set_cues (set_id, position, start_seconds, artist, title, apple_music_id, artwork_url) VALUES (?, ?, ?, ?, ?, NULL, NULL)"
    );

    insert.run(setId, 0, 0, "First Artist", "First Cue");
    insert.run(
      setId,
      1,
      action === "late-tracklist" ? 26 : 12,
      "Second Artist",
      "Second Cue"
    );
    // Versos does not know who made this one.
    insert.run(setId, 2, null, "", "Untimed Cue");
  })();

  return true;
};

/**
 * Leaves a Set as a tag run and a title run do (ADR 0025, ADR 0026), and the Host's decisions on
 * it: the lane has no model to run either. `accepted` and `suggested` are ids of the seeded
 * vocabulary, or of the `names` this adds to it. `artist` becomes an artist nobody checked, known for the tags in `plays`.
 */
const seedAutoTags = (
  setId,
  {
    accepted = [],
    artist,
    episode,
    names = [],
    performers = ["Mira Vale", "Odd Tide"],
    suggested = [],
    title,
  }
) => {
  db.transaction(() => {
    const decide = db.query(
      "INSERT OR REPLACE INTO set_auto_tag_decisions (set_id, name_id, origin, state) VALUES (?, ?, 'title', 'accepted')"
    );

    for (const { facet, id, name } of names) {
      db.query(
        "INSERT OR IGNORE INTO auto_tag_names (id, canonical_id, facet, name) VALUES (?, ?, ?, ?)"
      ).run(id, id, facet, name);
    }

    for (const id of accepted) {
      decide.run(setId, id);
    }

    const suggest = db.query(
      "INSERT OR REPLACE INTO set_auto_tags (set_id, name_id, origin, proposed, rank, state) VALUES (?, ?, 'proposed', 1, ?, 'suggested')"
    );

    for (const [rank, id] of suggested.entries()) {
      suggest.run(setId, id, rank);
    }

    if (artist !== undefined) {
      const id = `artist:${artist.name.toLowerCase().replaceAll(" ", "")}`;
      db.query(
        "INSERT OR IGNORE INTO auto_tag_names (id, canonical_id, facet, name) VALUES (?, ?, 'artist', ?)"
      ).run(id, id, artist.name);
      decide.run(setId, id);

      const learn = db.query(
        "INSERT OR REPLACE INTO auto_tag_facts (subject_id, relation, value, rank, known, wrong, learned_from, sources) VALUES (?, 'plays', ?, ?, 'unverified', 0, ?, '[]')"
      );

      for (const [rank, tag] of artist.plays.entries()) {
        learn.run(id, tag, rank, setId);
      }
    }

    if (episode !== undefined) {
      const facts = {
        event: null,
        mixName: null,
        month: null,
        numbers: [{ kind: null, value: episode }],
        performers: performers.map((name, index) => ({
          connector: index === 0 ? null : "b2b",
          name,
        })),
        series: "Harbour Sessions",
        year: null,
      };

      db.query(
        "UPDATE sets SET title = ?, title_edited_by_user = 0, title_facts = ?, clean_title = ?, artist_line = ? WHERE id = ?"
      ).run(
        title,
        JSON.stringify(facts),
        `Harbour Sessions ${episode}`,
        performers.join(" b2b "),
        setId
      );
      db.query(
        "UPDATE library_entries SET title_override = NULL WHERE set_id = ?"
      ).run(setId);
    }
  })();
};

// The sections of a real 2 hr Set the node measured (PAL-2232), so About This Set reads as it
// does on a real Set. Each 30 s window holds its section's tempo, and its loudness rises and
// falls a little around -13.5 LUFS.
const laneSections = [
  { bpm: 140, endSeconds: 6090, name: "Locked in", startSeconds: 0 },
  { bpm: 143, endSeconds: 6270, name: "Lift", startSeconds: 6090 },
  { bpm: 160, endSeconds: 6690, name: "Peak", startSeconds: 6270 },
  { bpm: 145, endSeconds: 7065, name: "Come down", startSeconds: 6690 },
  { bpm: 130, endSeconds: 7200, name: "Close", startSeconds: 7065 },
];

const laneAnalysis = () => {
  const windows = Array.from({ length: 240 }, (_, i) => i * 30);

  return {
    bpmCurve: windows.map((seconds) => ({
      bpm: laneSections.findLast((s) => s.startSeconds <= seconds).bpm,
      seconds,
    })),
    durationSeconds: 7200,
    integratedLufs: -13.5,
    loudnessCurve: windows.map((seconds, i) => ({
      lufs:
        Math.round(
          (-13.5 + 1.5 * Math.sin(i / 3) - (i % 17 === 0 ? 4 : 0)) * 10
        ) / 10,
      seconds,
    })),
    medianBpm: 140,
    sections: laneSections,
  };
};

const seedAnalysis = (setId) => {
  db.query(
    "INSERT OR REPLACE INTO set_analysis (set_id, analysis, updated_at) VALUES (?, ?, ?)"
  ).run(setId, JSON.stringify(laneAnalysis()), new Date().toISOString());
};

/** Gives a Set a drawn cover, a creator and a length, as the read of a real link does. */
const dress = (setId, host, { creator, index, seconds, square }) => {
  const cover = `http://${host}/cover/${square ? "square" : "wide"}/${index}.png`;
  db.query(
    "UPDATE sets SET artwork_url = ?, artwork_large_url = ?, creator = ?, duration_seconds = ? WHERE id = ?"
  ).run(cover, cover, creator, seconds, setId);
};

const routeCover = (route, response) => {
  const match = /^\/cover\/(?<format>square|wide)\/(?<index>\d+)\.png$/u.exec(
    route
  );

  if (!match?.groups) {
    return false;
  }

  response.writeHead(200, { "content-type": "image/png" });
  response.end(
    laneCover(Number(match.groups.index), match.groups.format === "square")
  );

  return true;
};

const routeCobalt = async (route, request, response) => {
  if (request.method !== "POST" || route !== "/cobalt") {
    return false;
  }

  const { url } = await new Response(Readable.toWeb(request)).json();
  const setId = slowSets.get(url);

  if (setId) {
    respond(response, 200, {
      status: "tunnel",
      url: `http://${request.headers.host}/slow-audio/${setId}`,
    });
  } else {
    respond(response, 404);
  }

  return true;
};

const routeMedia = async (route, request, response) =>
  handleStream(route, request, response) ||
  routeCover(route, response) ||
  (await routeCobalt(route, request, response));

const handle = async (request, response) => {
  const route = new URL(request.url, `http://127.0.0.1:${port}`).pathname;

  if (await routeDiagnostics(route, request, response)) {
    return;
  }

  if (await audioFaults.route(route, request, response)) {
    return;
  }

  if (await routeMedia(route, request, response)) {
    return;
  }

  const match =
    /^\/(?<action>ready-audio|unavailable-audio|slow-download|slow-audio|finish-download|tracklist|late-tracklist|running-tracklist|no-tracklist|analysis|auto-tags|dress)\/(?<setId>[a-zA-Z0-9-]+)$/u.exec(
      route
    );

  if (!match?.groups) {
    respond(response, 404);

    return;
  }

  const { action, setId } = match.groups;
  const set = db.query("SELECT url FROM sets WHERE id = ?").get(setId);

  if (!set) {
    respond(response, 404);

    return;
  }

  if (request.method === "GET" && action === "slow-audio") {
    if (slowSets.get(set.url) === setId) {
      slowAudio(setId, response);
    } else {
      respond(response, 404);
    }

    return;
  }

  if (request.method !== "POST") {
    respond(response, 404);

    return;
  }

  switch (action) {
    case "unavailable-audio": {
      rmSync(path.join(audioDirectory, `${setId}.m4a`), { force: true });
      break;
    }

    case "slow-download": {
      slowSets.set(set.url, setId);
      break;
    }

    case "finish-download": {
      const download = downloads.get(setId);

      if (!download) {
        respond(response, 409);

        return;
      }

      download.resolve();
      break;
    }

    case "ready-audio": {
      mkdirSync(audioDirectory, { recursive: true });
      copyFileSync(fixture, path.join(audioDirectory, `${setId}.m4a`));
      db.query(
        "UPDATE sets SET download_state = 'ready', retained_audio_format = 'm4a', retained_audio_bytes = ?, duration_seconds = 30 WHERE id = ?"
      ).run(statSync(fixture).size, setId);
      break;
    }

    case "analysis": {
      seedAnalysis(setId);
      break;
    }

    case "auto-tags": {
      seedAutoTags(setId, await json(request));
      break;
    }

    case "dress": {
      dress(setId, request.headers.host, await json(request));
      break;
    }

    default: {
      if (!seedTracklist(action, setId)) {
        respond(response, 404);

        return;
      }
    }
  }

  respond(response, 204);
};

const server = createServer((request, response) => {
  void handle(request, response);
});

// A caller that holds this server's port passes 0 and reads the port it got from this line.
server.listen(Number(port), "127.0.0.1", () => {
  console.log(`lane seed listening on 127.0.0.1:${server.address().port}`);
});
