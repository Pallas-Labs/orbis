import { expect, it } from "bun:test";
import { mkdtempSync } from "node:fs";
import path from "node:path";

it("writes a file", () => {
  const directory = mkdtempSync(path.join(import.meta.dirname, "tmp-")); // ✗
  expect(directory).toContain("tmp-");
});
