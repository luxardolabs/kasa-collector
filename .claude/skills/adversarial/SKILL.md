---
name: adversarial
description: Attack a change before calling it done — an independent agent that did not write the change tries to make it wrong (security, tenant isolation, data integrity, money, the real stack), reproduces each break as a failing test or a probe, and the author fixes every confirmed break and commits the test. Run it from /wrap-up for any change touching auth, tenancy, data writes or migrations, money, secrets or personal data, deploys, or a guard-red fix.
---

<!-- luxarch:adversarial-skill asset v14 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit adversarial-skill`. -->

# Adversarial pass

Emitted from luxarch (`luxarch --emit adversarial-skill`); re-emit, never hand-edit. The standard is `luxarch --doc FLEET-ADVERSARIAL-TESTING-STANDARD`; this is the procedure. The fleet's guard maintainer runs this same pass on every rule before a release, and it finds a real defect almost every time. The author of a change is the person least able to see how it fails, which is why the attacker must be someone else.

**Which agent are you?** In a repo that hosts a luxios app (a nested `apps/ios/` with its own `CLAUDE.md`, beside the backend), there are two agents. If this machine has no Docker (`command -v docker` prints nothing), you are that app's agent: read its `CLAUDE.md` first, follow the iOS reading below, and leave the root guard gates (`make check`, the luxarch, luxlint and luxaudit images) to the backend agent. Never look for a Docker binary to install.

**In an iOS repo, or as the iOS agent of a repo that hosts one** (luxios: native, no Docker), luxios installs this file unchanged (`bash $LUXIOS/scripts/install.sh`). Read every `luxarch --doc X` here as the file `$LUXIOS/docs/fleet/X.md`, and every `luxarch --playbook X` as `$LUXIOS/docs/fleet/playbooks/X.md`. The guard there is luxios: its version is `cat $LUXIOS/VERSION`, and its changelog is `$LUXIOS/CHANGELOG.md`. Read this procedure with these substitutions:

- **The attacker** (step 0) also includes whoever holds the device, locked or unlocked, another app on it, the sender of a link or a push, and a jailbroken or offline device.
- **The prompt** (step 2). When you fill it in, replace the prompt's `Attack in this order:` list, its TARGET block and its WHERE ATTACK SCRIPTS RUN block with the iOS block below. They assume Docker, and as the iOS agent you have none. Keep every other part of the prompt.
- **The test.** In CONSTRAINTS, the attacker's one test file goes in the throwaway copy's own test target (`<Target>Tests/Adversarial<Topic>Tests.swift`), not in the repo's `tests/`. Where step 3 says "moved into the suite", move it into the app's test target and run it with `swift test --filter` or `xcodebuild test -only-testing:`.
- **The stack.** A probe of "the dev stack" is a probe of this work's throwaway backend stack, reached at 127.0.0.1. When this machine runs none, the probe is a `URLProtocol` stub fed the backend's recorded responses. A finding that only the live backend can show is INCONCLUSIVE, and the backend agent re-runs it.

```
IOS ATTACK ORDER (replaces the attack order above). Attack in this order:
1. secrets and personal data: a token or secret anywhere but the Keychain; a Keychain item whose
   accessibility is weaker than kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, or whose access
   group is wider than the app's own; personal data in UserDefaults, a plist, a log line (Logger or
   os_log without `privacy: .private`), URLCache or a file under Caches or Documents, the
   app-switcher snapshot, or the pasteboard; anything account-bound in the offline cache that
   survives sign-out;
2. auth and session: two requests that both get 401 and race the token refresh (two refreshes, a
   stale token sent again, a sign-out loop); sign-out, or an unrecoverable 401, that leaves the
   Keychain items or the account's cache behind; a biometric prompt whose result is only a Bool, with
   no Keychain item behind a biometric access control, so skipping the prompt skips the gate; the
   UI-test login seam outside `#if DEBUG`, any Release configuration that defines DEBUG
   (SWIFT_ACTIVE_COMPILATION_CONDITIONS, OTHER_SWIFT_FLAGS), and `$LUXIOS/scripts/seam-check.sh`,
   where luxios ships it, failing on a Release archive; where it does not, the Release binary
   itself (`nm`, `strings`) holds the seam's symbol or launch argument;
3. untrusted input: deep links, universal links, custom URL schemes, push payloads and pasteboard
   contents, each one acting before it is validated, acting signed out, or acting on another
   account's id;
4. transport: NSAllowsArbitraryLoads, or an insecure-load exception for a production host, in the
   shipping Info.plist; certificate pinning, where the app declares it, that does not fail closed;
5. money: an entitlement granted from anything but a StoreKit 2 verified transaction or the
   backend's verdict on one; restore that grants what was never bought; a refund or revocation
   (`Transaction.updates`, `revocationDate`) that leaves the entitlement in place; a jailbroken or
   offline device that grants it locally (a flag in UserDefaults, an unverified receipt);
6. the backend contract: the app decoding what the backend actually sends, not what its fixtures
   say: a null in a non-optional field, a new enum case, a missing or extra field, an empty page,
   the last page of pagination; the app must degrade, never crash or show another account's data
   or a raw error body;
7. background and lifecycle: state restoration that reopens a signed-out session or another
   account's screen; a background task or refresh that runs signed out or after sign-out; the app
   killed in the middle of a write;
8. everything else in the behaviour list.

TARGET (iOS): your requests reach only this work's throwaway backend stack at 127.0.0.1, or a
URLProtocol stub. The app under test gets that address by launch argument or environment in the
throwaway copy. Never a production or staging host, and never an ATS exception or a certificate
bypass added to reach one (NSAllowsLocalNetworking, in the throwaway copy only, is the one allowed).

WHERE ATTACK SCRIPTS RUN (iOS, no Docker): on the operator's own Mac, as the operator, so a
script's mistake lands in their home directory, keychain and simulators. Every script you run:
- works on a throwaway copy: `git archive HEAD | tar -x -C <scratch dir>/src`, never the worktree
  itself (an archive carries no untracked secret); commit the change before the round;
- starts `set -eu` (a Python script fails on an unset name by itself), so an unset variable stops
  it before `"$ROOT/bin/gh"` becomes `/bin/gh`;
- resolves the Swift packages ONCE, before the round, as its one step that reaches the network
  (named in the report as that step): `xcodebuild -resolvePackageDependencies
  -clonedSourcePackagesDirPath <scratch dir>/spm` for an Xcode project, `swift package resolve
  --scratch-path <scratch dir>/resolved` for a package. A fresh derived-data or scratch path
  otherwise makes SwiftPM clone every package from its host on the first build;
- writes nothing outside <scratch dir>, and builds only from what that step resolved:
  `xcodebuild ... -derivedDataPath <scratch dir>/dd -clonedSourcePackagesDirPath <scratch dir>/spm
  -disableAutomaticPackageResolution`; `cp -R <scratch dir>/resolved <scratch dir>/build`, then
  `swift test --scratch-path <scratch dir>/build --disable-automatic-resolution`; no `defaults
  write`, no item in the login keychain, no `sudo`, `brew` or `xcode-select`;
- finds a stand-in tool (`gh`, `git`, `curl`) in <scratch dir>/bin through a PATH set for that one
  script (`env PATH=<scratch dir>/bin:/usr/bin:/bin sh <scratch dir>/<script>`), never exported in
  the session or written to a shell profile;
- runs the app only on its own scratch simulator: `xcrun simctl create <KEY>-attack <device type>`
  (the attacked issue's key in its name), booted for the round and removed with
  `xcrun simctl delete <udid>` when it ends, even when it fails; never the operator's booted
  simulator or a real device;
- keeps the network off: after the one resolve step, the script, the build and the app reach no
  host but 127.0.0.1, and only when the
  probe targets the throwaway backend stack;
- reproduces a finding as a failing `swift test --filter <name>` or
  `xcodebuild test -only-testing:<target>/<class>/<method>` test in the throwaway copy;
- is a file you wrote with the file tool, run by one plain command per step, naming that script:
  no `&&` chain, heredoc or pipe into a filter, and its whole output read (a cut tail is a lost
  result);
- has no `XCTSkip` and no bare `swiftlint:disable`: a test that cannot run fails;
- holds a bare red and a bare green control, and the report shows both results.
A round in which nothing executed is INCONCLUSIVE, with what stopped it, never "no breaks".
```

## 0. Who the attacker is

The attacker has none of the operator's access: a visitor or signed-in user of the app, another tenant, a caller of its API, a malformed or legacy row, the real stack's own behaviour, or the operator's honest mistake. Out of scope is anyone who already controls the machine the operator runs the change on: its shell environment, git config, home directory, installed tools or typed arguments. Such a person needs no flaw in the change.

A build, release or deploy recipe runs on the operator's machine with the operator's credentials, so it is attacked for **accidents only**:

- publishing a commit the gate did not pass;
- an artifact that differs from the one tested;
- a personal identity or a secret reaching a tag, a log or a terminal;
- a run that half-completes on an ordinary machine.

A finding must also be **real**: an input that a real user, repo or environment produces, not a shape built only to break the code. Every defect a real user, repo or environment hits is in scope, and it is fixed. A finding that needs what this section rules out (control of the operator's machine, or a recipe attacked for anything but an accident) is listed under NOT IN SCOPE, one line each: it needs no flaw in the change, so the change has nothing to fix.

**Weigh every finding by the app's scale** (ADR-009, `docs/adrs/009-an-attack-is-proportional.md`). The repo states it once, in `.adversarial-audit.toml`: `[profile] scale = { users = <how many people use it>, concurrent_writers = <how many change the same records at once> }`. Where it is missing, write it from the repo's own docs before attacking (one line; the owner corrects it if it is wrong; never ask). A finding is **LOW-LIKELIHOOD** when its trigger needs more honest users acting at once than `concurrent_writers`, or two or more independent unlikely events together (an exact count of uploads landing between two reads, a crash at one chosen instruction). A LOW-LIKELIHOOD finding is recorded in the report with its reproduction, and is not fixed, not re-attacked and not put to the owner. What ONE malicious user, tenant or caller can do alone is never discounted: authentication, authorization, tenant isolation, money, secrets and data loss keep full weight at any scale.

**An operator procedure is attacked for what it says, run once as written** (ADR-009, `docs/adrs/009-an-attack-is-proportional.md`). An attack on a documented operator procedure (a backup, a restore, a major upgrade, a migration, a deploy or rollback step, a one-off script) checks only that the procedure, run as documented by one operator, does what it says: a wrong flag, a missing step, a precondition it does not check, a result it never verifies. Concurrent operators, the operator's own misuse (running it other than as documented), and concurrency the database or platform already guarantees (pg_dump's single consistent snapshot, a transaction's isolation) are NOT IN SCOPE, one line each in the report.

**Every round has a budget** (ADR-009, `docs/adrs/009-an-attack-is-proportional.md`). One attacker per round, with a time box of **45 minutes of attack work**. Before reproducing anything, the attacker lists every finding it suspects and ranks each by its likelihood at the app's scale, what one malicious user can do alone first, then reproduces them in that order. A finding it did not reach inside the box is listed as NOT REACHED with its rank, and is not chased: not by that attacker, and not by a later round.

## 1. Scope the change

`git diff --stat <base>..HEAD` (the base is where this work started). List each changed **behaviour** in one line: what it now does, for whom, with what input. That list is the attack surface.

**What the guards emit or prescribe is not the change, and is not attacked** (`luxarch --doc FLEET-ADVERSARIAL-TESTING-STANDARD`, "What is attacked"). List it as NOT THE CHANGE, one line per region, with its source:

- every region carrying an emitted-asset marker, **anywhere in the repo, whether or not the change touched it**: a skill, hook, Makefile block (the image block, smoke, prod-deploy, test block, guard-run), CLAUDE.md block or file that luxarch, luxlint or luxios emitted or installed (a pin bump's re-emitted assets are all of these). An attacker follows the change into code it calls and runs through, so an emitted block the change only uses is excluded too. List every one:

  ```sh
  git grep -nE '(luxarch|luxios):[a-z0-9-]+ ([a-z]+ )?v[0-9]+ (-|—) (DO NOT edit|emitted asset)|^# luxlint: REQUIRED' HEAD --
  ```

  The region is the whole file for a file asset, and the block from its marker through the asset's last line (as `luxarch --emit <name>` prints it) for a block. Its `EDIT THIS` regions, and an asset emitted once as "yours", are this repo's code and stay in the change;

- every snippet copied word for word from a playbook remedy or a rule's fix text (a compose `x-logging` block from a playbook, a role-dispatch `ENTRYPOINT` from a rule's fix text), named with its `--playbook <slug>` or rule id;

- the per-app nginx config where it follows `luxarch --doc FLEET-BUILD-DEPLOY-STANDARD` ("Per-app nginx": a pass-through proxy whose `/health`, `/docs`, `/openapi.json` and `/` each `proxy_pass` to the app; "Trusted hosts": the `default_server` catch-all returning 444, or 400 behind another proxy). Name the file and the section it follows. Only a line the standard does not prescribe (an extra `location`, a header, a rate limit the repo added) is the repo's code.

What the change does with that text (where it is wired, what values fill its `EDIT THIS` regions, the code beside it) is still the change, and is attacked.

## 2. Spawn the attacker

Use the Agent tool with a **general-purpose** agent, on the strongest model (the session's own; never a cheaper tier for this) and with `effort: high`, whatever the session's own level is. **Launch it with the session inside the attacked issue's worktree, and do not leave that worktree until it reports.** A subagent runs in the session's current worktree, not the one its brief names: once the session enters another worktree, Claude Code refuses every command the attacker runs against its own, and the round comes back with nothing run. Run it in the background only if your other work is in that same worktree. Spawn **one** attacker per round, with a time box of **45 minutes of attack work** (step 0, "Every round has a budget"; ADR-009): at the box, it reports what it reproduced and lists the rest as NOT REACHED. A change to authentication, authorization, tenant isolation or money gets its second look as a second round (step 4), never as a second attacker in the same round.

**Its containers run on a rented machine where this host has one.** `<runner>` is `.luxarch-remote/remote_run.py` in the directory that holds the repositories' main checkouts, its path written out. A host without that file (a Mac, an airgapped one) runs everything here: delete the prompt's ON A RENTED MACHINE block and go on. With it, hold a round before you spawn the attacker, from the attacked worktree with the change committed:

1. in the background, `python3 <runner> --open <scratch dir>`. It takes a place on a machine that test runs share, for 60 minutes. The directory is outside every checkout; Files named as settings, passwords or keys (`*.env`, `*credentials*`, `*.pem`) are not sent, and the first command names them; a template (`.env.example`) is;
1. `python3 <runner> --in <scratch dir> true`, which waits for it. Exit 0: the round is open, and the prompt keeps the block. Exit 75: no machine is to be had, the output says why, and the round runs here as on a host without the runner;
1. when the attacker has reported and your own re-probes are done, `python3 <runner> --close <scratch dir>`. A round that is not closed ends at its time, or after 20 minutes with no command in it. Each attack round opens its own.

The prompt, filled in:

```
You are attacking a change in <repo> that you did not write. Your job is to make it WRONG.

THE CHANGE: <base>..HEAD (`git diff <base>..HEAD`). Changed behaviours:
<the list from step 1>

NOT THE CHANGE (the guards emit or prescribe this text; do not attack it):
<the NOT THE CHANGE list from step 1, one region per line with its source>
Attack how the change uses this text, never the text itself. Do not read these regions looking for
defects, and do not spend a probe on them: they are excluded even where the change calls them or runs
through them. A real defect you hit inside one while attacking the change is a GUARD DEFECT: report
it under that heading, with its one reproduction, and go back to the change; propose no local patch
and no replacement mechanism; the author escalates it to the guard's maintainer.

For each behaviour, ask how a realistic input, state or environment makes it do the wrong thing, and
REPRODUCE it. The attacker you play has none of the operator's access: a user, another tenant, an API
caller, a dirty row, the real stack, or the operator's honest mistake. Someone who already controls the
operator's machine (shell environment, git config, home directory, installed tools, typed arguments)
is out of scope; so is a build, release or deploy recipe attacked for anything but an accident (an
untested commit published, an artifact that differs from the tested one, an identity or secret
reaching a tag, log or terminal, a half-completed run). Only inputs a real user, repo or environment
produces count. Attack in this order:
1. security: another user's or tenant's data, an unauthenticated path, a forged header or Host, an
   injection, a secret or personal data reaching a log or a response;
2. data integrity: a partial write, a missing transaction, a race, dirty or legacy rows the test DB
   does not have (nulls, orphans, soft-deleted parents, duplicates);
3. money and irreversible actions: a double charge, a retry, a webhook replayed or out of order;
4. the real stack: a service the test stack does not run (cache, queue, proxy), the production image,
   a standalone entry point that skips app.main's imports, a config default that differs in prod;
5. everything else in the behaviour list.

THE APP'S SCALE: <users and concurrent_writers from [profile].scale>. A finding whose trigger needs more honest
users acting at once than that, or two or more independent unlikely events together, is LOW-LIKELIHOOD:
report it under that heading and do not chase it. What one malicious user can do alone is never discounted.

OPERATOR PROCEDURES: a backup, restore, upgrade, migration, deploy or rollback step or one-off script is
attacked only for doing what it says when one operator runs it as documented; concurrent operators, the
operator's own misuse and concurrency the database already guarantees (a pg_dump snapshot, a transaction's
isolation) are NOT IN SCOPE.

BUDGET: 45 minutes of attack work. Before reproducing anything, list every finding you suspect, ranked by
its likelihood at the app's scale (what one malicious user can do alone first), and reproduce them in that
order. What you do not reach inside the box goes under NOT REACHED with its rank; do not chase it.

EVIDENCE BAR: a finding counts only when reproduced, as a failing test committed nowhere yet or as a
probe against the dev stack with its output. A test is `tests/test_adversarial_<topic>.py`, run with
`make test-one FILES=tests/test_adversarial_<topic>.py`: the test image and the isolated stack are
the repo's own, prebuilt by its test block, so you build no image, write no harness and read no
compose file to run it. Show a control that passes,
so the failure is the change's, not the harness's. A suspicion you tried and could not reproduce is
UNREPRODUCED, with why. One you could not try (the run errored or timed out, a service or harness you
could not set up) is INCONCLUSIVE, with what stopped you: never report it as clean.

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
- runs only inside `docker run --rm --network none -v <scratch dir>:/s -v <worktree>:/w:ro -w /s
  <image> sh /s/<script>`, both paths written out, nothing else mounted: your scratch dir read-write,
  the code under attack read-only. The image already holds what the script needs (the repo's test
  image, or `python:3-slim` for a stdlib script); nothing is installed at run time. A stand-in tool
  (`gh`, `docker`, `git`) lives in /s/bin, on PATH inside that container only. Two runs leave it: the
  probe of the throwaway stack above, on its `--internal` network, and `make test-one
  FILES=tests/test_adversarial_<topic>.py` for your test file, which runs it in the repo's own test
  image on the test block's isolated stack;
- is a file you wrote with the file tool before the first `docker run` that mounts it (docker makes a
  missing mount source as an empty directory owned by root);
- is run by one plain `docker run` per step, naming that script: no `&&` chain, heredoc or pipe into a filter,
  and its whole output read (a cut tail is a lost result);
- has no `pytest.skip` and no bare `noqa`: a test that cannot run fails;
- holds a bare red and a bare green control, and the report shows both results.
A round in which nothing executed is INCONCLUSIVE, with what stopped it, never "no breaks".

ON A RENTED MACHINE (the author deletes this block when no round is open): every docker command, probe
script and test run goes there, none on this machine. Put `python3 <runner> --in <scratch dir>` before
the command and write its paths as they are here: `python3 <runner> --in <scratch dir> docker run --rm
--network none -v <scratch dir>:/s -v <worktree>:/w:ro -w /s <image> sh /s/<script>`. <scratch dir>
goes there before each command and what the command wrote there comes back after it; <worktree> stands
there as it was when the round opened. The throwaway stack is started and probed the same way, and
your test file is `python3 <runner> --in <scratch dir> make test-one
FILES=tests/test_adversarial_<topic>.py`, which sends the checkout as it is now. An image only this
machine has goes with `--image <image>` before `--in`. The exit is the command's own. One that ends
with `remote-run: not run there` and exit 75 has no result: it is INCONCLUSIVE with that reason, and
you never run it on this machine instead.

CONSTRAINTS: read-only on the repo except files under <scratch dir>, and one test file of your own
in the repo's tests/ (`tests/test_adversarial_<topic>.py`, run with `make test-one
FILES=tests/test_adversarial_<topic>.py`): name it in your report, and the author moves it into the suite or deletes
it. No commits, pushes or tracker writes. Run plain commands from the
worktree root: no `git -C <path>`, no `cd` elsewhere, no path computed at run time (`$PWD`,
`$(...)`); write files with the file tool. A command the session or a hook refuses is INCONCLUSIVE,
naming the refusal, never a pass.

REPORT: a table of CONFIRMED findings (above the scale bar), most severe first: behaviour, what goes wrong, the reproducing
test or probe, the one-line fix. Then GUARD DEFECTS: findings inside a NOT THE CHANGE region, each with its
region, its reproduction and no fix. Then INCONCLUSIVE ones with what stopped you. Then UNREPRODUCED ones
with the reason. Then NOT IN SCOPE: findings outside the attacker above, one line each. Then NOT REACHED: the ranked findings the
box did not reach, one line each. Then what you did not attack. Then every host your scripts connected to, read from the scripts and their output.
```

In a re-attack round (step 4), add to the prompt: `ALREADY FOUND AND FIXED (do not re-report these shapes): <one line per earlier finding>. Attack the fixes themselves and anything they made reachable.`

## 3. Act on the report

- **Merge duplicates first.** Two findings with the same reproduction and the same failing line are one finding, whatever their titles say: fix and test it once.
- **LOW-LIKELIHOOD findings (step 0) are recorded, not fixed**: one line each in your report with the reproduction, no fix, no re-attack, no owner question.
- **Every CONFIRMED finding is fixed in this work**, and its reproducing test is moved into the suite and committed. Run it against the code without the fix first and record its failing line (`/wrap-up` step 2).
- A finding whose fix is genuinely the owner's call (scope the owner set, money, data semantics) is filed now as its own issue, `on_hold` with `waiting_on: "owner: <the question?>"` (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Asking the owner"). The change waits on the answer, and the red stays red until it is decided.
- **A finding in what a guard emits or prescribes is a `/escalate`, never a local fix.** That is every GUARD DEFECT, and any finding inside a NOT THE CHANGE region (step 1): an emitted asset, or text copied word for word from a playbook remedy or a rule's fix text. Never patch that text, and never replace it with a mechanism of your own: the escalation carries the reproduction, and the text stays as the guard ships it while it is open.
- **INCONCLUSIVE stays open.** Uncertainty never clears a finding: re-run that attack yourself, removing what stopped the attacker, until it reproduces (then it is CONFIRMED and fixed) or runs clean against a passing control. It never counts toward a clean pass.
- **UNREPRODUCED is probed again, by you.** Each UNREPRODUCED suspicion is re-probed by the author with the attacker's reason in hand, until it reproduces (then it is CONFIRMED and fixed) or the probe shows it is not a defect, with that probe and its control in your report. A guess is never fixed without a reproduction, and never left unprobed.
- NOT IN SCOPE findings (step 0) get one line each in your report: they need no flaw in the change.
- **NOT REACHED findings are recorded, not chased**: one line each with its rank, no probe of your own, no re-attack.

## 4. Attack the fixes: a fresh attacker each round, until a round is clean

The fixes are new code, and nobody has attacked them. When round 1 confirmed anything, spawn a **new** attacker (a new agent, never the round-1 one continued) on the change as it now stands, with the earlier findings listed as already fixed (step 2). Act on its report as in step 3. **Repeat until a round confirms nothing**: a round that finds nothing ends the loop. Only findings above the scale bar count. **After round 3, judge whether another round would help.** Fix what round 3 confirms first, with its tests. Then ask yourself one thing: is a fresh attacker likely to find something that matters in what is there now? It is when round 3 still confirmed a finding that matters (what a visitor chose, sign-in, another tenant's data, money, secrets, lost data), or when its fix is new logic nobody has attacked. It is not when the findings have shrunk to small ones and the fixes are plain. **When it would help, ask the owner by launching it:** the launch's prompt carries a line `Why another round: <what the last round found, what this one looks at, and what a round cost in tokens and minutes>`. The `adversarial-round-gate` hook shows the owner that line, and their yes starts the round. The change waits for that answer, and other work goes on. **When it would not, land**, and say in one line why. Judge again after each round. A round is never called the last one, not in a brief, a report or a comment, and a count is never a reason to hurry a fix or to leave one unattacked. A loop that keeps finding new shapes in what a change credits is reading custom code (ADR-008, `docs/adrs/008-canonical-or-red.md`): narrow it to the fleet's form first, and judge the round on that. The owner is never asked how complex a fix is. **When the change clears a guard red, the simpler design is the guard's prescribed form**: the rule's fix text or its playbook's remedy, applied word for word. Where that form does not fit, the answer is a `/escalate` (`Kind: remedy-fails`), not a question. Never a new design of your own, and never a new dependency added to defend one.

**Nothing confirmed is left.** Every confirmed finding is fixed, with its test, before the change lands. None ships as a stated limit, a follow-up issue or a line in a close summary (`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`, "Work what you find; never defer it").

**A clean first round is a signal, not a pass.** When round 1 confirms nothing on a change to authentication, authorization, tenancy, money or a guard, run one more fresh attacker before believing it. An attacker that never finds anything is as likely lax as the change is clean.

**Escapes.** A defect found later in code that passed this pass (by a reviewer, a later attack, production) is fixed in the change that found it, and that change's issue carries the label `adversarial-escape` and names the change and the round that missed it. That count is how the fleet learns how good its attackers are.

## 5. Evidence

Per round, one line: the attacker's model and effort, its tokens and minutes (the Agent result states both), where its containers ran (the rented machine, or here and why), and the CONFIRMED, INCONCLUSIVE, UNREPRODUCED and NOT REACHED counts. Each confirmed finding's test name with its fail-then-pass lines, each UNREPRODUCED suspicion's re-probe and its outcome, how the loop ended (a clean round, or your judgement after round 3 that another would not help, with its reason, or the rounds the owner agreed to), and any escalation filed or owner question asked, by key. `/wrap-up` quotes this.
