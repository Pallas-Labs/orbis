import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";

import { deployCommit } from "./commit.ts";

const sha = "0123456789abcdef0123456789abcdef01234567";

test("GIT_COMMIT names the commit before git does", () => {
  expect(
    deployCommit({ env: { GIT_COMMIT: ` ${sha} ` }, gitHead: () => "other" })
  ).toBe(sha);
});

test("without GIT_COMMIT, the deploying checkout's HEAD names it", () => {
  expect(deployCommit({ env: { GIT_COMMIT: "" }, gitHead: () => sha })).toBe(
    sha
  );
});

test("with neither, the commit is unknown", () => {
  expect(deployCommit({ env: {}, gitHead: () => null })).toBe("unknown");
});

const head = () =>
  execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf-8" });

test("in this checkout, git names a full commit", () => {
  expect(deployCommit({ env: {}, gitHead: head })).toMatch(/^[0-9a-f]{40}$/u);
});
