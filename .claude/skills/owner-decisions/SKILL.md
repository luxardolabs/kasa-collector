---
name: owner-decisions
description: Walk every issue waiting on the owner, one question at a time - each with its evidence, one recommendation and a skip - and apply each answer in LuxPM at once. Run it when the owner asks what is waiting on them, asks for "the evidence and recommendation" for issues, or wants to clear the decisions that have stacked up.
---

<!-- luxarch:owner-decisions-skill asset v2 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit owner-decisions-skill`. -->

# Owner decisions

Emitted from luxarch (`luxarch --emit owner-decisions-skill`); re-emit, never hand-edit. Standard: `luxarch --doc FLEET-AGENT-CONDUCT-STANDARD` ("What an answerable ask looks like", "A recommendation the owner can follow without checking it").

**In an iOS repo, or as the iOS agent of a repo that hosts one** (luxios: native, no Docker), read every `luxarch --doc X` here as the file `$LUXIOS/docs/fleet/X.md`, and every `luxarch --playbook X` as `$LUXIOS/docs/fleet/playbooks/X.md`.

The owner reads a question and answers it in one word. Everything needed to do that is in the question: never a list of keys, never "want the details?".

## 1. Collect

`luxpm_list_issues` with `project` set to this repo's project code, every page (`offset` until the output names no next one): once with `state: on_hold`, once with `has_waiting_on: true`. Keep each open issue whose `waiting_on` starts `owner:`, and each open escalation whose `waiting_on` names the owner. Drop duplicates; oldest first.

In a repo with `[agents] roles`, keep the ones labelled `agent:<your role>` and the ones with no `agent:` label. When that leaves none (an orchestrator, or a session with no role), walk the whole repo's.

**Evidence:** the count N, and the keys.

## 2. Verify before asking

For each issue, read it whole (`luxpm_get_context`, `full_activities: true`) and check what it says against today's code: open each `path:line` it cites, and run each count or query again. Then find the guidance that governs it: the rule's `--playbook`, or the standard's section, read now with the pinned `luxarch --doc`, never from memory.

- **Already settled** (the code changed, a ratified standard or an earlier ruling answers it, or the evidence shows nothing to change): it is no question. Act on it, comment what settled it, and report it at the end. A cancel or a delete still goes through its exact tool call, so the owner sees Claude Code's permission prompt.
- **The guidance looks wrong for this case:** the recommendation is to escalate it (`/escalate`; the red stays lit), never a local deviation.
- **No guidance covers it** (a product or money call): say so in the question, in one line. It is the owner's taste.

**Evidence:** per issue: asked, or settled and by what.

## 3. Ask, one issue at a time

One `AskUserQuestion` call with one question per issue; the next call only after the answer is applied (step 4).

- **header:** `N/M` (the third of eight is `3/8`).

- **question:** these parts, in this order, in words the owner knows without opening the issue:

  ```text
  <KEY>: <what it is, one line>
  Evidence: <path:line you read today; the measured numbers; who or what it affects>
  Guidance: <doc §section, or the rule id> (or: none, this is your call)
  Recommendation: <one thing to do>, because <reason>
  <the question, answerable in one word>
  ```

- **options:** the recommendation first, its label ending `(Recommended)`; then the real alternative, saying what it costs; then `Skip for now`, "stays on hold, nothing changes". No other option. An option that takes checklist items out of the issue says `takes out` and their numbers right after it, as a clause of its own (`takes out #4 and #7; the rest is built`): that is what lets step 4 record the cut without asking again. Any other wording, a note the owner adds, or a later answer about the issue sends the cut to their permission prompt.

Before sending it, check the recommendation against the guidance you cited. If the two disagree, the question is wrong: recommend what the guidance prescribes, or the escalation. An option that breaks a ratified standard is never offered.

Two hooks read the question. `recommendation-grounded` wants a `path:line` this session read, so cite the line your recommendation follows. `delete-proposal-evidence` wants a block per candidate when the answer removes something: for code the `what:` block of `luxarch --playbook dead-code`, for anything else one line, `what: not-code: <kind> <name>` (`behaviour <feature>` for dropping how a feature behaves).

When the owner answers with a question, answer it with evidence, then ask again.

## 4. Apply each answer at once

One `luxpm_update_issue` per answer, before the next question:

- a `comment` titled `Owner ruling` that quotes the answer and names what was asked. When it takes checklist items out, the comment lists them, each by its number and whole title, and the issue then closes without them, unticked. A later ruling that wants some of them after all lists those under `Put back:` the same way. Send the comment's `title`: LuxPM files one without it as `Comment`:

  ```text
  Taken out:
  - #4 <the item's title>
  - #7 <the item's title>
  ```

- `waiting_on: "null"`, and the state the ruling implies: `todo` to build it, or `done` with a `close_summary` when nothing is left to do;

- a cancel or a delete as its own exact tool call: the owner approves it in the permission prompt.

`Skip for now` leaves the issue on hold with its question. If the issue lacked its evidence or its recommendation, add the ones you just wrote as a comment, so the next run and the next agent start from them.

The rulings are recorded, not built: the work joins the queue, and the walk goes on to the next question.

## 5. End with the count

`decided N, skipped K, M left`, then one line each: the skipped keys, and the ones step 2 settled with what settled them.
