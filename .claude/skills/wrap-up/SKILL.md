---
name: wrap-up
description: Typed by the owner, a checkpoint before a compact - save where every unit in hand is, stop nothing, carry on (`/wrap-up stop` ends the session). Called by an agent, close out a piece of work the fleet way before calling it done — tests written and run for what changed, every red in touched files fixed, docs updated (stale advice removed), make land-gate green, committed in the issue's worktree, LuxPM fully closed out (issues, checklists, activities, commit links, sync receipt), then landed on the base branch, the worktree removed, and pushed as the repo declares. Every step reports evidence, not a tick.
---

<!-- luxarch:wrap-up-skill asset v38 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit wrap-up-skill`. -->

# Wrap up

## First: which of the three is this?

Who called it decides what it does. The owner's words after the command always win.

- **The owner typed `/wrap-up`: a checkpoint.** The work goes on. Save where every unit is, close out what is already finished, report. Agents, landings, gates and background jobs keep running: stop none, drop none. Run no gate, suite or attack only because the owner typed this: say what has passed and what has not run yet. Do "The checkpoint" below. `/wrap-up checkpoint`, which the fleet's hooks ask an agent to run, is the same.
- **The owner typed `/wrap-up stop`, or says they are headed home or done for the day: the end of the session.** Land what is ready, write the pick-up note for the rest, leave nothing of yours running, report, stop. Do "The stop" below.
- **You called it yourself (the Skill tool, `wrap-up`, with no words or the unit's issue key) to close out your own finished job: the close-out.** Do steps 1 to 8 for that one unit, none skipped. It ends in the report and a stop, and it stops only that unit's own leftovers, never another unit, agent or job.

A command the owner typed arrives as a message holding `<command-name>/wrap-up</command-name>`, with their words in `<command-args>`. Your own arrives as the result of your Skill call. When you cannot tell, it is a checkpoint: stop nothing.

## The checkpoint

The owner's loop, often half way through the work, is `/wrap-up`, `/compact`, `/fleet-start continue`. The next context knows only what this step wrote down.

1. **List what is in hand:** every unit, lane and subagent, the land queue, each gate and background job (`python3 .claude/hooks/worktree.py list`, `python3 .claude/hooks/background-shells.py --own`). Only look.

1. **Close out what is finished.** A unit whose steps 2 to 5 have all passed on its code as it is now: call the skill yourself in its worktree (the third case), for its steps 6 and 7, then come back here. A check that passed on this code is not run again. A unit with a step left is unfinished: it is not forced to land, it gets a note.

1. **Write the pick-up note for every unit still in hand. Never skip this step: the compact loses everything else.** One `luxpm_log_activity` (`kind="progress_note"`) on the unit's issue, its title exactly `PICK UP HERE: <issue key>`, its content:

   - **Done:** the commits, the branch, the worktree's path, what is uncommitted, and each check that passed, with its commit.
   - **Running now:** each agent (what it does, its files), land queue, gate and background job, with where its output is; or "nothing".
   - **Left, in order:** the steps, and the checks not run yet.
   - **First next step:** one action, exact enough to start on without asking or searching.

   With lanes or subagents, each lane's issue gets its own note, and the lead's issue gets one that also holds the mandate, the queue in order, and one line per lane (`<lane>: done; running; left; first next step`). A unit with no issue of its own goes in the note on the issue your mandate names. The newest note on an issue is the one that counts. A decision, owner ruling, finding or failure that lives only in this conversation goes on its issue now too. If LuxPM does not answer, put the note's text in the compact line and say so.

1. **Report, these four parts and nothing else:** what is done; what is still running; what waits on the owner; the compact line (step 8's form), last. Then one line under it: `then: /fleet-start continue` while any work is in hand. If nothing changed since your last checkpoint, the report is one line saying so and the compact line.

1. **Carry on** with the work you already have, from the first next step. A `/compact` the owner types waits for your turn to end, so run long work in the background and end the turn on it, never on a question about whether to go on. When you get past a note's first next step, write a new note.

## The stop

Do the checkpoint's first three steps, with these differences. A landing or gate already running that finishes a unit is waited for, and that unit is landed. Each agent or job you started that would not finish a unit is stopped once its work is committed and its note is written. Stop nothing you did not start. Then report as the checkpoint does, with nothing under "still running", and stop.

## The close-out, steps 1 to 8

The runnable close-out for any piece of work in this repo. Emitted from luxarch (`luxarch --emit wrap-up-skill`) so every repo runs the same one; do not hand-edit it, re-emit to update. The standard behind each step is `luxarch --doc FLEET-AGENT-CONDUCT-STANDARD` (the honesty gate, "End of session"); this is the steps.

**Which agent are you?** In a repo that hosts a luxios app (a nested `apps/ios/` with its own `CLAUDE.md`, beside the backend), there are two agents. If this machine has no Docker (`command -v docker` prints nothing), you are that app's agent: read its `CLAUDE.md` first, follow the iOS reading below, and leave the root guard gates (`make check`, the luxarch, luxlint and luxaudit images) to the backend agent. Never look for a Docker binary to install.

**In an iOS repo, or as the iOS agent of a repo that hosts one** (luxios: native, no Docker), luxios installs this file unchanged (`bash $LUXIOS/scripts/install.sh`). Read it with these substitutions:

- **The gate.** It is `make ios-check` wherever this says `make land-gate`, `make check` or `make test`.
- **Seeing a test fail.** Run `swift test --filter <name>` for a package, or `xcodebuild test -only-testing:<target>/<class>/<method>` for an app.
- **A user-facing flow** (step 2). It ships with its XCUITest in the same commit, and a new top-level screen joins the smoke suite. The evidence is the `xcodebuild test -only-testing:` output seen failing first, then passing, plus ios-check's ui-smoke stage green. Where the pinned luxios has no ui-smoke stage yet, it is the whole UI-test target run with `xcodebuild test -only-testing:<UITests target>`, with its pass line.
- **What the suite cannot see** (step 2). That is the live backend, a device, push notifications or background tasks, not the deployed stack. `/adversarial` attacks the Keychain, deep links, ATS, in-app purchase, the offline cache, the backend contract and the UI-test login seam (its iOS attack order).
- **The reds** (step 3). They are SwiftLint, swift-format, luxios's arch-check and Swift concurrency warnings. `make ios-format` fixes layout. The mypy playbook does not apply. A genuine waiver is a `swiftlint:disable` with its `// <why>` on the line directly above, never a bare one.
- **References.** Every `luxarch --doc X` is `$LUXIOS/docs/fleet/X.md`.
- **Pushing** (step 7). Push as the repo declares (`[agents] push` in `.luxarch.toml`, where it has one). Where nothing is declared, stop at the commit and say it is ready.

**Every step ends with its evidence**: a count, a command's output line, a commit SHA, an issue key. "Done" without the evidence is not done. A step is completed, never skipped: one that cannot be completed in this change waits on an open escalation (`/escalate`, for a defect in another repo's guard or emitted asset) or on the owner's answer to one question, and the report names it with that key.

## 1. What changed

`git status` and `git diff --stat` against where the work started. List the files and behaviours you changed. Everything below is checked against this list.

## 2. Tests: written, seen to fail, attacked, run

A green suite is evidence only for what it can see. Four bugs in one repo passed a green `make check` and failed in the real stack (an outage among them), because nothing made anyone prove a test could fail or attack the change. So:

- **Every changed behaviour has a test, and you SAW it fail.** For each fix, in your worktree: reverse the fix alone as a patch (`git diff -- <the source files you changed> > <scratch>/fix.patch && git apply -R <scratch>/fix.patch`, keeping the test), run the new or changed test, and paste its failing line; restore (`git apply <scratch>/fix.patch`), run it again, and paste the pass. Never `git stash`: the stash is shared by every worktree of the repository. A test you never saw fail is not evidence (`luxarch --doc FLEET-VERIFICATION-STANDARD`). New behaviour: run the test before the code exists, or against the parent commit.
- **Attack it (`/adversarial`)** when the change touches authentication or authorization, tenant isolation, data writes or migrations, money, secrets or personal data, deploy or release, or fixes a guard red. An independent agent that did not write the change tries to make it wrong. Every break it reproduces is fixed and committed as a test. A change outside that list may still be attacked; it may not skip this step when inside it. The attack covers this change only: what the guards emit or prescribe (every region carrying an emitted-asset marker, and text copied word for word from a playbook remedy or a rule's fix text) goes to the attacker as NOT THE CHANGE (`/adversarial` step 1), and a real defect in it is a `/escalate`, never a local patch.
- **Say what the suite cannot see.** `make test` runs the app in-process against its test stack. If the change lives where that stack does not reach (a cache or queue the test stack lacks, nginx or the server's config, an entry point other than `app.main`, the production image), probe the deployed dev stack (`make smoke` where the repo has it) and paste the result.
- Run the tests that cover what changed first, then the whole suite (`make test`).
- **Evidence:** per test, its failing line before the fix and its pass after. The `/adversarial` report's CONFIRMED and UNREPRODUCED counts (or which category put the change outside it), with every CONFIRMED finding fixed and each UNREPRODUCED one re-probed until it was confirmed and fixed or shown not a defect. Any stack probe's output. The suite's pass line.

## 3. Every red in a file you touched, and none moved

You touched it, you own it (conduct standard #11): fix every mypy, ruff and luxarch red in each changed file, not only yours, and never spend time proving one predates you. Check a file's luxarch reds with a targeted run, `luxarch --path <file>` for the per-file rules and `luxarch --rule . --path <file>` for every rule, whole-tree ones included (a whole-tree rule at 0 in the repo can still light in your file), never a full scan filtered through `grep`. For mypy, read `luxlint --playbook mypy-sweep` in full first. Fix by aligning the code; never `type: ignore`, `cast`, `Any`, `noqa` or an exemption.

**Remedy first** (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Before you change code to clear a red"). Before writing new code to clear a red, apply the rule's fix text and its playbook's remedy word for word. Where that does not clear it, check how other fleet repos cleared the same rule (a sibling checkout's `.luxarch-status.json` passing it, and the code there). Never invent a mechanism while a prescribed or fleet-proven one exists. A prescribed remedy that does not fit this repo is a `/escalate` with `Kind: remedy-fails`, never a home-made replacement.

A red can also be moved instead of fixed: the code goes to another layer, helper or consumer module, and a rule stops seeing it or another rule starts. Counting only the files you touched cannot see that. So compare the WHOLE repo. Take the base's committed status (`git show <base>:.luxarch-status.json`, and `.luxlint-status.json` the same way), run `make status` on your tree, and compare each rule's `violations` count in the two. A rule whose count rose anywhere is a red you moved: fix it in this change, or escalate it. A site that cleared because its code moved rather than changed is the same thing. A site you skipped because it is held (conduct standard, "Before you change code to clear a red") is named here with its issue key.

**Evidence:** per touched file, the red count before and after; per red cleared, the fix text or playbook remedy applied (or the escalation key); the whole-repo per-rule delta (`<rule>: <before> → <after>` for every rule that changed); each held site you skipped, with its key.

## 4. Docs

- Update the doc that is the ONE home for what you changed (a `--doc`/`--playbook`, the repo's own docs, the changelog if the repo keeps one). Point, don't restate.
- **Search for advice your change made wrong, and delete it.** Stale instructions are how agents keep doing the old thing: grep the docs for the old command, flag, file or name.
- **Current state only.** Reread every comment, docstring, test name and doc line the diff adds (`git diff <base> -U0 | grep '^+'`). Each states what the code does now and why. Rewrite any that tells history ("used to", "no longer", "instead of", "the old…", "was green", a version that introduced it, an incident, an issue key): that goes in the commit message, the LuxPM issue and the change log (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, first principles).

**Evidence:** the doc lines changed, the grep you ran for the old advice, and the added lines you rewrote to current state (or "none tell history").

## 5. The gate, committed in the issue's worktree

- You are in the issue's worktree (`<repo parent>/.worktrees/<repo>/<ISSUE-KEY>`, or `.claude/worktrees/<ISSUE-KEY>` for one made before worktrees moved beside the repository; `luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Concurrent agents: one worktree per issue"). If the work was done in the main checkout, that is the failure the standard exists to stop: say so in the report.
- **Run this skill on the finished code.** `worktree.py ready` and `land` refuse a branch whose code changed after this skill was last invoked in its worktree; a hook records your Skill call itself. It records a call with no words, or with words that name the unit (its issue key or branch) and hold neither `checkpoint` nor `stop`. Any other, and one the owner typed, closes out no unit and is not recorded. When a step above made you change code or a test, invoke it once more (the Skill tool, `wrap-up`) before step 7 and recheck steps 2 to 5 for that change. Documentation, a status file, the LuxPM receipt and a release action need no new run. A pin this branch moves needs `/pin-bump` run for it the same way.
- Commit first, then `make land-gate` green, run in the worktree: the close-out gate in every repo, queue or not. A gate on uncommitted files is not recorded, and `ready` and `land` refuse a branch with no recorded gate on its code. It is `make check` with only the legs the change can reach: it reads the paths the branch changes against its merge base, skips a leg only by the fixed table in the check gate (a change that is all documentation skips mypy and audit; the test leg runs the tests the change can reach), runs every leg when it cannot tell, and prints which legs it skipped and why. The whole `make check` is the release's and the deploy's, never the close-out's. A red you could not fix stays red with an open escalation (`/escalate`), never deferred or silenced.
- **In a repo whose `.luxarch.toml` declares `[agents] land = "queue"`**, work in the quick checks (`luxarch --path <file>` for each file you touched, the touched tests) and run `make land-gate` once, at the end: a branch queued on a red it could have seen costs every branch in the batch a pass. Do not run `make status`: the queue writes the status files. `worktree.py ready` reads the gate's record and runs only what it did not settle: the repo's `land-check` on the files the branch changes when `arch` was red, and parity, lint and mypy where they were red or a rebase brought new commits. After that rebase `ready` takes the gate as it stands unless the base brought something your branch can meet, and then it says which file: run the gate again only when it asks.
- Commit as `luxardolabs` via the global git config (never `git -c user.email=…`), no AI attribution.

**Evidence:** the `make land-gate` result line (with the legs it skipped, if any), the commit SHA, `git status -s` empty in the worktree.

## 6. LuxPM, closed out

- Every issue this work touched: **closed** (`luxpm_update_issue` with a `close_summary` saying what shipped), or open only while it waits on an open escalation (with every step that works already landed: an escalation holds back one site), on the owner's answer to one question, or on another declared agent of the repo it was handed to (`agent:<their role>`), with a comment naming that key, question or step. A comment is not a close. **Close when the code is done** (committed, pushed, gate green), never later: not "after the deploy", not "once I've checked prod". Deploying is the owner's step, and a check of the deployed stack follows it.
- **Checklist items** done: one `luxpm_update_checklist(sequence_id, items=[{item: <number or title>, done: true}, …])` per issue, ticking every finished item. **Activities and todos** for this work completed (`luxpm_list_activities`).
- **Work logged with its commits**, one call per issue: `luxpm_log_activity(sequence_id, kind="code_change", content=<the evidence>, commits=[{sha, committed_at}, …])` records the entry AND links the commits (use `luxpm_link_commits` only for commits that belong to no issue), every commit with its `committed_at` (`git log -1 --format=%cI <sha>`), as `worktree.py land` prints each landed commit's JSON: without it LuxPM cannot know the commit's age, and an old sha linked as evidence becomes the sync receipt's anchor. Send `files` (and `files_truncated`) where your tool's `luxpm_log_activity` schema lists them under `commits`; a LuxPM whose schema lists no `files` takes each commit with that key left out: `sha` and `committed_at` are the link. Link this repo's commits to this repo's issues only.
- **Every finding this session raised, fixed.** Go back through the session, not just the diff: each bug, red, limit or follow-up you named in a reply ("to file", "follow-up", "out of scope", "later"), each `/adversarial` finding, each red you noticed in a file outside the change, and each owner aside. Each one takes exactly one of three routes (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Work what you find; never defer it"): **fixed in this change**, with its test seen failing then passing; **escalated** (`/escalate`) when the defect is in another repo's guard or emitted asset; or **filed for the owner** when it is genuinely the owner's call: a delete, a cancel or a deferral/allowlist row by making the exact tool call for the owner to approve in Claude Code's permission prompt; scope, money or a migration as its own issue in this repo's project, `on_hold` with `waiting_on: "owner: <the question?>"`, filed now. Never filed `todo` for later, never `dropped`, never a stated limit, never left only in chat or in a close summary.
- **Record each issue's release action as it closes.** Ask of every issue you close: does its work need a step or a heads-up when it is released (a secret or setting to change, a one-off script to run, a correction to the last release's notes, a breaking change for consumers to hear about)? When it does: write the step in `release-actions/<KEY>.md` at the repo's root and commit it in the worktree with the work (step 5's commit, or one after it, before the close), and close with the label `release-action` (spelled exactly so) and a line `Release: <the step>` in the close summary, one line per step. When it does not, it carries none of them. The file lands with the work, and the release that holds the work consumes it into its change log (`luxarch --doc FLEET-RELEASE-PROCESS` §3a), so nobody has to remember it. The emitted `release-action-close` hook denies a close where the file, the label and the line disagree.
- **A close summary names no untracked work.** It says what shipped. Work found during the close-out itself is done before the close, in this change, or, when it is the owner's call, filed `on_hold` with the owner's question and named by its key. The emitted `luxpm-close-tracks-deferrals` hook denies a deferral slot whose sentence names neither an open escalation nor an `on_hold` issue waiting on the owner's question, in this repo's project and naming the closing issue's key in its description (work made moot by work already done goes under `Superseded:` or `Skipped:`, naming the issues that did it, each closed `done` in this repo's project); `no-new-follow-ups` passes any trackable issue you file (this repo's project, a title, your own route where roles are declared), denies one filed in an issue's worktree that names that issue's own key (its finding filed for later), and denies reopening a closed issue.
- **Close on the commit and the green gate**: step 7 lands and pushes it next. If landing then fails, log an activity on the issue with the reason, fix it and land before you end the session: an agent does not reopen a closed issue.
- Re-issue the **sync receipt** (`luxpm_issue_sync_receipt`), write it verbatim to `.luxpm-receipt` in the worktree, and commit it there: it lands with the work.
- **Read the receipt you just issued.** If `open_untriaged` or `closed_without_summary` is above zero (`repo.luxpm_backlog_triaged` reds it), the backlog beyond this work needs triage: say so in your report with the counts and run `/luxpm-audit` (it works in batches; a large backlog is not a reason to skip it). This step covers only what THIS work touched.

**Evidence:** each issue key with its new state and its release action (the `Release:` step, or none); each finding the session raised with its fixing commit, or the escalation or owner question it waits on, by key; and the receipt's `issued_at`.

## 7. Land, remove the worktree, push

- **In a repo that declares `[agents] land = "queue"`:** in the worktree, `python3 .claude/hooks/worktree.py ready`, not `land`. It rebases the branch, refuses it while a step of this skill is missing (each one named, with the command that clears it), and records it as ready. The queue (`python3 .claude/hooks/worktree.py queue`, run from the main checkout by the owner or the repo's orchestrator) gates the batch and lands it. `python3 .claude/hooks/worktree.py queue --status` shows your branch's outcome. `landed` carries the landed commits' JSON for step 6's commit links: close the issue then. `handed-back` carries the reason and the log: fix it in this worktree and run `ready` again. `stale` means you committed after `ready`: run `ready` again. Removing the worktree, below, follows `landed`.
- In the worktree: `python3 .claude/hooks/worktree.py land`. If it rebased onto new commits (this machine's, or under `"agent"` another machine's, fetched from origin), it stops: re-run the touched tests and `make land-gate` on the rebased code, then `land` again. A conflict stops it with nothing changed: resolve it in the worktree, re-run the gate, land.
- Pushing follows `.luxarch.toml`. `[agents] push = "agent"`: `land` pushes the tested HEAD to origin as it lands. Its exit says whose refusal it is: 1, a step to redo (your worktree's own uncommitted changes, origin moved, a rebase to gate, a push that could not finish, the land lock unreadable: do it and run `land` again) or the owner's checkout off the base, dirty or mid-operation (the message says which: tell the owner); 2, run from the wrong place (the main checkout, a detached HEAD); 3, the owner's checkout or origin (tell the owner); 4, another land is running (run it again after); 5, your branch (fix it); 6, the push was refused twice with origin unmoved (read what refused it: fix the branch when its content is the cause, else run `land` again or tell the owner). Never `git pull --rebase` on the base. `push = "owner"`: `land` stays local; say the work is landed and ready. A repo with no declaration reds `repo.agent_push_declared`: ask the owner which it is, once, and write the answer there.
- `ExitWorktree` with `action: "keep"`, then from the main checkout `python3 .claude/hooks/worktree.py list --prune`: it prunes the worktree and its branch now that they are landed, clean, and locked by no one else. Not `ExitWorktree` `remove`: it judges the branch against the commit the worktree was made from, so it refuses every landed branch as unmerged work, and `discard_changes: true` is never the answer to that refusal.
- `python3 .claude/hooks/worktree.py list`: no worktree left for this issue.
- Nothing of this unit is left on the shared machine (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Shared machine"): its background shells stopped (`python3 .claude/hooks/background-shells.py --own`, read before clearing scratch, since one may be waiting on a file there), its scratch subdirectory removed, every container, image tag, compose project and volume it created removed by its exact name, nothing written outside the worktree and scratch. A claim that nothing is running comes from that command, not from memory.

**Evidence:** `land`'s `Landed and pushed N commit(s) on <base> at <sha>` line (`Landed N commit(s)` under `"owner"`), the `list` output, and `git status -sb` (nothing ahead under `"agent"`; the commits ahead named under `"owner"`), and `docker ps -a` and `docker image ls` filtered by the issue key listing nothing.

## 8. Report

The report opens with the objective's outcome, one word of three (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Mandate and completion"): **delivered** (verified by the steps above, recorded in LuxPM), **blocked** (the blocker, by key), or **decision needed** (the one decision, asked in the ask-class form or escalated, by key).

Four parts, in this order:

1. **What this session worked on**, in a short paragraph or a few bullets of plain sentences for someone who was not watching:

   - what it set out to do, and why;
   - what it did and found along the way, including the decisions and owner rulings, anything that changed the plan, and dead ends worth knowing;
   - where things stand;
   - under a queue mandate only, what comes next in the queue.

   Name issues by key. This is a summary of the work, not of the effort: no narrating how hard it was.

1. **The evidence:** what shipped (with the evidence above), and what waits on the owner or an escalation, by key.

1. **The release:** the repo's current release in LuxPM, its done count before and after this work, and the next item for your role. Work this session did outside it is named, with why it came first.

1. **The compact line**, last, for the owner to paste if they choose to compact. It is an offer, never a prompt: agents never ask for a compact (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Compaction"). It is one line, built from this session's real state, and while work is in hand it is followed by `/fleet-start continue`:

   ```
   /compact Keep: mandate: <objective KEY | queue: <what>>; <outcome: delivered | blocked on <key> | decision needed: <key>>; owner decisions open: <keys>; pick up: <keys holding a PICK UP HERE note, or none>; running: <agents or background jobs, or none>; main at <sha> <clean|dirty>, <release state>; unresolved: <failures, by key, or none>. Drop: raw tool/LuxPM output, landed-fix details, resolved errors, file contents and anything retrievable from LuxPM or the repo.
   ```

   Every Keep entry is a pointer to something already persisted: an issue key, a commit sha or a file path. A decision, finding or failure that you cannot name that way lives only in the conversation, and the compact loses it: fix it, or log it on the issue you are working first (step 6), then name that key. The line must start with `/compact` at the very start of the prompt, or Claude Code sends it as a message instead of running it. Only under a queue mandate does it name the queue's next key (`next <key> in <the queue>`).

When this repo's orchestrator session gave you the work, send it the outcome and the evidence (`SendMessage`), and take the next objective from it without asking the owner to confirm.

Inside a checkpoint or a `/wrap-up stop`, go back to it. Under a queue mandate, take the queue's next item. Otherwise the objective has ended, and the session with it. Then stop. Start no other work: a new objective comes from the owner, or from the orchestrator for them.
