import { PROD_STAGE } from "./stage.ts";

/**
 * The secrets every production deploy uploads. Alchemy deletes a secret that the last deploy
 * uploaded and this one leaves out, so a deploy without one of these would leave the API without it.
 */
export const PROD_SECRETS = [
  "ANTHROPIC_API_KEY",
  "STREAM_GRANT_SECRET",
  "VERSOS_API_KEY",
  "YOUTUBE_API_KEY",
] as const;

/** Why this deploy must stop before it changes anything, or null when it may go on. */
export const secretsProblem = ({
  names,
  stage,
}: {
  /** The secrets this deploy uploads. */
  readonly names: readonly string[];
  readonly stage: string;
}): string | null => {
  const missing = PROD_SECRETS.filter((name) => !names.includes(name));

  return stage === PROD_STAGE && missing.length > 0
    ? `Nothing was deployed: ${missing.join(", ")} not set. A deploy without a secret deletes it from production. See apps/api/README.md.`
    : null;
};
