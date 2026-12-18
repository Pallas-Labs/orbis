/**
 * Times the Group's first request after an idle pause. Each round waits, times
 * one `GET <api>/health`, then times one warm call right after it. Prints the
 * time to first byte of each call, the connection's share of it, the Group's
 * share when the Worker reports one in `Server-Timing`, and the p50 of each
 * kind. Sends no key.
 *
 *   bun scripts/group-cold-start.ts https://orbis.p11a.xyz/api [--rounds 5] [--idle 300]
 *
 * curl does the timing so that TCP and TLS show apart from the Worker's time.
 */
import { setTimeout as wait } from "node:timers/promises";
import { parseArgs } from "node:util";

interface Timing {
  /** Seconds from the start until the TLS handshake ended. */
  readonly connect: number;
  /** Seconds the Worker waited on the Group, or null when it reports none. */
  readonly group: number | null;
  readonly status: number;
  /** Seconds from the start until the first response byte. */
  readonly ttfb: number;
}

const usage =
  "usage: bun scripts/group-cold-start.ts <api URL> [--rounds 5] [--idle 300]";

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: {
    idle: { default: "300", type: "string" },
    rounds: { default: "5", type: "string" },
  },
});

const [base] = positionals;
const rounds = Number(values.rounds);
const idleSeconds = Number(values.idle);

if (
  base === undefined ||
  URL.parse(base) === null ||
  !Number.isInteger(rounds) ||
  rounds < 1 ||
  !Number.isFinite(idleSeconds) ||
  idleSeconds < 0
) {
  console.error(usage);
  process.exit(2);
}

const health = `${base.replace(/\/+$/u, "")}/health`;

/** One fresh connection per call, as a client that has been idle opens. */
const time = async (): Promise<Timing> => {
  const curl = Bun.spawn(
    [
      "curl",
      "--silent",
      "--show-error",
      "--output",
      "/dev/null",
      "--write-out",
      "%{http_code} %{time_appconnect} %{time_connect} %{time_starttransfer} %header{server-timing}",
      health,
    ],
    { stderr: "inherit", stdout: "pipe" }
  );

  const [output, code] = await Promise.all([
    new Response(curl.stdout).text(),
    curl.exited,
  ]);

  if (code !== 0) {
    throw new Error(`curl exited ${code}`);
  }

  const [status, tls, tcp, ttfb] = output.trim().split(" ").map(Number);
  const group = /group;dur=(?<ms>\d+(?:\.\d+)?)/u.exec(output)?.groups?.ms;

  return {
    // http:// has no TLS step, so curl reports 0 for it.
    connect: tls === 0 ? (tcp ?? 0) : (tls ?? 0),
    group: group === undefined ? null : Number(group) / 1000,
    status: status ?? 0,
    ttfb: ttfb ?? 0,
  };
};

const p50 = (samples: readonly number[]) => {
  const sorted = samples.toSorted((left, right) => left - right);
  const middle = Math.floor(sorted.length / 2);

  return sorted.length % 2 === 1
    ? (sorted[middle] ?? 0)
    : ((sorted[middle - 1] ?? 0) + (sorted[middle] ?? 0)) / 2;
};

const seconds = (value: number) => value.toFixed(3);

const describe = (timing: Timing) =>
  `ttfb ${seconds(timing.ttfb)} s (connect ${seconds(timing.connect)} s, server ${seconds(timing.ttfb - timing.connect)} s${timing.group === null ? "" : `, group ${seconds(timing.group)} s`}, status ${timing.status})`;

const summary = (label: string, timings: readonly Timing[]) => {
  const groups = timings.flatMap((timing) =>
    timing.group === null ? [] : [timing.group]
  );

  const group =
    groups.length === timings.length ? `, group ${seconds(p50(groups))} s` : "";

  return `${label} p50 ttfb ${seconds(p50(timings.map((timing) => timing.ttfb)))} s, server ${seconds(p50(timings.map((timing) => timing.ttfb - timing.connect)))} s${group}`;
};

const waitIdle = async () => {
  await wait(idleSeconds * 1000);
};

const runRounds = async (
  left: number,
  cold: Timing[],
  warm: Timing[]
): Promise<void> => {
  if (left === 0) {
    return;
  }

  const round = rounds - left + 1;
  console.log(`round ${round}: waiting ${idleSeconds} s`);
  await waitIdle();
  const first = await time();
  const next = await time();
  cold.push(first);
  warm.push(next);
  console.log(`round ${round}: cold ${describe(first)}`);
  console.log(`round ${round}: warm ${describe(next)}`);
  await runRounds(left - 1, cold, warm);
};

console.log(
  `${health}: ${rounds} rounds, ${idleSeconds} s idle, started ${new Date().toISOString()}`
);

const cold: Timing[] = [];
const warm: Timing[] = [];

await runRounds(rounds, cold, warm);

console.log(summary("cold", cold));

console.log(summary("warm", warm));
