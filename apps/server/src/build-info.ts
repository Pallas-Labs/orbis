import serverPackage from "../package.json" with { type: "json" };

/** The build that `GET /health` reports. */
export interface BuildInfo {
  readonly version: string;
  readonly commit: string;
}

export const unknownCommit = "unknown";

/**
 * The commit a host names in `ORBIS_COMMIT` or `GIT_COMMIT`, else `unknown`. A host reads it
 * once at startup, so a health check never spawns a process.
 */
export const commitFromEnvironment = (
  environment: Readonly<Record<string, string | undefined>>
): string =>
  [environment.ORBIS_COMMIT, environment.GIT_COMMIT]
    .map((value) => value?.trim() ?? "")
    .find((value) => value !== "") ?? unknownCommit;

export const buildInfo = (commit: string = unknownCommit): BuildInfo => ({
  commit: commit.trim() === "" ? unknownCommit : commit.trim(),
  version: serverPackage.version,
});
