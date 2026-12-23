// A real browser, API, and SQLite database verify the Set page and Cue seek.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { chromium } from "playwright";

import {
  freePort,
  runTimesInOrder,
  signInWithKey,
  startApi,
  startPreview,
  waitFor,
  waitUntil,
} from "./helpers.mjs";

// Answers a Tracklist read as pending, as the service does while Versos scans.
let pendingReads = 0;

const answerPending = async (route) => {
  pendingReads += 1;
  const response = await route.fetch();
  const body = await response.json();
  await route.fulfill({ json: { ...body, state: "pending" }, response });
};

/** Follows a page's requests, but for its live stream, which never ends. */
const followRequests = (page) => {
  const open = new Set();
  page.on("request", (sent) => {
    if (new URL(sent.url()).pathname !== "/events") {
      open.add(sent);
    }
  });

  for (const ended of ["requestfinished", "requestfailed"]) {
    page.on(ended, (sent) => open.delete(sent));
  }

  return open;
};

const root = path.resolve(import.meta.dirname, "../../..");
const artifacts = path.join(root, ".cache/web-tracklist");

const dataDirectory = await mkdtemp(
  path.join(tmpdir(), "orbis-tracklist-web-")
);

const ports = { device: await freePort(), web: await freePort() };
const apiUrl = `http://127.0.0.1:${ports.device}`;
const webUrl = `http://127.0.0.1:${ports.web}`;
const key = randomBytes(24).toString("base64url");
const steps = [];

const call = async (method, route, payload) => {
  const headers = { authorization: `Bearer ${key}` };
  const init = { headers, method };

  if (payload !== undefined) {
    headers["content-type"] = "application/json";
    init.body = JSON.stringify(payload);
  }

  const response = await fetch(`${apiUrl}${route}`, init);
  const body = await response.json();
  assert.ok(response.ok, `${method} ${route}: ${response.status}`);

  return body;
};

await writeFile(
  path.join(dataDirectory, "devices.json"),
  JSON.stringify({
    keys: [
      {
        addedAt: new Date().toISOString(),
        id: "tracklist-web-key",
        label: "Tracklist web journey",
        lastUsedAt: null,
        personId: "host",
        scope: "daily",
        tokenHash: createHash("sha256").update(key).digest("hex"),
      },
    ],
    people: [
      { autoDownload: false, id: "host", removed: false, username: "host" },
    ],
    version: 2,
  })
);

const api = startApi({
  dataDirectory,
  origin: webUrl,
  port: ports.device,
});

const web = startPreview({ apiUrl, port: ports.web });

try {
  await Promise.all([waitFor(`${apiUrl}/health`, api), waitFor(webUrl, web)]);
  await mkdir(artifacts, { recursive: true });

  const saved = await call("POST", "/sets", {
    title: "Tracklist journey Set",
    url: "https://www.youtube.com/watch?v=abcdefghijk",
  });

  await call("POST", `/sets/${saved.id}/audio/download`);
  await waitUntil(async () => {
    const state = await call("GET", `/sets/${saved.id}/audio/state`);

    return state.state === "ready";
  }, "audio Download did not finish");

  execFileSync("bun", [
    "-e",
    `import { Database } from "bun:sqlite";
     const db = new Database(process.argv[1]);
     db.query("UPDATE sets SET tracklist_state = 'ready' WHERE id = ?").run(process.argv[2]);
     const insert = db.query("INSERT INTO set_cues (set_id, position, start_seconds, artist, title, artwork_url) VALUES (?, ?, ?, ?, ?, ?)");
     insert.run(process.argv[2], 0, 0, "First Artist", "Opening", null);
     insert.run(process.argv[2], 1, 12, "Second Artist", "Middle", null);
     insert.run(process.argv[2], 2, null, "Third Artist", "Untimed", null);
     db.close();`,
    path.join(dataDirectory, "library.sqlite"),
    saved.id,
  ]);
  steps.push("a saved Set has playable audio and three persisted Cues");

  const browser = await chromium.launch({ headless: true });

  try {
    const context = await browser.newContext();
    const page = await context.newPage();
    await signInWithKey(page, webUrl, key);
    await page.getByRole("heading", { name: "Library" }).waitFor();
    await page.getByRole("link", { name: "Tracklist journey Set" }).click();
    await page.waitForURL(`${webUrl}/sets/${saved.id}`);
    const list = page.getByRole("list", { name: "Tracklist" });
    await list
      .getByRole("button", { name: "Middle, Second Artist, starts at 0:12" })
      .waitFor();
    assert.equal(await list.getByRole("listitem").count(), 3);
    assert.equal(await list.getByRole("button").count(), 2);
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "set-tracklist.png"),
    });
    steps.push("Set page shows three Cues; the untimed Cue is not a button");

    const firstPlayHeld = Promise.withResolvers();
    const firstPlayObserved = Promise.withResolvers();
    const firstPlayDelivered = Promise.withResolvers();
    let playResponses = 0;
    await page.route("**/queue/active", async (route) => {
      const response = await route.fetch();
      playResponses += 1;
      const responseNumber = playResponses;

      if (responseNumber === 1) {
        firstPlayObserved.resolve();
        await firstPlayHeld.promise;
      }

      await route.fulfill({ response });

      if (responseNumber === 1) {
        firstPlayDelivered.resolve();
      }
    });
    await list
      .getByRole("button", { name: "Opening, First Artist, starts at 0:00" })
      .click();
    await firstPlayObserved.promise;
    await list
      .getByRole("button", { name: "Middle, Second Artist, starts at 0:12" })
      .click();
    const audio = page.locator('audio[data-slot="audio-player-element"]');
    await audio.waitFor({ state: "attached" });
    await page.waitForFunction(() => {
      const element = document.querySelector(
        'audio[data-slot="audio-player-element"]'
      );

      return element && element.currentTime >= 12;
    });
    await page.waitForFunction(() =>
      [...document.querySelectorAll('ol[aria-label="Tracklist"] button')].some(
        (button) =>
          button.getAttribute("aria-current") === "true" &&
          button.textContent?.includes("Middle")
      )
    );
    firstPlayHeld.resolve();
    await firstPlayDelivered.promise;
    await page.waitForTimeout(200);
    assert.ok(await audio.evaluate((element) => element.currentTime >= 12));
    assert.equal(
      await list
        .getByRole("button", { name: "Middle, Second Artist, starts at 0:12" })
        .getAttribute("aria-current"),
      "true"
    );
    await page.unroute("**/queue/active");
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "cue-playing.png"),
    });
    steps.push("the latest rapid Cue tap wins and seeks audio to 12 seconds");

    const opening = list.getByRole("button", {
      name: "Opening, First Artist, starts at 0:00",
    });

    await opening.focus();
    await page.keyboard.press("Enter");
    await page.waitForFunction(() => {
      const element = document.querySelector(
        'audio[data-slot="audio-player-element"]'
      );

      return element && element.currentTime < 2;
    });
    steps.push("a keyboard user can activate a Cue");

    await page.setViewportSize({ height: 812, width: 375 });
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "phone-tracklist.png"),
    });
    assert.equal(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= window.innerWidth
      ),
      true
    );
    steps.push("Tracklist fits phone width");

    await page.setViewportSize({ height: 900, width: 1280 });
    // The Set page offers the refresh in its More menu: Refresh Tracklist with Cues, else Find.
    const more = page.getByRole("button", { name: "More" }).last();

    const menuItem = async (name) => {
      await more.click();
      const item = page.getByRole("menuitem", { name });
      await item.waitFor();

      return item;
    };

    const closeMenu = async (item) => {
      await page.keyboard.press("Escape");
      await item.waitFor({ state: "detached" });
    };

    await closeMenu(await menuItem("Refresh Tracklist"));
    // The journey's API has no Versos, so the refresh settles at once. Routed reads answer
    // pending until the page shows it, which is what a person sees while Versos scans. The page
    // and the player bar both read the Tracklist, so one routed read is not enough.
    const tracklistRoute = `**/sets/${saved.id}/tracklist`;
    await page.route(tracklistRoute, answerPending);
    // From here the journey can move the page's clock on; it still runs by itself.
    await page.clock.install();

    const refreshed = page.waitForResponse(
      (response) =>
        response.url().endsWith(`/sets/${saved.id}/tracklist/retry`) &&
        response.request().method() === "POST"
    );

    const refreshItem = await menuItem("Refresh Tracklist");
    await refreshItem.click();
    const refreshResponse = await refreshed;
    assert.equal(refreshResponse.status(), 200);
    await page
      .getByRole("status")
      .filter({ hasText: "Finding tracklist…" })
      .waitFor();
    assert.equal(await list.getByRole("listitem").count(), 3);
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "tracklist-refreshing.png"),
    });
    // A scan can take minutes, so an open page reads less and less often.
    pendingReads = 0;

    const openRequests = followRequests(page);
    await runTimesInOrder(30, async () => {
      await page.clock.runFor(2000);
      await waitUntil(async () => {
        // The page answers once it has sent what its last answer led to.
        await page.evaluate(() => document.readyState);

        return openRequests.size === 0;
      }, "the page's reads did not end");
    });

    // A read every two seconds would be about 60, since the page and the player both read.
    assert.ok(
      pendingReads > 0 && pendingReads <= 15,
      `${pendingReads} reads in a minute`
    );
    await page.unroute(tracklistRoute, answerPending);
    await page.clock.runFor("00:30");
    await page
      .getByRole("status")
      .filter({ hasText: "Finding tracklist…" })
      .waitFor({ state: "detached" });
    assert.equal(await list.getByRole("listitem").count(), 3);
    await closeMenu(await menuItem("Refresh Tracklist"));
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "tracklist-refresh.png"),
    });
    steps.push(
      "a ready Tracklist refreshes, keeps its Cues while pending, and stays ready when the scan finds none",
      "an open page reads a pending Tracklist less and less often"
    );

    await page.route(
      `**/sets/${saved.id}/tracklist`,
      (route) => route.fulfill({ body: "unavailable", status: 503 }),
      { times: 1 }
    );
    await page.reload();
    await page.getByRole("button", { name: "Try again" }).click();
    await list.getByRole("listitem").first().waitFor();
    steps.push(
      "a failed Tracklist load can be retried without requesting a new analysis"
    );

    execFileSync("bun", [
      "-e",
      `import { Database } from "bun:sqlite";
       const db = new Database(process.argv[1]);
       db.query("UPDATE sets SET tracklist_state = 'failed' WHERE id = ?").run(process.argv[2]);
       db.query("DELETE FROM set_cues WHERE set_id = ?").run(process.argv[2]);
       db.close();`,
      path.join(dataDirectory, "library.sqlite"),
      saved.id,
    ]);
    await page.reload();
    await list.waitFor({ state: "detached" });

    const retried = page.waitForResponse(
      (response) =>
        response.url().endsWith(`/sets/${saved.id}/tracklist/retry`) &&
        response.request().method() === "POST"
    );

    const findItem = await menuItem("Find Tracklist");
    await findItem.click();
    const response = await retried;
    assert.equal(response.status(), 200);
    // Without a description or Versos, the search finds no Tracklist, so More offers it again.
    await closeMenu(await menuItem("Find Tracklist"));
    assert.equal(await list.count(), 0);
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "tracklist-none.png"),
    });
    steps.push(
      "a failed Tracklist shows no section; Find Tracklist searches again and is offered again"
    );
  } finally {
    await browser.close();
  }

  await writeFile(
    path.join(artifacts, "result.json"),
    JSON.stringify({ ok: true, steps }, null, 2)
  );
  console.log(
    `tracklist journey passed: ${steps.length} steps, artifacts in ${artifacts}`
  );
} finally {
  api.kill();
  web.kill();
  await rm(dataDirectory, { force: true, recursive: true });
}
