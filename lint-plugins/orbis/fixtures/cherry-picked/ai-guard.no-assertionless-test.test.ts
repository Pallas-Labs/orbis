import { it } from "bun:test";

it("adds", () => {
  // ✗
  const sum = 1 + 1;
  void sum;
});
