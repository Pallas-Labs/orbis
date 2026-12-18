/**
 * The commit the API Worker reports on `/health`, read when a deploy builds the stack: `GIT_COMMIT`,
 * else the deploying checkout's `HEAD`, else `unknown`. The Worker has no git, so this is the only
 * place it can learn which commit it runs.
 */
export const deployCommit = ({
  env,
  gitHead,
}: {
  readonly env: Readonly<Record<string, string | undefined>>;
  /** The checkout's `HEAD`, or null when git cannot say. */
  readonly gitHead: () => string | null;
}): string => {
  const named = env.GIT_COMMIT?.trim() ?? "";

  if (named !== "") {
    return named;
  }

  const head = gitHead()?.trim() ?? "";

  return head === "" ? "unknown" : head;
};
