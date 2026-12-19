<!-- luxarch:changelog-guide asset v8 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit changelog-guide`. -->

# Change Log Writing Guide (INTERNAL)

Canonical fleet guide — emitted by `luxarch --emit changelog-guide`. Drop it in at `<app>/change_logs/writing-guide.md`. This is the **internal, technical** change log. NOT for end users / staff — only the platform/dev team reads it. For the user-facing version see `<app>/release_notes/` (`luxarch --emit release-notes-guide`).

The full release PROCESS that produces this file (walk git, reconcile issues, write both docs, tag, deploy) is `luxarch --doc FLEET-RELEASE-PROCESS` — follow it every release; this guide is only the FORMAT of the technical half.

## Audience

You. Future-you. Whoever's debugging "what changed in `<version>`". Nothing here is filtered for friendliness.

## Format

```markdown
# {version} — {date}

One-line release theme (optional).

## Issues Closed
- {PREFIX}-NNN — Title — short note on what landed.

## Features
- What got built. Reference issue IDs.

## Refactors
- Architectural changes, renames, file moves, migrations to new patterns.

## Schema / Migrations
- Alembic migrations in this release. Note destructive vs additive.

## Infra / Ops
- Docker/registry/deploy/env-var changes. Anything ops needs to know.

## Fixes
- Bug fixes with enough context to find them in git later.

## Notes

### Deploy runbook ({version})
1. [where it runs] `make <target>` or the exact command — expect: what success prints. On failure: what to do. Rollback: how.
2. [node] `python -m scripts.ops.<name> --dry-run`, then the same without `--dry-run` — every one-off script this release ships.

### Release actions
- {PREFIX}-NNN: the step or heads-up its `release-actions/{PREFIX}-NNN.md` names, the file removed in this commit (each step is also a runbook step above).

## Known reds
- `{LEG}`: `{RULE}` ({N} sites) — {PREFIX}-NNN — why it isn't fixable locally now (escalated, owner-approved to ship red).
```

Omit **Known reds** when `make check` is green. Include it only when the release ships with a guard red that is examined, escalated (an open tracked issue), and owner-approved — the recorded exception the release gate requires (see `luxarch --doc FLEET-RELEASE-PROCESS` §0). A red that is unexamined, or deferred to green (`[rules.deferred]`/allowlist) rather than escalated, is **not** a Known red — it blocks the release. One item per red leg `make check`'s `✗ make check FAILED:` line names (`arch`, `lint`, `test`, …), the leg in backticks before the escalation's key in this repo's LuxPM project: `make release` and `make prod-deploy` read exactly that and refuse a red leg no item records. The one exception: `make release` does not hold a release on a red `audit` leg left out of this section, because it scans each image it builds with the dependency leg instead (§0); record `audit` only for a dependency finding the owner approved to ship. Mirror this section into the LuxPM release object too.

## Rules

- Reference `{PREFIX}-NNN` issue IDs liberally — this is the back-link to the tracker (LuxPM). Every issue the release closed appears under **Issues Closed** (the release process audits open→closed).
- Jargon is fine. Acronyms are fine. This is for engineers.
- No end-user impact framing — that belongs in `release_notes/`.
- Mention destructive operations (drops, force pushes, data backfills, prod cutovers) **prominently**.
- **Notes opens with the deploy runbook**, `### Deploy runbook ({version})`: every step of this release's deploy, in order, from the first command to the last check, so whoever deploys follows one list and no other document. It is the repo's standing procedure (`docs/deployment/prod-release.md`) filled in for this release, plus each one-off operator script the release ships (its row in `<component>/scripts/ops/README.md` names this version) and each owner step (a secret to set, a DNS change). Each step is a make target or an exact command, never a description, and says where it runs (a `[host]` tag), what success looks like, what to do if it fails, and how to roll it back where that differs from the standing procedure. `repo.ops_scripts_in_runbook` reds a one-off script this release ships that the runbook does not run. A release with nothing to deploy beyond the standing procedure still carries the heading, with the standing procedure's steps.
- **Notes lists the release actions**, `### Release actions`: one line per `release-actions/<KEY>.md` the tree holds before the release commit (and, for a final release, each one its pre-releases consumed), `- <KEY>: <its step or heads-up>`, each file removed (`git rm`) in the same commit (`--doc FLEET-RELEASE-PROCESS` §3a). The emitted `release-actions-collected` hook denies the tag and `make release` while a file is left or one consumed since the earlier releases is not listed; Issues Closed does not count. A release that consumes none leaves the heading out.
- One file per version: `<app>/change_logs/{version}.md` (named to match the repo `VERSION` file exactly — `repo.release_docs_current` reds a version bump with no matching file).

## Per-repo parameters

- `{PREFIX}` — your LuxPM project's issue prefix (e.g. `SHOP`, `APP`).
- `{version}` / `{date}` — the `VERSION` file's value (CalVer `YYYY.0M.MICRO` for apps) and the cut date.

## This repo's own rules (the region at the end of this file)

The region that closes this file belongs to the repo, and no guard compares it. `repo.emitted_assets_current` reads everything above it line for line, and `luxarch --emit changelog-guide --update <file>` carries it across a new version. Write the repo's rules **below** its comment line, never above it. The region may hold only two things:

- **Audience, narrowed** — who reads this repo's change log beyond its own developers, if anyone (for example, an operator who deploys it).
- **Per-repo parameters** — this repo's issue prefix, a jargon list tuned to its stack, and how it records work the format above has no section for (for example, guard upgrades as outcomes and counts, not a rule-by-rule replay).

Everything above the region is the fleet's: the test, the format, the categories and the rules. Where the region disagrees with it, the fleet text wins. A fleet rule this repo needs changed is an escalation to the guard maintainer, not a region edit.

<!-- --- EDIT THIS: this repo's own writing rules -->
