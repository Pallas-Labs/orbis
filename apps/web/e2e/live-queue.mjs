// The player and the Listening Queue through the built web client against a real
// Orbis API (e2e/api-server.ts): stream grants, Playback Position, the live queue,
// reconnecting after the API restarts, and moving on when a Set ends.
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

import { chromium } from "playwright";

import {
  freePort,
  runInOrder,
  signInWithKey,
  startApi,
  startPreview,
  waitFor,
  waitUntil,
} from "./helpers.mjs";

const root = path.resolve(import.meta.dirname, "../../..");
const artifacts = path.join(root, ".cache/web-player");
const devicePort = await freePort();
const webPort = await freePort();
const apiUrl = `http://127.0.0.1:${devicePort}`;
const webUrl = `http://127.0.0.1:${webPort}`;
const key = randomBytes(24).toString("base64url");
const otherKey = randomBytes(24).toString("base64url");

// The same Person from a second client, as another device would call the API.
const api = async (method, route, body, token = key) => {
  const init = {
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/json",
    },
    method,
  };

  if (body !== undefined) {
    init.body = JSON.stringify(body);
  }

  const response = await fetch(`${apiUrl}${route}`, init);
  assert.ok(response.ok, `${method} ${route} answered ${response.status}`);

  return response.status === 204 ? null : await response.json();
};

const dataDirectory = await mkdtemp(path.join(tmpdir(), "orbis-player-"));

await writeFile(
  path.join(dataDirectory, "devices.json"),
  JSON.stringify({
    keys: [
      {
        addedAt: new Date().toISOString(),
        id: "other-key",
        label: "Other Person",
        lastUsedAt: null,
        personId: "other",
        scope: "daily",
        tokenHash: createHash("sha256").update(otherKey).digest("hex"),
      },
      {
        addedAt: new Date().toISOString(),
        id: "journey-key",
        label: "Player journey",
        lastUsedAt: null,
        personId: "host",
        scope: "daily",
        tokenHash: createHash("sha256").update(key).digest("hex"),
      },
    ],
    people: [
      { autoDownload: false, id: "host", removed: false, username: "host" },
      { autoDownload: false, id: "other", removed: false, username: "other" },
    ],
    version: 2,
  })
);

const apiOptions = { dataDirectory, origin: webUrl, port: devicePort };
let server = startApi(apiOptions);
const web = startPreview({ apiUrl, port: webPort });

const steps = [];
const step = (name, detail = {}) => steps.push({ name, ...detail });

try {
  await Promise.all([
    waitFor(`${apiUrl}/health`, server),
    waitFor(webUrl, web),
  ]);
  await mkdir(artifacts, { recursive: true });

  // Two Sets with kept audio, saved from "another device".
  const sets = {};
  await runInOrder(
    [
      ["First set", "https://www.youtube.com/watch?v=aaaaaaaaaaa"],
      ["Second set", "https://www.youtube.com/watch?v=bbbbbbbbbbb"],
    ],
    async ([name, link]) => {
      const saved = await api("POST", "/sets", { url: link });
      await api("PATCH", `/sets/${saved.id}/title`, { title: name });
      await api("POST", `/sets/${saved.id}/audio/download`);
      sets[name] = saved.id;
    }
  );
  await waitUntil(async () => {
    const { sets: library } = await api("GET", "/sets");

    return library.every((set) => set.downloadState === "ready");
  }, "the Downloads did not finish");
  step("two Sets with kept audio are in the Library");

  const browser = await chromium.launch({ headless: true });

  try {
    const page = await browser.newPage();
    const violations = [];
    const eventRequests = [];
    page.on("request", (request) => {
      const url = new URL(request.url());
      assert.ok(!url.search.includes(key));

      if (url.pathname === "/events") {
        assert.equal(url.search, "?changes=1");
        assert.equal(request.headers().authorization, `Bearer ${key}`);
        eventRequests.push({ bearerHeader: true, path: "/events" });
      }
    });
    await page.exposeFunction("reportViolation", (text) =>
      violations.push(text)
    );
    await page.addInitScript(() => {
      document.addEventListener("securitypolicyviolation", (event) => {
        window.reportViolation(
          `${event.violatedDirective} ${event.blockedURI}`
        );
      });
    });
    const positionReports = [];
    page.on("response", (response) => {
      if (response.url().endsWith("/position")) {
        positionReports.push(response.status());
      }
    });
    const audio = page.getByRole("region", { name: "Audio player" });

    const audioState = () =>
      page.evaluate(() => {
        const element = document.querySelector("audio");

        return element
          ? {
              currentTime: element.currentTime,
              paused: element.paused,
              src: element.currentSrc,
            }
          : null;
      });

    await signInWithKey(page, webUrl, key);
    await page.getByRole("heading", { name: "Library" }).waitFor();

    await page.getByRole("button", { name: "Actions for First set" }).click();
    await page.getByRole("menuitem", { exact: true, name: "Play" }).click();
    await audio.getByText("First set").waitFor();
    await waitUntil(async () => {
      const state = await audioState();

      return state !== null && !state.paused && state.currentTime > 0.3;
    }, "the audio did not start");
    const started = await audioState();
    assert.match(
      started.src,
      new RegExp(`^${apiUrl}/sets/${sets["First set"]}/audio\\?grant=`, "u")
    );
    await page.screenshot({ path: path.join(artifacts, "playing.png") });
    step("Play streams the Set from the API through a stream grant");

    await page.evaluate(() => {
      const element = document.querySelector("audio");

      if (element) {
        element.currentTime = 5;
        element.pause();
      }
    });
    await waitUntil(
      async () => {
        const { sets: library } = await api("GET", "/sets");
        const first = library.find((set) => set.id === sets["First set"]);

        return first.playbackPositionSeconds > 0;
      },
      `pausing did not report the Playback Position: ${JSON.stringify(positionReports)}`
    );
    step("pausing saves the Playback Position on the server");
    let failAudio = true;
    let grants = 0;
    page.on("request", (request) => {
      if (new URL(request.url()).pathname.endsWith("/audio/grant")) {
        grants += 1;
      }
    });
    await page.route("**/audio?grant=*", (route) => {
      if (failAudio) {
        failAudio = false;

        return route.abort("failed");
      }

      return route.continue();
    });
    await page.getByRole("button", { name: "Actions for First set" }).click();
    await page.getByRole("menuitem", { exact: true, name: "Play" }).click();
    await audio.getByText("The audio could not load.").waitFor();
    const beforeRetry = grants;
    await audio.getByRole("button", { name: "Retry audio" }).click();
    await waitUntil(async () => {
      const state = await audioState();

      return state !== null && !state.paused && state.currentTime >= 4.5;
    }, "retry did not resume the caller's Playback Position");
    assert.equal(grants, beforeRetry + 1);
    await page.unroute("**/audio?grant=*");
    await page.screenshot({
      path: path.join(artifacts, "retried-at-saved-position.png"),
    });
    step(
      "Retry audio obtains a fresh grant and resumes the caller's saved position"
    );

    // The fixture is 30 s long. Played on through the steps below, the First set can reach its
    // end on a busy host before the test seeks it there (PAL-3473), so it waits paused, and its
    // pause's save is answered before the API stops.
    const firstPosition = `/sets/${sets["First set"]}/position`;
    const firstSaves = [];
    page.on("response", (response) => {
      if (response.url().endsWith(firstPosition)) {
        firstSaves.push({
          ok: response.ok(),
          seconds: response.request().postDataJSON().seconds,
        });
      }
    });

    const pausedAt = await page.evaluate(() => {
      const element = document.querySelector("audio");
      element.pause();

      return element.currentTime;
    });

    await waitUntil(
      () =>
        firstSaves.some(
          (saved) => saved.ok && Math.abs(saved.seconds - pausedAt) < 0.01
        ),
      `the pause at ${pausedAt} s was not saved: ${JSON.stringify(firstSaves)}`
    );

    await page.getByRole("button", { name: "Actions for Second set" }).click();
    await page.getByRole("menuitem", { name: "Add to queue" }).click();
    await page.getByRole("link", { exact: true, name: "Queue" }).click();
    const queue = page.getByRole("region", { name: "Listening queue" });
    await queue.getByText("Now: First set").waitFor();
    await queue.getByRole("button", { name: "Play Second set" }).waitFor();
    step("Add to queue puts the Set after the one playing");

    const privateSet = await api(
      "POST",
      "/sets",
      {
        title: "Private other music",
        url: "https://www.youtube.com/watch?v=ccccccccccc",
      },
      otherKey
    );

    await api(
      "POST",
      `/sets/${privateSet.id}/audio/download`,
      undefined,
      otherKey
    );
    await waitUntil(async () => {
      const state = await api(
        "GET",
        `/sets/${privateSet.id}/audio/state`,
        undefined,
        otherKey
      );

      return state.state === "ready";
    }, "the private Download did not finish");
    await api("PUT", "/queue/active", { setId: privateSet.id }, otherKey);
    await page.waitForTimeout(300);
    assert.equal(await queue.getByText("Private other music").count(), 0);

    const remotePlaylist = await api("POST", "/playlists", {
      name: "Remote playlist",
    });

    await api("PUT", `/playlists/${remotePlaylist.id}/sets`, {
      setIds: [sets["First set"], sets["Second set"]],
    });
    await api("PUT", "/queue/playlist", { playlistId: remotePlaylist.id });
    await queue.getByText("Now: First set").waitFor();
    await queue.getByRole("button", { name: "Play Second set" }).waitFor();
    assert.ok(eventRequests.length > 0);
    step(
      "remote Playlist enqueue arrives through bearer-authenticated events and another Person's queue stays hidden"
    );

    await api("PUT", "/queue/active", { setId: sets["Second set"] });
    await queue.getByText("Now: Second set").waitFor();
    await page.screenshot({
      path: path.join(artifacts, "queue-from-other-client.png"),
    });
    step("a change from another client shows without a reload");

    server.kill("SIGTERM");
    await page.getByText("Reconnecting…").waitFor();

    // A reload while the API is down, as a `changed` frame's can be, keeps the
    // page and its live stream instead of the "could not be reached" problem.
    const reload = page.waitForEvent("requestfailed", (request) =>
      request.url().endsWith("/me")
    );

    await page.getByRole("link", { exact: true, name: "Queue" }).click();
    await reload;
    await queue.getByText("Now: Second set").waitFor();
    await page.getByText("Reconnecting…").waitFor();
    await page.screenshot({
      path: path.join(artifacts, "queue-reload-while-api-down.png"),
    });
    assert.equal(await page.getByText("Orbis could not be reached").count(), 0);

    const reconnected = page.waitForResponse(
      (response) =>
        new URL(response.url()).pathname === "/events" && response.ok()
    );

    server = startApi(apiOptions);
    await waitFor(`${apiUrl}/health`, server);
    await reconnected;
    // Playing the First set drops the Second set it replaces (PAL-2128), so
    // the Second set is queued again for the completion below to start.
    await api("PUT", "/queue/active", { setId: sets["First set"] });
    await api("POST", "/queue/entries", {
      placement: "end",
      setId: sets["Second set"],
    });
    await queue.getByText("Now: First set").waitFor({ timeout: 15_000 });
    await page.getByText("Reconnecting…").waitFor({ state: "hidden" });
    // The error page would have replaced the shell and its live stream, so the queue's change
    // above also shows that the reload while the API was down kept the page.
    assert.equal(await page.getByText("Orbis could not be reached").count(), 0);
    await page.screenshot({
      path: path.join(artifacts, "queue-after-reconnect.png"),
    });
    step("the queue reconnects after the API restarts");

    // The First set plays on from its pause. Its resume reads the queue with the element paused,
    // so it plays once its time moves.
    await page.evaluate(() => document.querySelector("audio").play());
    await waitUntil(async () => {
      const state = await audioState();

      return !state.paused && state.currentTime > pausedAt + 0.3;
    }, "the First set did not play on from its pause");

    // A slow save: each Playback Position the player reports for the First set, other than the
    // start, is held until the Set ends. The seek below reports the place near the end, and the
    // Set ends 0.3 s after it.
    // The handle keeps the First set's element after the next Set replaces it.
    const firstAudio = await page.evaluateHandle(() =>
      document.querySelector("audio")
    );

    const ended = page.waitForFunction((element) => element.ended, firstAudio);
    const lateSaves = [];
    const lateAnswers = [];
    await page.route(`**${firstPosition}`, async (route) => {
      const { seconds } = route.request().postDataJSON();

      if (seconds > 0) {
        lateSaves.push(seconds);
        lateAnswers.push(route.request().response());
        await ended;
      }

      await route.continue();
    });
    // A dropped request: the first completion the player sends gets no answer.
    let droppedCompletions = 0;
    await page.route("**/queue/completion", async (route) => {
      if (droppedCompletions === 0) {
        droppedCompletions += 1;
        await route.abort("failed");

        return;
      }

      await route.continue();
    });
    await page.evaluate(() => {
      const element = document.querySelector("audio");

      if (element) {
        element.currentTime = Math.max(0, element.duration - 0.3);
        void element.play();
      }
    });
    await audio.getByText("Second set").waitFor({ timeout: 15_000 });
    assert.equal(droppedCompletions, 1);
    await page.unroute("**/queue/completion");
    await waitUntil(async () => {
      const state = await audioState();

      return state?.src.includes(`/sets/${sets["Second set"]}/audio`);
    }, "the next Set did not start");
    const { queue: after } = await api("GET", "/queue");
    assert.equal(after.activeSetId, sets["Second set"]);
    step(
      "when a Set ends, the next one in the queue plays, though the first completion was dropped"
    );

    assert.ok(
      lateSaves.length > 0,
      "the player reported no place near the end"
    );
    // Every save that was still out when the Set ended has its answer, so each one has landed.
    const answers = await Promise.all(lateAnswers);
    assert.ok(
      answers.every((answer) => answer?.ok()),
      "a held save was refused"
    );
    const { sets: finishedLibrary } = await api("GET", "/sets");
    assert.equal(
      finishedLibrary.find((set) => set.id === sets["First set"])
        .playbackPositionSeconds,
      0,
      `a save that left late (${lateSaves.join(", ")} s) landed after the completion`
    );
    await page.unroute(`**${firstPosition}`);
    step(
      "a finished Set starts from the beginning, even when a save was slow",
      {
        lateSaves,
      }
    );

    // The Second set plays from its start. Playing another Set removes its `<audio>` element
    // with no pause, so the place it had reached is saved when the other Set starts.
    await waitUntil(async () => {
      const state = await audioState();

      return state !== null && !state.paused && state.currentTime >= 3;
    }, "the Second set did not play for 3 s");
    await page.getByRole("link", { exact: true, name: "Library" }).click();
    await page.getByRole("button", { name: "Actions for First set" }).click();
    await page.getByRole("menuitem", { exact: true, name: "Play" }).click();
    await waitUntil(async () => {
      const state = await audioState();

      return state?.src.includes(`/sets/${sets["First set"]}/audio`);
    }, "the First set did not start again");
    await waitUntil(async () => {
      const { sets: library } = await api("GET", "/sets");
      const second = library.find((set) => set.id === sets["Second set"]);

      return second.playbackPositionSeconds >= 3;
    }, "playing another Set did not save the place of the Set that was playing");
    step("playing another Set saves the place of the Set that was playing");

    // The First set ends and its first completion is dropped again. While the player waits to
    // send it again, the person plays the Second set. The second completion is held until that
    // Set plays, so its answer arrives after the person's choice.
    let completions = 0;
    const dropped = Promise.withResolvers();
    const chosen = Promise.withResolvers();
    await page.route("**/queue/completion", async (route) => {
      completions += 1;

      if (completions === 1) {
        await route.abort("failed");
        dropped.resolve();

        return;
      }

      await chosen.promise;
      await route.continue();
    });
    // The First set's source just changed, so its duration is NaN until its metadata loads.
    await page.waitForFunction(() =>
      Number.isFinite(document.querySelector("audio")?.duration)
    );
    await page.evaluate(() => {
      const element = document.querySelector("audio");

      if (element) {
        element.currentTime = Math.max(0, element.duration - 0.3);
      }
    });
    await dropped.promise;
    await page.getByRole("button", { name: "Actions for Second set" }).click();
    await page.getByRole("menuitem", { exact: true, name: "Play" }).click();
    await waitUntil(async () => {
      const state = await audioState();

      return state?.src.includes(`/sets/${sets["Second set"]}/audio`);
    }, "the Set the person chose did not start");
    const grantsForChoice = grants;

    const answered = page.waitForResponse((response) =>
      response.url().endsWith("/queue/completion")
    );

    chosen.resolve();
    await answered;
    await delay(500);
    assert.equal(
      grants,
      grantsForChoice,
      "a late completion started the Set the person chose a second time"
    );
    await page.unroute("**/queue/completion");
    step("a Set chosen while a completion is out keeps playing");

    // That completion arrived for a Set that was no longer active, so the server kept its place;
    // the player's save of 0 must have reset it, or its next play ends at once.
    await waitUntil(async () => {
      const { sets: library } = await api("GET", "/sets");
      const first = library.find((set) => set.id === sets["First set"]);

      return first.playbackPositionSeconds === 0;
    }, "a Set that ended while another Set was chosen kept its last second");
    step("a Set that ended while another Set was chosen starts again from 0");

    assert.deepEqual(violations, []);
    step("no Content Security Policy violations");
  } finally {
    await browser.close();
  }

  await writeFile(
    path.join(artifacts, "result.json"),
    `${JSON.stringify({ apiUrl, steps, webUrl }, null, 2)}\n`
  );
  console.log(
    `player journey passed: ${steps.length} steps, artifacts in ${artifacts}`
  );
} finally {
  server.kill("SIGTERM");
  web.kill("SIGTERM");
  await rm(dataDirectory, { force: true, recursive: true });
}
