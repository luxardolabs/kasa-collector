---
name: adversarial-audit
description: Attack the WHOLE platform, not just a change — take the attack surface from `luxarch --sweep attack-surface`, rank it by this repo's committed audit profile, hand each slice to an independent attacker, verify every break with a second agent, and file each confirmed break in LuxPM with its failing test. Direct it in plain words ("what changed since the last release", "just payments, go deep", "quick"); re-runs attack only what changed. Use for a first full review of an app, on the owner's schedule, or when asked to audit or red-team the platform.
---

<!-- luxarch:adversarial-audit-skill asset v19 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit adversarial-audit-skill`. -->

# Adversarial audit: the whole platform

Emitted from luxarch (`luxarch --emit adversarial-audit-skill`); re-emit, never hand-edit. The standard is `luxarch --doc FLEET-ADVERSARIAL-TESTING-STANDARD`.

`/adversarial` attacks a change, so its surface is `git diff` and code that never changes is never attacked. This skill takes its surface from the guard's inventory of the platform instead. The guard decides what the platform is, and the repo's profile says what matters in it; the agents attack. One independent attacker per slice, a reproduced failure as the only evidence, and a second pass before anything is believed.

**Cost.** Measured on a 130-route app (2026-10-11): the default direction attacked 8 slices with 51 agents (8 attackers, 43 verifiers), about 3.7M tokens and 14 minutes, and found 42 real defects. So budget roughly **450k tokens per slice attacked** at the default depth; `quick` is about half that, `deep` more. Start it on purpose, never from a timer or a hook. If the person did not ask for an audit, offer it in one line instead of running it.

## 1. Inventory

```sh
docker run --rm -v <checkout>:/repo:ro -w /repo <luxarch image> --sweep attack-surface --json > <scratch>/surface.json
```

`<checkout>` is the checkout's absolute path, written out: inside a worktree Claude Code refuses a mount computed at run time, such as `"$PWD"`.

Also read the text form (the same command without `--json`). Its header lines say how many routes, jobs and entry points there are, the audit state (`attacked` / `stale` / `never` / `retired` slices), the profile state (`profile: none | current | needs re-check (<reasons>)`), and this run's `surface:` counts. Every route or job under `unresolved` is a target in its own right: a surface the guard cannot see is one nobody has checked. A route whose `auth` is `unknown` is attacked as if it were `anon`. A mounted MCP server is one `TOOL` route per tool (`<mount>#<tool>`), sliced by tool module, with the mount's auth and the handler's writes (a tool's `user` is the guard's static reading of the middleware in front of the mount: attack it first, with no credential and with a forged one); `unresolved mounts: N` counts the mounted applications whose own routes the sweep could not read, and each is a whole application to attack. A `static-web` target's served surface is three slices with no routes: `serving` (the server config, its includes and the compose files running it), `image-build` (the Dockerfiles, `.dockerignore`, the bundler configs and the directory published as-is) and `client-input` (the browser code reading the URL, storage, a message or a response, and the files importing it). Each lists its `sites` (`where`, `what`), and those are its surfaces: what the server answers for any path, Host and scheme (redirects, headers, dotfiles, sourcemaps, files published by mistake), what the image is built from (base images, the build context), and every attacker-chosen value the browser code reads back.

**What the guards emit or prescribe is not attacked** (`luxarch --doc FLEET-ADVERSARIAL-TESTING-STANDARD`, "What is attacked"). The platform is the repo's own code; the text the guards hand it is attacked by its maintainer before it ships. Before planning, write the NOT THE CHANGE list, one line per region with its source:

- every region carrying an emitted-asset marker, anywhere in the repo: a skill, hook, Makefile block (the image block, smoke, prod-deploy, test block, guard-run), CLAUDE.md block or file that luxarch, luxlint or luxios emitted or installed:

  ```sh
  git grep -nE '(luxarch|luxios):[a-z0-9-]+ ([a-z]+ )?v[0-9]+ (-|—) (DO NOT edit|emitted asset)|^# luxlint: REQUIRED' HEAD --
  ```

  The region is the whole file for a file asset, and the block from its marker through the asset's last line (as `luxarch --emit <name>` prints it) for a block. Its `EDIT THIS` regions, and an asset emitted once as "yours", are this repo's code;

- every snippet copied word for word from a playbook remedy or a rule's fix text, named with its `--playbook <slug>` or rule id;

- the per-app nginx config where it follows `luxarch --doc FLEET-BUILD-DEPLOY-STANDARD` ("Per-app nginx": a pass-through proxy whose `/health`, `/docs`, `/openapi.json` and `/` each `proxy_pass` to the app; "Trusted hosts": the `default_server` catch-all returning 444, or 400 behind another proxy). Name the file and the section it follows. Only a line the standard does not prescribe (an extra `location`, a header, a rate limit the repo added) is the repo's code.

No slice is planned on these regions, and every attacker gets the list.

## 2. The profile: set up once, re-checked when the guard says so

The repo's committed `.adversarial-audit.toml` holds a `[profile]`: what an attacker wants here and where it sits. It exists so that "riskiest" is decided once, by the owner, and not re-derived from the code on every run.

- **`profile: none`** (first audit): before attacking anything, write it. One agent (the strongest model) reads `surface.json`, the repo's CLAUDE.md and docs, its LuxPM history (past incidents, security issues) and, where the inventory points, the code. It writes:

  ```toml
  [profile]
  written = "<today>"
  commit = "<HEAD>"
  crown_jewels = ["<what an attacker wants: money movement, customer PII, another tenant's data, admin>"]
  actors = ["<who reaches it: anonymous visitors, users, tenant admins, partner API keys, webhooks>"]
  scale = { users = <how many people use it>, concurrent_writers = <how many change the same records at once> }
  boundaries = ["<where data crosses in: uploads, URL fetches, LLM prompts, imports, integrations holding credentials>"]
  hot_spots = [{ path = "<file or slice id>", why = "<why it matters more than its tier>" }]
  out_of_scope = [{ path = "<file or slice id>", why = "<why>" }]
  history = ["<past incident or finding, with its tracker key>"]

  [profile.surface]   # copy the sweep's `surface:` counts verbatim; never compute them
  routes = 0
  anon = 0
  money = 0
  credential = 0
  upload = 0
  webhook = 0
  mounts = 0
  jobs = 0
  tools = 0
  server_config = 0
  client_input = 0
  ```

  Commit it, show it to the owner, and **stop for their review**: what counts as a crown jewel is the owner's judgment, not the code's. Attack after they confirm (or correct) it.

- **`profile: needs re-check`**: the sweep lists why (older than 90 days, a new kind of surface, routes grew by a quarter, or a field missing for a kind of surface the platform has). Re-check before attacking: edit the profile, never rewrite it; update `written`, `commit` and `[profile.surface]`; and show the owner the diff. Never remove or downgrade a crown jewel or a hot spot without the owner saying so.

- **`profile: current`**: use it as it is.

## 3. Read the direction

The owner directs in plain words, or not at all. Map what they say onto these levers (the levers are yours to apply; the owner never has to name them):

| lever     | what it ranks or limits by                                                                                           | where the fact comes from                                                    |
| --------- | -------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| risk      | tier 1 auth > 2 tenancy > 3 money/webhooks > 4 writes > 5 reads                                                      | the sweep's slice tier                                                       |
| exposure  | `anon` > `user` > `tenant_user` > `superuser`                                                                        | each route's `auth`                                                          |
| change    | slices whose files changed in a window ("since the last release", "this week", "since v2026.10.0")                   | `git log --name-only` over the window, intersected with each slice's `files` |
| staleness | `never` first, then `stale` by the age of its last attack                                                            | the audit state                                                              |
| lens      | every slice in scope, attacked through ONE class of attack ("tenant isolation", "webhook replay", "rate-limit keys") | narrows the attacker brief, not the slices                                   |
| history   | slices with past findings, and the slices they call                                                                  | `[slices]` `findings`, the profile's `history`                               |
| budget    | how many attackers, how deep                                                                                         | see the three words                                                          |
| explicit  | named areas or slices, even ones marked `attacked` (a forced re-attack)                                              | a substring of `id` or `files`                                               |

Three words cover the common cases, and they combine with anything else said:

- **(nothing)**: the default. In scope: every `stale` and `never` slice. Ranked by the profile (crown jewels and hot spots first), then risk, then exposure, then staleness. Up to 8 attackers, every finding verified.
- **`quick`**: tier 1–2 slices and hot spots only, up to 4 attackers, every finding verified.
- **`deep`**: everything in scope, every finding verified, plus one chaining pass at the end (step 6).

What the owner says is a hard limit, applied in the order they said it; the default ranking breaks ties and fills whatever they left open. Inside that, you may promote a slice the ranking put lower, for a reason you state ("a tier-4 slice, but it calls the payment client"). Never drop one silently: everything in scope that you do not attack is listed as skipped, with why.

**Before spending anything, print one line**, then go:

```
Plan: <the direction as you read it> · tiers <…> · <n> slices · <k> attackers (+ verify[, chaining]) · ≈<n × 450k> tokens · skipping <m> (<why>)
```

Ask the owner first only when their words conflict ("quick but everything"), when the plan would spend more than twice the default, or when the profile needs their review (step 2).

## 4. Attack, one slice per attacker

Batch the planned slices into rounds of at most 8 attackers. Run each round as a workflow (or as parallel background agents with the Agent tool), every attacker a **general-purpose** agent on the strongest model, never a cheaper tier, and with `effort: high`, whatever the session's own level is, one per slice, each with a time box of **45 minutes of attack work** (step 8, "Every round has a budget"; ADR-009): at the box, it reports what it reproduced and lists the rest as NOT REACHED. The session stays where the attackers were launched until every one reports: a subagent runs in the session's current worktree, so entering another worktree mid-round leaves each attacker refused every command against its own. A round that stops early is re-run, for the slices it did not finish, before the report: every planned slice is attacked in this run, and the registry records only what was attacked.

**Their containers run on a rented machine where this host has one.** `<runner>` is `.luxarch-remote/remote_run.py` in the directory that holds the repositories' main checkouts, its path written out. A host without that file (a Mac, an airgapped one) runs everything here: delete the prompt's ON A RENTED MACHINE block and go on. With it, each batch of attackers shares one round, held from the audited checkout before they are launched:

1. in the background, `python3 <runner> --open <scratch>`. It takes a place on a machine that test runs share, for 60 minutes. The directory is outside every checkout; Files named as settings, passwords or keys (`*.env`, `*credentials*`, `*.pem`) are not sent, and the first command names them; a template (`.env.example`) is;
1. `python3 <runner> --in <scratch> true`, which waits for it. Exit 0: the round is open, and the prompt keeps the block. Exit 75: no machine is to be had, the output says why, and the batch runs here as on a host without the runner;
1. when every attacker of the batch has reported, `python3 <runner> --close <scratch>`. A round that is not closed ends at its time, or after 20 minutes with no command in it. The verifiers (step 5) get a round of their own the same way.

The attacker prompt, filled in per slice:

```
You are attacking one slice of <repo>, a platform you did not write. Your job is to make it WRONG.

WHAT MATTERS HERE (the repo's audit profile): crown jewels <…>; actors <…>; boundaries <…>;
hot spots <…>. Out of scope: <…>.
THE SLICE: <slice id>, risk tier <tier>. Its routes, jobs, entry points and sites, with the guard's
own facts about each (auth, tenant reach, writes, credential/money/webhook/upload flags, rate limit):
<the slice's JSON from surface.json>
The files its call graph reaches: <files>. Read them; follow calls out of the slice when an
attack needs it.
<if a lens was given: ATTACK ONLY THROUGH: <the lens>.>

NOT THE CHANGE (the guards emit or prescribe this text; do not attack it):
<the NOT THE CHANGE list from step 1, one region per line with its source>
Attack how this slice uses this text, never the text itself. Do not read these regions looking for
defects, and do not spend a probe on them: they are excluded even where the slice calls them or runs
through them. A real defect you hit inside one while attacking the slice is a GUARD DEFECT: report it
under that heading, with its one reproduction, and go back to the slice; propose no local patch and
no replacement mechanism.

For each route, job, entry point or site, ask how a realistic request, state or environment makes it do
the wrong thing, and REPRODUCE it. Attack in this order:
1. security: another user's or tenant's data, an unauthenticated or under-authorised path (start
   with any `unknown` auth), a forged header or Host, a client-chosen rate-limit key, an
   injection, a secret or personal data reaching a log or a response;
2. data integrity: a partial write, a missing transaction, a race, dirty or legacy rows the test
   DB does not have (nulls, orphans, soft-deleted parents, duplicates); use the repo's
   adversarial corpus (`luxarch --emit adversarial`) when it has one;
3. money and irreversible actions: a double charge, a retry, a webhook replayed, forged or out of
   order;
4. the real stack: a service the test stack does not run, the production image, a standalone
   entry point that skips app.main's imports, a config default that differs in prod;
5. anything else in the slice.

THE APP'S SCALE: <the profile's scale>. A finding whose trigger needs more honest users acting at once than
concurrent_writers, or two or more independent unlikely events together, is LOW-LIKELIHOOD: report it under
that heading and do not chase it. What one malicious user can do alone is never discounted.

OPERATOR PROCEDURES: a backup, restore, upgrade, migration, deploy or rollback step or one-off script is
attacked only for doing what it says when one operator runs it as documented; concurrent operators, the
operator's own misuse and concurrency the database already guarantees (a pg_dump snapshot, a transaction's
isolation) are NOT IN SCOPE.

BUDGET: 45 minutes of attack work. Before reproducing anything, list every finding you suspect, ranked by
its likelihood at the app's scale (what one malicious user can do alone first), and reproduce them in that
order. What you do not reach inside the box goes under NOT REACHED with its rank; do not chase it.

EVIDENCE BAR: a finding counts only when reproduced: a failing test, or a probe against the dev stack
with its output. A test is `tests/test_adversarial_<topic>.py` (the topic names your slice), run
with `make test-one FILES=tests/test_adversarial_<topic>.py`: the test image and the isolated stack
are the repo's own, prebuilt by its test block, so you build no image, write no harness and read no
compose file to run it. Show a control
that passes, so the failure is the code's and not the harness's. Otherwise mark it UNREPRODUCED
with the reason.

NO `make test-one` (no `test-one:` target in the Makefile: a static-web repo has no test block, and
`repo.test_block_wired` is N/A there): a test is one file for the unit-test runner the repo has
(vitest, jest), `adversarial-<topic>.test.ts`, in a copy of the checkout in your scratch dir. Its
dependencies are installed there once (`npm ci` in the node image the repo's Makefile or Dockerfile
names, the one step with a network); then that image runs the one file with `--network none` (`npx
vitest run <file>`). What only a browser shows (script run from a URL, storage or a message) is a
probe: the built site (the bundler's output, or the directory the repo publishes) served by `python3
-m http.server` INSIDE the `browser-smoke` image the luxarch pin names (`luxarch --playbook
browser-smoke`), with `--network none`, and a Playwright script in that container opening it at
127.0.0.1. What the server answers (headers, redirects, dotfiles) is a probe of the production image
on an `--internal` network. Read each `make test-one` in this prompt as these.

TARGET: your requests reach only this work's throwaway stack, never a real host. Address it by
container name or 127.0.0.1, and send the real host name only as a header (`curl -H 'Host: <name>'`,
playwright `extra_http_headers`). A script that needs the real name in its URL (a cookie domain, TLS)
runs in a container on a `docker network create --internal` network holding only that stack, with its
dependencies installed before it joins: a remap the script sets for itself, or a hosts entry it relies
on, fails open, and a missed one sends its login to production. Outside that network, never use
`curl -k` or any other certificate bypass.

WHERE ATTACK SCRIPTS RUN: on a machine other agents share, as a user that can write its system paths,
so a script's mistake lands on every session there. Every script you run:
- starts `set -eu` (a Python script fails on an unset name by itself), so an unset variable stops it
  before `"$ROOT/bin/gh"` becomes `/bin/gh`;
- runs only inside `docker run --rm --network none -v <scratch>/<slice id>:/s -v <checkout>:/w:ro -w /s
  <image> sh /s/<script>`, both paths written out, nothing else mounted: your slice's scratch dir
  read-write, the code under attack read-only. The image already holds what the script needs (the
  repo's test image, or `python:3-slim` for a stdlib script); nothing is installed at run time. A
  stand-in tool (`gh`, `docker`, `git`) lives in /s/bin, on PATH inside that container only. Two
  runs leave it: the probe of the throwaway stack above, on its `--internal` network, and `make
  test-one FILES=tests/test_adversarial_<topic>.py` for your test file, which runs it in the repo's
  own test image on the test block's isolated stack;
- is a file you wrote with the file tool before the first `docker run` that mounts it (docker makes a
  missing mount source as an empty directory owned by root);
- is run by one plain `docker run` per step, naming that script: no `&&` chain, heredoc or pipe into
  a filter, and its whole output read (a cut tail is a lost result);
- has no `pytest.skip` and no bare `noqa`: a test that cannot run fails;
- holds a bare red and a bare green control, and the report shows both results.
A round in which nothing executed is INCONCLUSIVE, with what stopped it, never "no breaks".

ON A RENTED MACHINE (the author deletes this block when no round is open): every docker command, probe
script and test run goes there, none on this machine. Put `python3 <runner> --in <scratch>/<slice id>`
before the command and write its paths as they are here: `python3 <runner> --in <scratch>/<slice id>
docker run --rm --network none -v <scratch>/<slice id>:/s -v <checkout>:/w:ro -w /s <image> sh
/s/<script>`. <scratch>/<slice id> goes there before each command and what the command wrote there
comes back after it; <checkout> stands there as it was when the round opened. The throwaway stack is
started and probed the same way, and your test file is `python3 <runner> --in <scratch>/<slice id>
make test-one FILES=tests/test_adversarial_<topic>.py`, which sends the checkout as it is now. An
image only this machine has goes with `--image <image>` before `--in`. The exit is the command's own.
One that ends with `remote-run: not run there` and exit 75 has no result: it is INCONCLUSIVE with that
reason, and you never run it on this machine instead.

CONSTRAINTS: read-only on the repo except <scratch>/<slice id>/ and your one test file
(`tests/test_adversarial_<topic>.py`), named in your report; no commits, pushes, git config
changes or tracker writes.

REPORT: CONFIRMED findings, most severe first: the route/job, what goes wrong, the reproducing test
file or probe output, the one-line fix. Then GUARD DEFECTS: findings inside a NOT THE CHANGE region,
each with its reproduction and the region's source. Then UNREPRODUCED ones with the reason. Then NOT IN SCOPE ones, one line
each. Then NOT REACHED: the ranked findings the box did not reach, one line each. Then what you did
not attack and why. Then every host your scripts connected to, read from the scripts and their output.
```

## 5. Verify every confirmed finding

A large sweep drifts toward plausible findings that are not real. **Merge duplicates first:** findings with the same reproduction and the same failing line are one finding, whatever their titles, routes or slices say, and are verified once. Before anything is filed, give each CONFIRMED finding to a second **independent** agent (strongest model, `effort: high`) with only the finding, its reproduction, and the repo:

```
Another agent claims this defect in <repo>: <finding>. Its reproduction: <test or probe>.
Decide whether it is REAL. Run the reproduction yourself; check that it fails for the reason
claimed and not because of the harness, a fixture, or a misread; check the control passes; look
for the guard or test that should already have caught it. Read-only except <scratch>/verify/, and
every script you run follows WHERE ATTACK SCRIPTS RUN in step 4's prompt, and ON A RENTED MACHINE while a
round is open, with <scratch>/verify as /s.
REPORT: REAL, NOT REAL or INCONCLUSIVE, with the run's output. REAL: the severity and the smallest
fix. NOT REAL only with a demonstrated reason: the control fails the same way, the code path cannot be
reached, or the claimed behaviour is correct. INCONCLUSIVE when you could not decide: the reproduction
would not run, errored or timed out, or needs a service you could not set up. Say what stopped you.
```

Tier the verification by what is at stake. **Full verification** (the second agent above) for every critical, high or medium finding, and for any finding about security, tenancy, money or data integrity whatever its rating. **Light verification** for a low-severity correctness finding (an unhandled error that returns 500 instead of 422, a missing validation): you re-run its reproduction once yourself, with no second agent, and mark it `verified: light` in the report and the issue. A light check that does not reproduce the failure is NOT REAL only with a reason it cannot fail (the same as a full one); a light check that could not run is INCONCLUSIVE.

**Uncertainty never clears a finding.** REAL findings go on. A NOT REAL one is recorded in the run's report with its demonstrated reason, never filed. An INCONCLUSIVE one, or one whose verifier never ran (an error, a timeout, a round that stopped early), is re-verified before the report, with what stopped the verdict removed (by you, or a fresh verifier), until it is REAL or NOT REAL: never dropped, never left open as a lead, and never counted as clean. Each UNREPRODUCED suspicion an attacker reported is re-probed the same way, until it reproduces (then it is verified like any CONFIRMED finding) or the probe shows it is not a defect.

## 6. `deep` only: the chaining pass

One more independent **general-purpose** agent, on the strongest model (judgment work, never a cheaper tier) with `effort: high`, gets every REAL finding and UNREPRODUCED lead from this run, plus the profile, and asks how two of them combine into something worse than either: a low-severity read that hands over the id a second slice trusts, an unauthenticated write that a background job later acts on. Same evidence bar; same verification for anything it confirms.

## 7. Record the run

No finding becomes an issue: the audit run is the finding pass, and its findings are worked in this run (step 8), or the owner is asked one question listing them (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Work what you find; never defer it"). The emitted `no-new-follow-ups` hook denies a finding's create made in the audit issue's worktree that names that issue's key, and `/wrap-up` refuses a close that leaves one untracked. A finding a fleet guard or emitted asset claims to catch but passed is also a `/escalate`, so the guard learns it for every repo.

**Keep the reproductions where the fix can reach them.** `<scratch>` dies with this session. Copy each attacker's `<scratch>/<slice id>/`, its `tests/test_adversarial_<topic>.py` (moved out of tests/, so the suite carries no unverified test), and the verifiers' files into `.adversarial-audit/runs/<date>/<slice id>/` in the repo, and make sure `.gitignore` carries `/.adversarial-audit/` (commit that line; the run files themselves stay uncommitted). In an issue's worktree the record does not stop a land, and removing the worktree (`worktree.py list --prune`) carries it into the main checkout's `.adversarial-audit/`. That directory is one machine's local cache, so the issue this run works carries the proof: for each REAL finding, the route or job, what goes wrong, severity, the minimal reproduction (the failing test or probe, as text), its failing output and the verifier's verdict paragraph, in one `test_result` activity. Never paste a whole verifier transcript.

Then record the run in two places:

- **`.adversarial-audit.toml`, committed.** For each slice attacked, write its table, copying the fingerprint from the sweep's output (never compute one):

  ```toml
  [slices."<slice id>"]
  fingerprint = "<the sweep's fingerprint for it>"
  commit = "<HEAD audited>"
  date = "<today>"
  epic = "<the issue this run works>"
  findings = ["<the commit that fixed each finding>"]
  ```

  Delete the tables of the `retired` ids the sweep lists for the target you audited (in a repo with several targets, each id carries its target's `<app>:` prefix and the sweep only ever retires its own); leave unattacked slices' tables as they were. A slice whose round did not finish gets no table, so it stays `stale` or `never`.

- **The issue this run works, in LuxPM** (the owner's order to audit, or the audit epic the owner keeps). One activity titled `adversarial-audit run <date>`: the Plan line, the commit, the slices attacked and skipped (with why), the counts CONFIRMED, REAL, NOT REAL, UNREPRODUCED and fixed, and for each batch its agents' model and effort, their tokens and minutes (each Agent result states both) and where its containers ran (the rented machine, or here and why). LuxPM holds the findings and their fixes; the file holds what was attacked, when, and what matters.

## 8. Work every finding in this run

**Weigh every finding by the app's scale** (ADR-009, `docs/adrs/009-an-attack-is-proportional.md`). The repo states it once, in `.adversarial-audit.toml`: `[profile] scale = { users = <how many people use it>, concurrent_writers = <how many change the same records at once> }`. Where it is missing, write it from the repo's own docs in the profile (one line; the owner corrects it if it is wrong; never ask). A finding is **LOW-LIKELIHOOD** when its trigger needs more honest users acting at once than `concurrent_writers`, or two or more independent unlikely events together (an exact count of uploads landing between two reads, a crash at one chosen instruction). A LOW-LIKELIHOOD finding is recorded in the report with its reproduction, and is not fixed, not re-attacked and not put to the owner. What ONE malicious user, tenant or caller can do alone is never discounted: authentication, authorization, tenant isolation, money, secrets and data loss keep full weight at any scale. LOW-LIKELIHOOD findings are recorded in the run's activity and the profile's slice table, never filed, fixed or asked.

**An operator procedure is attacked for what it says, run once as written** (ADR-009, `docs/adrs/009-an-attack-is-proportional.md`). An attack on a documented operator procedure (a backup, a restore, a major upgrade, a migration, a deploy or rollback step, a one-off script) checks only that the procedure, run as documented by one operator, does what it says: a wrong flag, a missing step, a precondition it does not check, a result it never verifies. Concurrent operators, the operator's own misuse (running it other than as documented), and concurrency the database or platform already guarantees (pg_dump's single consistent snapshot, a transaction's isolation) are NOT IN SCOPE, one line each in the report.

**Every round has a budget** (ADR-009, `docs/adrs/009-an-attack-is-proportional.md`). One attacker per slice per round, with a time box of **45 minutes of attack work**. Before reproducing anything, the attacker lists every finding it suspects and ranks each by its likelihood at the app's scale, what one malicious user can do alone first, then reproduces them in that order. A finding it did not reach inside the box is listed as NOT REACHED with its rank, and is not chased: not by that attacker, and not by a later round. NOT REACHED findings are recorded like LOW-LIKELIHOOD ones.

**A finding in what a guard emits or prescribes is a `/escalate`, never a local fix.** That is every GUARD DEFECT, and any finding inside a NOT THE CHANGE region (step 1). Never patch that text, and never replace it with a mechanism of your own: the escalation carries the reproduction, and the text stays as the guard ships it while it is open.

Once every slice is verified, the attackers are done and the session that ran them works the findings, in severity order, every one: the attacker and the fixer are different passes, never different issues. Each finding's reproducing test moves into the suite, is seen to fail, the fix makes it pass, and it lands in this run's change. A finding found while fixing one is fixed in that same change. When a finding is the owner's call (a scope change, money, a delete), ask the owner ONE question listing every such finding with your recommendation for each, park the issue this run works `on_hold` with `waiting_on: "owner: <the question?>"`, and work the rest meanwhile. None is filed, set `backlog`, closed `dropped` or left as a stated limit. Once every finding of a run is fixed, delete that run's directory.

## 9. Report

One short report: the Plan line, slices attacked and skipped, the four counts, each finding with its severity and the commit that fixed it (or the owner question that holds it), any escalations, and the profile's state. No narration of effort.
