# SOTA Project Workflow Standard

**Status:** Normative default for every repository
**Verified:** 2027-01-02
**Applies to:** All repositories, whatever their language, size or purpose
**Related:** `sota-secure-development-gates.md` (secrets, scans, publication)

This standard gives every project the same calm, predictable rhythm, so that people and AI agents can move between repositories without relearning the basics. It is a default, not a cage: a repository that needs something different is welcome to record why and follow its own decision.

## 1. Which rule applies

1. A decision recorded in the repository comes first, within the topic it covers.
2. Where no decision exists, this standard applies.
3. The canonical text lives in the `standards-global` repository. Copies inside projects are generated. Please improve the source and sync again rather than editing a copy.
4. An override names its decision record in `.standards.json`, so that a deliberate difference is never mistaken for drift.

## 2. Base artifacts

| Artifact | Purpose | Default location |
|---|---|---|
| Agent guide | How to work here: purpose, commands, limits | `AGENTS.md` |
| Claude pointer | Loads the agent guide | `CLAUDE.md` containing `@AGENTS.md` |
| Roadmap | What is now, next, later, and deliberately parked | `ROADMAP.md` |
| Decisions | Why things are the way they are | `docs/decisions/` |
| Plans | Intent and done-criteria for non-trivial work | `docs/plans/` |
| Standards | Synced copies that apply to this project type | `docs/standards/global/` |
| Local checks | The commands that define "green" | `scripts/local-ci.checks` |
| Check runner | Runs those commands within host limits | `scripts/local-ci.sh` |

An existing equivalent in another location counts. Map it in `.standards.json`; one source of truth is kinder to readers than two.

## 3. The working rhythm

1. **Orient.** Read `AGENTS.md`, the roadmap and related decisions. Look at `git status` and active worktrees. Changes that are not yours belong to someone: leave them in place and ask when they are in the way.
2. **Plan.** For work that spans several files, changes behavior, or is hard to reverse, write a short plan with scope, risks and observable done-criteria. Small, obvious fixes need no plan.
3. **Work.** Make the smallest change that fully solves the problem. Use a branch or worktree for parallel or risky work. Record decisions as they are made.
4. **Check.** Run `scripts/local-ci.sh`. Add or update a test when behavior changes. Report failures as they are; a check that was skipped is reported as skipped.
5. **Review.** Larger or riskier changes receive a fresh review by someone, or some agent, who did not write them.
6. **Commit locally.** Commit finished, green work to the local default branch with a message that explains why. Keep hooks active; repair the cause of a failure rather than bypassing it.
7. **Tidy.** Update the roadmap and changelog, close the plan, and remove merged branches and worktrees. Before removing unmerged work, keep it under a tag that starts with "archive/" and record the reason.

## 4. Remote boundaries

1. Pushing happens only when the owner asks for it. A finished task, a green check or a hook is not a request.
2. Pull requests are opened only on an explicit request.
3. Force-pushing and rewriting published history require a specific request that names the branch.
4. Before a push to a public repository, confirm that the outgoing commits contain no secrets, private paths or private tooling.
5. New repositories start without a remote, and private unless the owner chooses otherwise.

## 5. Local checks first

1. The local check is the authoritative gate. Hosted CI is a manually started second opinion, because hosted minutes are limited.
2. Hosted verification workflows use `workflow_dispatch`. Scheduled or event-driven workflows remain where they deliver a function of the project, such as publishing or refreshing data, rather than repeat local checks.
3. The same command runs for people, agents and hosted CI.

## 6. Being considerate to the host

1. Work on any machine: no absolute home paths, host names or assumptions about one operating system in shared scripts.
2. Parallelism follows both processor count and available memory. `scripts/local-ci.sh` exports `CI_JOBS` and the usual tool-specific limits; project commands honor them.
3. Where the system offers file locks, one local check runs per machine at a time and others wait their turn.
4. Checks run at lowered priority and, where the system supports it, under memory and processor ceilings, so that an oversized run ends by itself and the desktop stays responsive.
5. Long-running servers, watchers and containers started for a task are stopped when it ends. Stop only what you started.
6. Check free disk space before creating large artifacts.

## 7. Acceptance rubric

| Dimension | Evidence of full compliance | Blocking failure |
|---|---|---|
| Structure | `standards check` reports no drift | A base artifact is missing with no recorded decision |
| Truth | Each standard has one editable source | A managed copy was edited by hand |
| Checks | `scripts/local-ci.sh` exits 0 on the default branch | A failing or silently skipped check reported as green |
| Host care | Limits derive from the current machine | An unbounded parallel run |
| Boundaries | Pushes and pull requests trace to a request | An automatic push or pull request |
| Tidiness | No merged leftovers; parked work has a record | Unmerged work deleted without a preserved copy |
