import { expect, it } from "bun:test";

it("checks", () => {
  const value = Math.random();
  if (value > 0) {
    expect(value).toBeGreaterThan(0); // ✗
  }
});
