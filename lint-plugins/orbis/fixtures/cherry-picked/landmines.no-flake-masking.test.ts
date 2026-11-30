import { expect, it, vi } from "vitest";

vi.setConfig({ testTimeout: 60_000 }); // ✗

it("retries", { retry: 2 }, () => {
  // ✗
  expect(1).toBe(1);
});

it("raises its timeout", () => {
  expect(1).toBe(1);
}, 30_000); // ✗

it("keeps the preset", () => {
  expect(1).toBe(1);
});
