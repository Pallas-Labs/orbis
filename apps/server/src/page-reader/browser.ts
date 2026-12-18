/**
 * Drives `agent-browser` for one page load. Vanta runs it locally with a
 * persistent profile; Anvil runs it over SSH in Parth's desktop session, so he
 * can clear a challenge by hand. A Browserbase session is the same reader with
 * another egress: `AGENT_BROWSER_CDP` carries its connect URL, never argv.
 */
import { Context, Duration, Effect, Layer, Option, Schema } from "effect";

import { BrowserError } from "./browser-error.js";
import type { PageKind } from "./contract.js";

export { BrowserError } from "./browser-error.js";

/** Facts read straight from the DOM by fixed selectors, used only to grade the model. */
const PageEvidenceSchema = Schema.Struct({
  challenge: Schema.Boolean,
  commentCount: Schema.Finite,
  description: Schema.NullOr(Schema.String),
  firstTrack: Schema.NullOr(Schema.String),
  lastTrack: Schema.NullOr(Schema.String),
  timedRows: Schema.Finite,
  trackRows: Schema.Finite,
});

const LoadedPageSchema = Schema.Struct({
  evidence: PageEvidenceSchema,
  text: Schema.String,
  title: Schema.String,
  url: Schema.String,
});

export type LoadedPage = typeof LoadedPageSchema.Type;

/** `agent-browser --json` prints one reply object per command. */
const Done = Schema.fromJsonString(
  Schema.Struct({ success: Schema.Literal(true) })
);

const Evaluated = Schema.fromJsonString(
  Schema.Struct({
    data: Schema.Struct({ result: Schema.fromJsonString(LoadedPageSchema) }),
    success: Schema.Literal(true),
  })
);

export type Egress =
  | { readonly kind: "local"; readonly profile: string }
  | { readonly kind: "ssh"; readonly host: string; readonly profile: string }
  | { readonly kind: "cdp"; readonly connectUrl: string };

export interface BrowserOptions {
  readonly egress: Egress;
  readonly session: string;
  readonly headed?: boolean;
}

export interface BrowserService {
  readonly load: (
    url: string,
    kind: PageKind
  ) => Effect.Effect<LoadedPage, BrowserError>;
}

const MAX_TEXT = 60_000;
const COMMAND_TIMEOUT = Duration.seconds(60);

// The challenge test is Versos's own (browserbase-cdp.ts); the track rows use
// its selectors too, so the grade compares the model with today's parser.
const pageScript = `(() => {
  const challenge = !!document.querySelector('input[name="captcha"],iframe[src*="challenges.cloudflare.com"]') || /access denied|verify you are human|just a moment|attention required/i.test(document.title);
  const rows = Array.from(document.querySelectorAll('#tlTab .tlpItem')).filter((row) => !row.classList.contains('tlpSubTog'));
  const trackName = (row) => {
    const meta = (field) => row.querySelector('meta[itemprop="' + field + '"]')?.getAttribute('content') ?? null;
    return meta('name') ?? row.querySelector('.trackValue')?.textContent?.trim() ?? null;
  };
  const sound = (window.__sc_hydration ?? []).find((entry) => entry.hydratable === 'sound')?.data;
  const cueSeconds = (row) => {
    const value = Number(row.querySelector('input[id$="_cue_seconds"]')?.value ?? Number.NaN);
    return Number.isInteger(value) && value >= 0 ? value : null;
  };
  // Cue times sit in hidden inputs, not in the visible text, so each row carries its own.
  const main = rows.length
    ? { innerText: Array.from(document.querySelectorAll('#tlTab .tlpItem')).map((row) => (row.classList.contains('tlpSubTog') ? '  w/ ' : '') + 'cue=' + (cueSeconds(row) ?? 'none') + ' | ' + row.innerText.replace(/\\s+/g, ' ').trim()).join('\\n') }
    : document.querySelector('.l-listen-wrapper') ?? document.body;
  const comments = Array.from(document.querySelectorAll('.commentItem')).map((item) => item.innerText).join('\\n---\\n');
  return JSON.stringify({
    title: document.title,
    url: location.href,
    text: (main.innerText + (comments ? '\\n\\nCOMMENTS\\n' + comments : '') + (sound?.description ? '\\n\\nDESCRIPTION\\n' + sound.description : '')).slice(0, ${MAX_TEXT}),
    evidence: {
      challenge,
      trackRows: rows.length,
      timedRows: rows.filter((row) => cueSeconds(row) !== null).length,
      firstTrack: rows.length ? trackName(rows[0]) : null,
      lastTrack: rows.length ? trackName(rows[rows.length - 1]) : null,
      description: sound ? (sound.description ?? '') : null,
      commentCount: document.querySelectorAll('.commentItem').length,
    },
  });
})()`;

const quote = (part: string) => `'${part.replaceAll("'", "'\\''")}'`;

/** A browser that closes when the caller's scope ends, so no session outlives the run. */
export const makeBrowser = Effect.fn("Browser.make")(function* makeBrowser(
  options: BrowserOptions
) {
  const { egress, session } = options;

  const base = [
    "--json",
    "--session",
    session,
    ...(egress.kind === "cdp" ? [] : ["--profile", egress.profile]),
    ...(options.headed === true ? ["--headed"] : []),
  ];

  const env =
    egress.kind === "cdp"
      ? { ...process.env, AGENT_BROWSER_CDP: egress.connectUrl }
      : process.env;

  const argv = (args: readonly string[]) =>
    egress.kind === "ssh"
      ? [
          "ssh",
          "-o",
          "BatchMode=yes",
          egress.host,
          // Plain words only: Anvil's login shell is fish. The browser joins
          // Parth's desktop session there.
          `env DISPLAY=:0 WAYLAND_DISPLAY=wayland-0 XDG_RUNTIME_DIR=/run/user/1000 agent-browser ${[...base, ...args].map(quote).join(" ")}`,
        ]
      : ["agent-browser", ...base, ...args];

  const run = <S extends Schema.ConstraintDecoder<unknown>>(
    step: string,
    args: readonly string[],
    reply: S,
    stdin?: string
  ) =>
    Effect.tryPromise({
      catch: (cause) => new BrowserError({ detail: String(cause), step }),
      try: async (signal) => {
        const proc = Bun.spawn(argv(args), {
          env,
          signal,
          stderr: "pipe",
          stdin: stdin === undefined ? "ignore" : new Blob([stdin]),
          stdout: "pipe",
        });

        const [out, err] = await Promise.all([
          new Response(proc.stdout).text(),
          new Response(proc.stderr).text(),
          proc.exited,
        ]);

        return { err, out: out.trim().split("\n").at(-1) ?? "" };
      },
    }).pipe(
      Effect.flatMap(({ err, out }) =>
        Option.match(Schema.decodeUnknownOption(reply)(out), {
          onNone: () =>
            Effect.fail(
              new BrowserError({ detail: (out + err).slice(0, 300), step })
            ),
          onSome: Effect.succeed,
        })
      ),
      Effect.timeoutOrElse({
        duration: COMMAND_TIMEOUT,
        orElse: () =>
          Effect.fail(new BrowserError({ detail: "timed out", step })),
      })
    );

  const wait = (ms: number) => run("wait", ["wait", String(ms)], Done);

  yield* Effect.addFinalizer(() =>
    run("close", ["close"], Done).pipe(Effect.ignore)
  );

  const load = Effect.fn("Browser.load")(function* loadPage(
    url: string,
    kind: PageKind
  ) {
    if (kind === "tracklist") {
      // `open` waits for the load event, which the page's ads hold back for
      // 5-20 s. The rows are in the HTML, so wait only for the new document's
      // DOM. The marker tells the old document from the new one.
      yield* run("open", ["open"], Done);
      yield* run(
        "navigate",
        ["eval", "--stdin"],
        Done,
        `window.__orbisLeaving = true; location.href = ${JSON.stringify(url)}; true`
      );
      yield* run(
        "wait",
        [
          "wait",
          "--fn",
          "!window.__orbisLeaving && document.readyState !== 'loading'",
        ],
        Done
      );
    } else {
      yield* run("open", ["open", url], Done);
      yield* wait(2500);
    }

    if (kind === "soundcloud") {
      // Comments load as the page scrolls.
      yield* Effect.forEach(
        [1, 2, 3],
        () =>
          run("scroll", ["scroll", "down", "4000"], Done).pipe(
            Effect.andThen(wait(1500))
          ),
        { concurrency: 1, discard: true }
      );
    }

    const evaluated = yield* run(
      "read",
      ["eval", "--stdin"],
      Evaluated,
      pageScript
    );

    return evaluated.data.result;
  });

  return { load } satisfies BrowserService;
});

export class Browser extends Context.Service<Browser, BrowserService>()(
  "@orbis/page-reader/Browser"
) {
  static layer(options: BrowserOptions): Layer.Layer<Browser> {
    return Layer.effect(Browser, makeBrowser(options));
  }
}
