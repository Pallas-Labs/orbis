import { expect, it, vi } from "vitest";

it("waits", async () => {
  const spy = vi.fn();
  spy();
  await expect.poll(() => spy.mock.calls.length).toBe(1); // ✗
});
