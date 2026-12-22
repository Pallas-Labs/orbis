# Issue tracker: Linear

Specs and tickets live in Linear, team `Pallas`, project `Orbis`.

## Access through Executor

Agents reach Linear through the Executor MCP.

1. Find a tool with `search`, for example `linear list issues`. Take the exact path and input type from the result, and never guess argument names.
2. Run it with `call`, or with `execute` when one result feeds the next call.
3. If Executor tools are absent from the session, say so and ask for access. Do not write local `.scratch/` issue files.

A missing standalone Linear connector does not mean Linear is unreachable. Credentials stay out of chat and repository files.

## Operations

All operations use team `Pallas` (key `PAL`) and project `Orbis`. Pass `team: "Pallas"` and `project: "Orbis"` when you create an issue.

Write through `tools["factory-tools"]`, which reads each write back. Read through `tools.linear.queries`, where each call takes `{ accountId, input }`.

- Create: `tools["factory-tools"].issues.create` with `team`, `project`, `title`, `description`, `source` (who files it), `kind`, and `labels`.
- Read: `RetrieveEntities` with `entities: [{ type: "Issue", id: "PAL-123" }]`. It returns only a summary unless `selectByType.Issue` names `description`, `comments`, `relations`, or `updatedAt`.
- List: `ListIssues` with `view: { type: "Project", projectId: "f8425dfd-473c-4cfd-8709-c9e422bc0058" }`. Filter with, for example, `filter: { status: { $is: "Todo" }, labels: { $is: "ready-for-agent" } }`.
- Comment: `tools["factory-tools"].commentIssue` with `key` and `body`.
- Label: `tools["factory-tools"].swapLabel` with `key`, `add`, and `remove`, or `removeLabel` with `key` and `label`.
- Close: `tools["factory-tools"].saveIssueChecked` with `id`, `stateId`, and the `updatedAt` you read as `expectedUpdatedAt`, then a comment with the resolution. Done is `08e761e1-9408-4312-933c-baafe2a8c934`, Canceled is `4a14393a-7d6c-42c7-a27a-5ff4c53bc02a`.
- Other fields: `tools.linear.mutations.UpdateIssue`, which takes UUIDs, not keys.

"Publish to the issue tracker" means create a Linear issue in this project. "Fetch the relevant ticket" means read the issue and its comments.

The project is at https://linear.app/parthm/project/orbis-4cbc2f5c043a.

## Moved GitHub issues

This repo used GitHub Issues until 2026-10-22. Every open GitHub issue was copied to Linear and closed on GitHub with a link. Each moved Linear issue links its GitHub original. A `#N` in Linear issue text, ADRs, or older docs refers to a closed GitHub issue, not a Linear issue. Use the Linear issue for current scope and status.

Publish specs as Linear issues. Refer to issues by linked title.

**PRs as a request surface: no.**

## Readiness and completion

Before marking a ticket ready, resolve every required repository path and ADR link on its target branch. If a required decision is still in a PR, record that PR as a blocker. ADRs state the intended design; issue acceptance checks record what is implemented and verified.

Keep implementation and live acceptance as separate checks on parent issues. Record each remaining external blocker and link the latest evidence. Close a parent only when all its acceptance checks pass, including live checks.

Link the [verification record](../development.md#retain-verification-evidence) from the resolution comment. Retain failed-run artifacts before retrying.

Apply `ready-for-agent` only after these checks pass, because it starts an agent run (see `triage-labels.md`).

## Wayfinding operations

- Map: one Linear issue labelled `wayfinder:map`, with Notes, Decisions-so-far, and Fog sections.
- Child: one Linear sub-issue per ticket (create it, then set `parent` to the map's UUID with `UpdateIssue`), labelled `wayfinder:<type>` with type research, prototype, grilling, or task.
- Blocking: Linear `blockedBy` relations. Set them with `tools["factory-tools"].relateIssues`, `id`, and `blockedBy: ["PAL-n"]`, and read them with `RetrieveEntities` and `relations`.
- Frontier: read the map with `RetrieveEntities` and `subIssues`. Choose the first open child in map order with no assignee and no open blocker.
- Claim: `UpdateIssue` with `assignee: { id }` before work. `SuggestIssueProperties` with `field: "assignee"` and a `query` finds the user ID.
- Resolve: comment with the answer, close the child, and append a summary and link to the map's Decisions-so-far.
