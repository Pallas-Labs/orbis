import { expect, test } from "bun:test";

import { PROD_SECRETS, secretsProblem } from "./secrets.ts";

// What can go wrong: a deploy whose environment lacks a secret deletes it from production.

test("a production deploy stops when any secret is missing, and names it", () => {
  for (const missing of PROD_SECRETS) {
    const names = PROD_SECRETS.filter((name) => name !== missing);
    expect(secretsProblem({ names, stage: "prod" })).toContain(missing);
  }

  expect(secretsProblem({ names: [], stage: "prod" })).toContain(
    PROD_SECRETS.join(", ")
  );
});

test("a production deploy with every secret, and any other stage, goes on", () => {
  expect(secretsProblem({ names: PROD_SECRETS, stage: "prod" })).toBeNull();
  expect(secretsProblem({ names: [], stage: "pr-12" })).toBeNull();
});
