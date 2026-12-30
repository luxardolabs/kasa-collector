---
name: release-plan
description: Agree with the owner what this repo's next release holds, put it in LuxPM where every agent sees it, and change it only by the owner's yes. Run it when the repo has no current release, when one has shipped, when the owner asks what we are working towards, or when an item should come in or go out.
---

<!-- luxarch:release-plan-skill asset v1 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit release-plan-skill`. -->

# Release plan

Emitted from luxarch (`luxarch --emit release-plan-skill`); re-emit, never hand-edit. Standard: `luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "The release you work towards".

**In an iOS repo, or as the iOS agent of a repo that hosts one** (luxios: native, no Docker), read every `luxarch --doc X` here as the file `$LUXIOS/docs/fleet/X.md`.

The repo's **current release** is its one LuxPM release in status `in_progress`. Its items are the issues in it. The `release-board` hook shows it to every session, and `release-scope` sends every change of what it holds to the owner. In a repo with an orchestrator, the orchestrator runs this skill for every role; elsewhere the session the owner asks does.

## 1. See where the repo stands

`luxpm_list_releases` with this repo's project, `status: in_progress`, then `status: planned`.

- **One in progress:** this run changes it (step 4) or closes it (step 5).
- **None:** plan one (steps 2 and 3).
- **More than one:** a repo works towards one. Read what each holds. One whose work shipped is closed (step 5). For the rest, ask the owner which is current.

**Evidence:** each release found, with its done and open counts.

## 2. Propose it

Read every open issue of the project, every page: `in_progress`, then `todo`, then the planned releases' items, and count the `backlog`. Pick, in this order:

1. what blocks people or other agents now;
1. what an earlier release promised and did not ship: every item a `Moved` line sent here;
1. what the owner has asked for;
1. the rest by priority, until it is about as much as the last release shipped (count its done items).

An issue that waits on the owner goes in only with its question, which is asked with the plan. Each item is one issue of this project with a role's route (`agent:<role>`) where the repo declares roles. LuxPM keeps an issue only in a release of its own project: work tracked in another project gets an issue here that names it.

## 3. The owner agrees it

Create the release: `luxpm_create_release(status="planned", version=…, name=<what it is for, in a few words>, planned_date=…)`, then put each item in (`luxpm_update_issue`, one call with `updates[]`, `release_id` on each). Nothing is agreed yet, so this asks nobody.

Show the owner the plan in one message: what the release is for, a table of its items in plain words by role with each key, and what you left out that they might expect, by name. End with one question: shall we work towards this?

On a yes, write the agreed line on the release and start it, in one call. Claude Code's prompt is the owner's signature:

`luxpm_update_release(release_id=…, status="in_progress", description="<what it is for>\nAgreed <YYYY-MM-DD>: KEY, KEY, …")`

**Evidence:** the release's version, its item count, and the `Agreed` line.

## 4. Change it

Work comes in and goes out, by the owner's yes and on record. LuxPM replaces a description whole: read the release's own first (`luxpm_get_release`), and send every line it has with yours added.

- **In:** ask with what it is, why it cannot wait, and what it delays. On a yes, set its `release_id`, and add `Added <date>: KEY` to the description.
- **Out:** it goes to a named later release, never to none. Set its `release_id` to that one (create it `planned` when there is none), and add `Moved <date>: KEY -> <version>` to the description.
- **Name every item, in the question.** A yes covers the items the question named and no others: never add one afterwards, and never write that the owner agreed to what they were not asked.

## 5. Close it

Before the owner is asked to release, show them the plan against what is built, one row for each `Agreed` and `Added` key: done, or moved to which release by which yes. `release-scope` refuses the close while a key is neither.

`/release` closes it as it ships: `luxpm_update_release(status="released", …)` on this release, never a second record. Then run this skill again for the next one: what was moved out is already in it.
