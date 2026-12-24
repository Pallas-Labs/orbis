import { commitFromEnvironment, unknownCommit } from "./build-info.js";

const gitCommit = (): string => {
  try {
    const run = Bun.spawnSync(["git", "rev-parse", "HEAD"], {
      cwd: import.meta.dir,
      stderr: "ignore",
      stdout: "pipe",
    });

    const commit = run.stdout.toString().trim();

    return run.exitCode === 0 && /^[0-9a-f]{40}$/u.test(commit)
      ? commit
      : unknownCommit;
  } catch {
    return unknownCommit;
  }
};

/**
 * The commit this Bun process runs: from the environment, else from git, else `unknown`.
 * A process reads it once when it starts, so a health check spawns nothing.
 */
export const hostCommit = (): string => {
  const named = commitFromEnvironment(process.env);

  return named === unknownCommit ? gitCommit() : named;
};
