// A real browser, API and SQLite database verify the Set page v2 design and its player bar
// (PAL-2295), which ship behind the flag `web-set-page-v2`. The build compiles the flag's
// declared state, so while `flags.json` declares it off the journey has nothing to drive: it
// says so and passes. With the flag on it drives both widths and writes screenshots.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { chromium } from "playwright";

import {
  freePort,
  keyRecord,
  signInWithKey,
  startApi,
  startPreview,
  waitFor,
  waitUntil,
} from "./helpers.mjs";

const root = path.resolve(import.meta.dirname, "../../..");
const artifacts = path.join(root, ".cache/web-set-page-v2");
const { flags } = JSON.parse(
  await readFile(path.join(root, "flags.json"), "utf-8")
);
const state = flags.find((flag) => flag.key === "web-set-page-v2")?.state;
await mkdir(artifacts, { recursive: true });
if (state !== "on") {
  await writeFile(
    path.join(artifacts, "result.json"),
    JSON.stringify({ ok: true, skipped: `web-set-page-v2 is ${state}` })
  );
  console.log(`set page v2 journey skipped: web-set-page-v2 is ${state}`);
  process.exit(0);
}

const dataDirectory = await mkdtemp(path.join(tmpdir(), "orbis-set-v2-web-"));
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

const sql = (script, ...args) =>
  execFileSync("bun", [
    "-e",
    `import { Database } from "bun:sqlite";
     const db = new Database(process.argv[1]);
     const args = JSON.parse(process.argv[2]);
     ${script}
     db.close();`,
    path.join(dataDirectory, "library.sqlite"),
    JSON.stringify(args),
  ]);

/** Artwork drawn in the browser, as a data URL the page's CSP allows. */
const drawArtwork = async (page, hues) => {
  await page.setContent(
    `<body style="margin:0"><div style="width:640px;height:360px;background:
      radial-gradient(60% 80% at 22% 8%,hsl(${hues[0]} 90% 65%),transparent 60%),
      radial-gradient(55% 70% at 78% 0%,hsl(${hues[1]} 90% 60%),transparent 62%),
      radial-gradient(90% 60% at 50% 110%,hsl(${hues[2]} 90% 55%),transparent 60%),
      linear-gradient(#1a1030,#0b0914)"></div></body>`
  );
  const png = await page.locator("div").screenshot({ type: "jpeg" });
  return `data:image/jpeg;base64,${png.toString("base64")}`;
};

/** The `<audio>` element's place, in seconds. */
const audioTime = (page) =>
  page
    .locator('audio[data-slot="audio-player-element"]')
    .evaluate((element) => element.currentTime);

await writeFile(
  path.join(dataDirectory, "devices.json"),
  JSON.stringify({
    keys: [keyRecord("set-v2-web-key", "Set page v2 journey", "host", key)],
    people: [
      { autoDownload: false, id: "host", removed: false, username: "host" },
    ],
    version: 2,
  })
);

const api = startApi({ dataDirectory, origin: webUrl, port: ports.device });
const web = startPreview({ apiUrl, port: ports.web });

try {
  await Promise.all([waitFor(`${apiUrl}/health`, api), waitFor(webUrl, web)]);
  const saved = await Promise.all(
    [
      ["Live at Printworks", "aaaaaaaaaaa"],
      ["Boiler Room London", "bbbbbbbbbbb"],
      ["Dekmantel Festival 2025", "ccccccccccc"],
      ["Essential Mix", "ddddddddddd"],
    ].map(([title, id]) =>
      call("POST", "/sets", {
        title,
        url: `https://www.youtube.com/watch?v=${id}`,
      })
    )
  );
  const [main, played] = saved;
  await call("POST", `/sets/${main.id}/audio/download`);
  await waitUntil(async () => {
    const audio = await call("GET", `/sets/${main.id}/audio/state`);
    return audio.state === "ready";
  }, "audio Download did not finish");
  await call("PATCH", `/sets/${main.id}/tags`, {
    tags: ["live", "modular", "printworks"],
  });

  const browser = await chromium.launch({ headless: true });
  try {
    const drawing = await browser.newPage();
    const artwork = await Promise.all(
      [
        [330, 210, 30],
        [40, 10, 270],
        [160, 220, 90],
        [270, 320, 240],
      ].map((hues) => drawArtwork(drawing, hues))
    );
    await drawing.close();

    sql(
      `const [ids, art] = args;
       const update = db.query("UPDATE sets SET creator = 'Floating Points', creator_id = 'UCfloatingpoints', artwork_url = ?, artwork_large_url = ?, duration_seconds = 30, released_at = '2024-03-09T00:00:00.000Z' WHERE id = ?");
       ids.forEach((id, index) => update.run(art[index], art[index], id));
       db.query("UPDATE sets SET tracklist_state = 'ready' WHERE id = ?").run(ids[0]);
       const cue = db.query("INSERT INTO set_cues (set_id, position, start_seconds, artist, title, artwork_url) VALUES (?, ?, ?, ?, ?, ?)");
       [["Birth4000", 0], ["Ratio", 6], ["Falaise", 12], ["Last Bloom", 18], ["Grammar", 24]]
         .forEach(([title, start], position) => cue.run(ids[0], position, start, "Floating Points", title, null));
       const windows = Array.from({ length: 30 }, (_, second) => second);
       const analysis = {
         bpmCurve: windows.map((seconds) => ({ bpm: 124 + Math.round(seconds / 3), seconds })),
         durationSeconds: 30,
         integratedLufs: -9.6,
         loudnessCurve: windows.map((seconds) => ({ lufs: -16 + 6 * Math.sin(seconds / 5), seconds })),
         medianBpm: 128,
         sections: [
           { bpm: 126, endSeconds: 8, name: "Locked in", startSeconds: 0 },
           { bpm: 128, endSeconds: 16, name: "Lift", startSeconds: 8 },
           { bpm: 134, endSeconds: 24, name: "Peak", startSeconds: 16 },
           { bpm: 124, endSeconds: 30, name: "Close", startSeconds: 24 },
         ],
       };
       db.query("INSERT INTO set_analysis (set_id, analysis, updated_at) VALUES (?, ?, ?)").run(ids[0], JSON.stringify(analysis), new Date().toISOString());
       const listen = db.query("INSERT INTO listens (person_id, set_id, started_at, finished_at) VALUES ('host', ?, ?, ?)");
       listen.run(ids[0], "2026-11-05T20:00:00.000Z", "2026-11-05T22:00:00.000Z");
       listen.run(ids[0], "2026-11-12T20:00:00.000Z", null);`,
      saved.map((set) => set.id),
      artwork
    );
    await call("PUT", `/sets/${played.id}/position`, { seconds: 19 });
    steps.push(
      "four Sets by one creator; the first has audio, five Cues, an analysis, Tags and two Listens"
    );

    const context = await browser.newContext({
      viewport: { height: 900, width: 1440 },
    });
    const page = await context.newPage();
    await signInWithKey(page, webUrl, key);
    await page.goto(`${webUrl}/sets/${main.id}`);
    await page
      .getByRole("heading", { level: 1, name: "Live at Printworks" })
      .waitFor();
    await page.getByRole("link", { name: "Floating Points" }).first().waitFor();
    await page
      .getByRole("button", { name: "128 BPM, About This Set" })
      .waitFor();
    await page
      .getByRole("heading", { name: "More from Floating Points" })
      .waitFor();
    assert.equal(
      await page
        .getByRole("region", { name: "More from Floating Points" })
        .getByRole("listitem")
        .count(),
      3
    );
    await page.getByRole("img", { name: "63% played" }).waitFor();
    await page.getByText("2 listens · last").waitFor();
    assert.equal(
      await page.getByRole("slider", { name: "Seek" }).isDisabled(),
      true
    );
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "desktop-idle.png"),
    });
    steps.push(
      "the page shows the header, tempo chip, More from the creator with progress, Tags and facts; the scrubber waits for Play"
    );

    await page.getByRole("button", { exact: true, name: "Play" }).click();
    const bar = page.getByRole("region", { name: "Audio player" });
    await bar.getByRole("button", { name: "Pause" }).waitFor();
    await page
      .getByRole("button", { exact: true, name: "Pause" })
      .first()
      .waitFor();
    await page
      .getByRole("list", { name: "Tracklist" })
      .getByRole("button", {
        name: "Last Bloom, Floating Points, starts at 0:18",
      })
      .click();
    await page.waitForFunction(() =>
      [...document.querySelectorAll('ol[aria-label="Tracklist"] button')].some(
        (button) =>
          button.getAttribute("aria-current") === "true" &&
          button.textContent?.includes("Last Bloom")
      )
    );
    await bar.getByText("Last Bloom").waitFor();
    await bar.getByText("Floating Points · Live at Printworks").waitFor();
    steps.push(
      "Play sounds the Set; a Cue seeks it, the Tracklist marks it, and the bar names the current track"
    );

    await page
      .getByRole("button", { exact: true, name: "Pause" })
      .first()
      .click();
    await bar.getByRole("button", { name: "Play" }).waitFor();
    const pausedAt = await audioTime(page);
    await page.getByRole("slider", { name: "Seek" }).first().focus();
    await page.keyboard.press("Home");
    await waitUntil(
      async () => (await audioTime(page)) < 1,
      "the page scrubber did not move the audio"
    );
    assert.ok(pausedAt >= 18);
    await bar.getByRole("button", { name: "Play" }).click();
    await bar.getByRole("button", { name: "Pause" }).waitFor();
    steps.push(
      "the page Pause pauses the audio, the page scrubber seeks it, and the bar plays it again"
    );

    await page.getByRole("button", { name: "128 BPM, About This Set" }).click();
    const about = page.getByRole("dialog", { name: "About This Set" });
    await about.getByText("Loud, varied").waitFor();
    await about.getByText("124–134").waitFor();
    await about.getByRole("button", { name: /Peak/u }).click();
    await waitUntil(
      async () => (await audioTime(page)) >= 16,
      "a section did not play from its start"
    );
    await page.waitForFunction(() =>
      [...document.querySelectorAll('[role="dialog"] button')].some(
        (button) =>
          button.getAttribute("aria-current") === "true" &&
          button.textContent?.includes("Peak")
      )
    );
    await page.screenshot({ path: path.join(artifacts, "about-this-set.png") });
    await page.keyboard.press("Escape");
    await about.waitFor({ state: "detached" });
    steps.push(
      "the tempo chip opens About This Set; a section plays from its start and is marked current"
    );

    await page.waitForFunction(() =>
      [...document.querySelectorAll('ol[aria-label="Tracklist"] button')].some(
        (button) =>
          button.getAttribute("aria-current") === "true" &&
          button.textContent?.includes("Last Bloom")
      )
    );
    await page.screenshot({
      path: path.join(artifacts, "desktop-playing.png"),
    });
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "desktop-playing-full.png"),
    });

    await page.getByRole("button", { name: "Play Next" }).click();
    await page
      .getByRole("status")
      .filter({ hasText: "Added to Play Next" })
      .waitFor();
    steps.push("Play Next adds the Set to the Listening Queue");

    await page.setViewportSize({ height: 844, width: 390 });
    await page.getByRole("button", { name: "Tags" }).first().waitFor();
    assert.equal(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= window.innerWidth
      ),
      true
    );
    assert.equal(
      await bar.getByRole("button", { name: "Back 15 seconds" }).isVisible(),
      false
    );
    assert.ok(await bar.getByRole("button", { name: "Pause" }).isVisible());
    await page.evaluate(() => {
      window.scrollTo(0, 0);
    });
    await page.screenshot({ path: path.join(artifacts, "narrow-top.png") });
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "narrow-full.png"),
    });
    steps.push(
      "at 390 wide the page fits, Tags and More sit over the artwork, and the bar is a pill with Pause"
    );

    await page.setViewportSize({ height: 900, width: 1440 });
    await page.goto(`${webUrl}/sets/${played.id}`);
    await page
      .getByRole("heading", { level: 1, name: "Boiler Room London" })
      .waitFor();
    assert.equal(
      await page.getByRole("heading", { name: "Tracklist" }).count(),
      0
    );
    assert.equal(await page.getByRole("button", { name: /BPM/u }).count(), 0);
    await page.getByRole("button", { name: "Keep audio to play" }).waitFor();
    await page.getByRole("button", { name: "More" }).last().click();
    await page.getByRole("menuitem", { name: "Find Tracklist" }).waitFor();
    await page.screenshot({
      fullPage: true,
      path: path.join(artifacts, "desktop-no-tracklist.png"),
    });
    await page.keyboard.press("Escape");
    steps.push(
      "a Set with no Tracklist and no analysis shows neither; More offers Find Tracklist"
    );
  } finally {
    await browser.close();
  }
  await writeFile(
    path.join(artifacts, "result.json"),
    JSON.stringify({ ok: true, steps }, null, 2)
  );
  console.log(
    `set page v2 journey passed: ${steps.length} steps, artifacts in ${artifacts}`
  );
} finally {
  api.kill();
  web.kill();
  await rm(dataDirectory, { force: true, recursive: true });
}
