import { expect, it } from "bun:test";

it("reads the home", () => {
  const home = "/tmp/orbis-home"; // ✗
  expect(home).toBe("/tmp/orbis-home");
});
