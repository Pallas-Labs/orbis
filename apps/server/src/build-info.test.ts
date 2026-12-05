import { expect, test } from "bun:test";

import serverPackage from "../package.json" with { type: "json" };
import { buildInfo, commitFromEnvironment } from "./build-info.js";

test("a host names its commit in ORBIS_COMMIT, then GIT_COMMIT, else unknown", () => {
  expect(commitFromEnvironment({ GIT_COMMIT: "b", ORBIS_COMMIT: "a" })).toBe(
    "a"
  );
  expect(commitFromEnvironment({ GIT_COMMIT: " b ", ORBIS_COMMIT: " " })).toBe(
    "b"
  );
  expect(commitFromEnvironment({})).toBe("unknown");
  expect(buildInfo("")).toEqual({
    commit: "unknown",
    version: serverPackage.version,
  });
});
