// A real browser, API and SQLite database verify that the Host pastes a Set's Tracklist from the
// Set page (PAL-4130), which ships behind the flag `web-paste-tracklist`. The build compiles the
// flag's declared state in `src/flags.gen.ts`, so while it is off the journey has nothing to
// drive: it says so and passes. With the flag on it pastes, previews, refuses a bad line, saves,
// and checks that a friend's More menu has no Paste Tracklist. Then it does the same on a phone,
// 390 px and 320 px wide, where the dialog must fit what the keyboard leaves (PAL-4380).
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";

import { chromium } from "playwright";

import {
  freePort,
  keyRecord,
  runSql,
  signInWithKey,
  startApi,
  startPreview,
  waitFor,
} from "./helpers.mjs";

const root = path.resolve(import.meta.dirname, "../../..");

const artifacts =
  process.env.PASTE_TRACKLIST_ARTIFACTS ??
  path.join(root, ".cache/web-paste-tracklist");

await mkdir(artifacts, { recursive: true });

const generated = await readFile(
  path.join(root, "apps/web/src/flags.gen.ts"),
  "utf-8"
);

const state = /"web-paste-tracklist": "(?<state>\w+)"/u.exec(generated)?.groups
  ?.state;

if (state !== "on") {
  await writeFile(
    path.join(artifacts, "result.json"),
    JSON.stringify({ ok: true, skipped: `web-paste-tracklist is ${state}` })
  );
  console.log(
    `paste tracklist journey skipped: web-paste-tracklist is ${state}`
  );
  process.exit(0);
}

// The Tracklist from the issue: 24 lines, `To - K` keeps its dash, six Cues share a start.
const TRACKLIST = `0:25 Locked Club - Hey Hui Track
11:25 Dj Babatr - The Club Is My House
14:15 BAVR - Rinsa
26:15 ATRIP - GUMMI
30:45 More Fire Crew - Oi!
34:45 BAVR - Fellas
37:25 Fatboy Slim - Rockafeller Skank
42:45 Skin On Skin - Go Get
53:15 Skepta - That's Not Me (feat. JME)
1:02:50 Dj Babatr - To - K
1:22:36 Skin On Skin - Ooo
1:27:15 Skin On Skin & X CLUB. - Don't F**k Around
1:30:27 Skin On Skin - Slow It Down
1:37:15 Jme - Man Don't Care
1:37:15 Maruwa & Younger Than Me - So Cool (DJ Babatr remix)
1:37:15 ID - Funk Soul Brother edit
1:37:15 Online Narcotics - Drum Hard Drive
1:37:15 Maoupa Mazzocchetti - también (Regal86 remix)
1:37:15 BOWDO - Bring In The Katz
1:37:15 Headhigh - Let Me See You Dance
1:43:00 Skin On Skin - Burn Dem Bridges (Nia Archives Edit)
1:52:09 Skin On Skin - Someone Like You
1:57:18 The Bloody Beetroots feat. Steve Aoki - Warp 1.9
1:58:40 Ben Lewis x Stickyakh - Chrome Steel`;

const dataDirectory = await mkdtemp(path.join(tmpdir(), "orbis-paste-web-"));
const ports = { device: await freePort(), web: await freePort() };
const apiUrl = `http://127.0.0.1:${ports.device}`;
const webUrl = `http://127.0.0.1:${ports.web}`;
const hostKey = randomBytes(24).toString("base64url");
const friendKey = randomBytes(24).toString("base64url");
const steps = [];

/** The height an iPhone 844 px tall has left above its keyboard. */
const ABOVE_KEYBOARD = 508;

/** Lays a keyboard over the page as an iPhone does: only `visualViewport` gets smaller. */
const coverWithKeyboard = async (page) => {
  await page.evaluate((height) => {
    Object.defineProperty(window.visualViewport, "height", {
      configurable: true,
      get: () => height,
    });
    window.visualViewport.dispatchEvent(new Event("resize"));
  }, ABOVE_KEYBOARD);
};

/** Whether the open dialog stands inside `height`, and its title clear of the close button. */
const dialogFits = (page, height) =>
  page.evaluate((visible) => {
    const dialog = document.querySelector("[role=dialog]");
    const box = dialog.getBoundingClientRect();

    const close = dialog
      .querySelector("[data-slot=dialog-close]")
      .getBoundingClientRect();

    const words = document.createRange();
    words.selectNodeContents(dialog.querySelector("[data-slot=dialog-title]"));

    return {
      clearTitle: [...words.getClientRects()].every(
        (line) => line.right <= close.left || line.top >= close.bottom
      ),
      inside: box.top >= 0 && box.bottom <= visible,
      noSideways:
        dialog.scrollWidth <= dialog.clientWidth &&
        document.documentElement.scrollWidth <= window.innerWidth,
    };
  }, height);

const FITS = { clearTitle: true, inside: true, noSideways: true };

/** Pastes, previews and saves on a phone `width` px wide. */
const pasteOnAPhone = async (browser, { setId, width }) => {
  const context = await browser.newContext({
    hasTouch: true,
    isMobile: true,
    viewport: { height: 844, width },
  });

  const page = await context.newPage();

  const shoot = (name) =>
    page.screenshot({
      animations: "disabled",
      path: path.join(artifacts, `phone-${width}-${name}.png`),
    });

  await signInWithKey(page, webUrl, hostKey);
  await page.goto(`${webUrl}/sets/${setId}`);
  await page.getByRole("button", { name: "More" }).last().tap();
  await page.getByRole("menuitem", { name: "Paste Tracklist…" }).tap();
  const dialog = page.getByRole("dialog");
  const text = dialog.getByLabel("Tracklist");
  await text.waitFor();
  assert.deepEqual(await dialogFits(page, 844), FITS);

  const fontSize = await text.evaluate((field) =>
    Number(getComputedStyle(field).fontSize.replace("px", ""))
  );

  assert.ok(fontSize >= 16, `an iPhone zooms into ${fontSize}px text`);

  await text.fill(`${TRACKLIST}\n2:00:02 X - Y`);
  const preview = dialog.getByRole("button", { name: "Preview" });
  await preview.tap();
  await dialog.getByRole("alert").waitFor();
  assert.deepEqual(await dialogFits(page, 844), FITS);
  await shoot("1-refused");

  await coverWithKeyboard(page);
  assert.deepEqual(await dialogFits(page, ABOVE_KEYBOARD), FITS);
  await shoot("2-keyboard");
  await preview.scrollIntoViewIfNeeded();
  const button = await preview.boundingBox();
  assert.ok(
    button.y >= 0 && button.y + button.height <= ABOVE_KEYBOARD,
    `Preview must be reachable above the keyboard: ${JSON.stringify(button)}`
  );
  await shoot("3-keyboard-preview");

  await text.fill(TRACKLIST);
  await preview.tap();
  await dialog
    .getByRole("list", { name: "Preview" })
    .getByRole("listitem")
    .nth(23)
    .waitFor();
  assert.deepEqual(await dialogFits(page, ABOVE_KEYBOARD), FITS);
  await shoot("4-preview");
  await dialog.getByRole("button", { name: "Save" }).tap();
  await dialog.waitFor({ state: "detached" });
  await shoot("5-saved");
  await context.close();
};

const call = async (method, route, payload) => {
  const headers = { authorization: `Bearer ${hostKey}` };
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
      keyRecord("paste-host-key", "Paste journey Host", "host", hostKey),
      keyRecord(
        "paste-friend-key",
        "Paste journey friend",
        "friend",
        friendKey
      ),
    ],
    people: [
      { autoDownload: false, id: "host", removed: false, username: "host" },
      { autoDownload: false, id: "friend", removed: false, username: "friend" },
    ],
    version: 2,
  })
);

const api = startApi({ dataDirectory, origin: webUrl, port: ports.device });
const web = startPreview({ apiUrl, port: ports.web });

try {
  await Promise.all([waitFor(`${apiUrl}/health`, api), waitFor(webUrl, web)]);

  const me = await call("GET", "/me");
  assert.equal(me.host, true, "the seeded key is the Host's");

  const saved = await call("POST", "/sets", {
    title: "Locked Club b2b Skin On Skin",
    url: "https://www.youtube.com/watch?v=lockedclub1",
  });

  // A two-hour Set with a wrong Tracklist from Versos, to paste over.
  runSql(
    dataDirectory,
    `const [id] = args;
     db.query("UPDATE sets SET creator = 'Locked Club', duration_seconds = 7201, tracklist_state = 'ready' WHERE id = ?").run(id);
     const insert = db.query("INSERT INTO set_cues (set_id, position, start_seconds, artist, title, artwork_url) VALUES (?, ?, ?, ?, ?, ?)");
     insert.run(id, 0, 0, "Wrong Artist", "Wrong Opener", null);
     insert.run(id, 1, 754, "Another Artist", "Not In This Set", null);
     insert.run(id, 2, null, "", "Untimed Guess", null);`,
    saved.id
  );
  steps.push("a 2:00:01 Set has three wrong Cues, one untimed with no artist");

  const browser = await chromium.launch({ headless: true });

  try {
    const context = await browser.newContext({
      viewport: { height: 900, width: 1440 },
    });

    const page = await context.newPage();
    await signInWithKey(page, webUrl, hostKey);
    await page.goto(`${webUrl}/sets/${saved.id}`);
    const tracklist = page.getByRole("list", { name: "Tracklist" });
    await tracklist.getByRole("listitem").nth(2).waitFor();

    await page.getByRole("button", { name: "More" }).last().click();
    const pasteItem = page.getByRole("menuitem", { name: "Paste Tracklist…" });
    await pasteItem.waitFor();
    await page.screenshot({
      animations: "disabled",
      path: path.join(artifacts, "1-more-menu.png"),
    });
    steps.push("the Host's More menu offers Paste Tracklist…");

    await pasteItem.click();
    const dialog = page.getByRole("dialog");
    const text = dialog.getByLabel("Tracklist");
    await text.waitFor();
    assert.equal(
      await text.inputValue(),
      "0:00 Wrong Artist - Wrong Opener\n12:34 Another Artist - Not In This Set\nUntimed Guess"
    );
    steps.push("the dialog opens with the current Cues as lines");

    await text.fill(`${TRACKLIST}\n2:00:02 X - Y`);
    await dialog.getByRole("button", { name: "Preview" }).click();
    await dialog
      .getByRole("alert")
      .filter({
        hasText:
          'The start time in line "2:00:02 X - Y" is past the end of the Set.',
      })
      .waitFor();
    await page.screenshot({
      animations: "disabled",
      path: path.join(artifacts, "2-refused-line.png"),
    });
    steps.push("a line past the end of the Set shows the service's message");

    await text.fill("0:25 Glass Harbour");
    await dialog.getByRole("button", { name: "Preview" }).click();
    const preview = dialog.getByRole("list", { name: "Preview" });
    assert.equal(
      await preview.getByRole("listitem").textContent(),
      "0:25Glass Harbour",
      "a line with only a title previews with no dash"
    );
    await dialog.getByRole("button", { name: "Edit" }).click();
    steps.push("a line with only a title previews as its title alone");

    await text.fill(TRACKLIST);
    assert.equal(await dialog.getByRole("alert").count(), 0);
    await page.screenshot({
      animations: "disabled",
      path: path.join(artifacts, "3-pasted.png"),
    });
    await dialog.getByRole("button", { name: "Preview" }).click();
    await preview.getByRole("listitem").nth(23).waitFor();
    assert.equal(await preview.getByRole("listitem").count(), 24);
    await preview
      .getByRole("listitem")
      .filter({ hasText: "Dj Babatr – To - K" })
      .waitFor();
    assert.equal(await dialog.getByRole("alert").count(), 0);
    await page.screenshot({
      animations: "disabled",
      path: path.join(artifacts, "4-preview.png"),
    });
    steps.push("Preview lists 24 Cues; To - K keeps its dash");

    await dialog.getByRole("button", { name: "Save" }).click();
    await dialog.waitFor({ state: "detached" });
    await tracklist
      .getByRole("listitem")
      .filter({ hasText: "Chrome Steel" })
      .waitFor();
    assert.equal(await tracklist.getByRole("listitem").count(), 24);
    await page.screenshot({
      animations: "disabled",
      fullPage: true,
      path: path.join(artifacts, "5-saved.png"),
    });
    const stored = await call("GET", `/sets/${saved.id}/tracklist`);
    assert.equal(stored.cues.length, 24);
    assert.equal(stored.cues[9].title, "To - K");
    steps.push("Save closes the dialog; the page and the service have 24 Cues");

    await page.getByRole("button", { name: "More" }).last().click();
    await pasteItem.click();
    await text.waitFor();
    assert.equal(await text.inputValue(), TRACKLIST);
    await page.keyboard.press("Escape");
    await dialog.waitFor({ state: "detached" });
    steps.push("reopened, the dialog holds the pasted text line for line");

    await pasteOnAPhone(browser, { setId: saved.id, width: 390 });
    await pasteOnAPhone(browser, { setId: saved.id, width: 320 });
    steps.push(
      "on a phone 390 and 320 px wide the dialog fits, also above the keyboard, and saves"
    );

    const friend = await browser.newContext({
      viewport: { height: 900, width: 1440 },
    });

    const friendPage = await friend.newPage();
    await signInWithKey(friendPage, webUrl, friendKey);

    const friendSave = await fetch(`${apiUrl}/sets`, {
      body: JSON.stringify({
        title: "Locked Club b2b Skin On Skin",
        url: "https://www.youtube.com/watch?v=lockedclub1",
      }),
      headers: {
        authorization: `Bearer ${friendKey}`,
        "content-type": "application/json",
      },
      method: "POST",
    });

    assert.ok(friendSave.ok, `friend save: ${friendSave.status}`);
    const friendSaved = await friendSave.json();
    await friendPage.goto(`${webUrl}/sets/${friendSaved.id}`);
    await friendPage.getByRole("button", { name: "More" }).last().click();
    await friendPage.getByRole("menuitem", { name: "Rename…" }).waitFor();
    assert.equal(
      await friendPage
        .getByRole("menuitem", { name: "Paste Tracklist…" })
        .count(),
      0
    );
    steps.push("a friend's More menu has no Paste Tracklist…");
  } finally {
    await browser.close();
  }

  await writeFile(
    path.join(artifacts, "result.json"),
    JSON.stringify({ ok: true, steps }, null, 2)
  );
  console.log(
    `paste tracklist journey passed: ${steps.length} steps, artifacts in ${artifacts}`
  );
} finally {
  api.kill();
  web.kill();
  await rm(dataDirectory, { force: true, recursive: true });
}
