# pr-autopilot

Runs every 20 min (systemd user timer). Each tick:

1. **Free (no Claude):** loads every open PR labelled `autopilot` across your repos and for each one:
   - **Merge** (squash) only when, for the latest commit: CI passed, CodeRabbit's summary says
     "No actionable comments were generated in the recent review" *for that commit*, Claude's review posted
     *after that commit* says "No issues found. Checked for bugs and CLAUDE.md compliance." (required where the
     `claude-review` check runs; see `REQUIRE_CLAUDE_REVIEW`), and there are no open threads or conflicts.
   - **Behind its base?** Before merging, the bot has GitHub merge the base into the branch ("Update branch",
     free). CI must pass again on that commit; the review verdicts carry over only when that merge commit is one GitHub itself made and signed (it only adds already-merged code). Any other merge (yours, or an agent's conflict resolution) gets a fresh review. CodeRabbit and Claude verdicts count only from the exact logins `coderabbitai` and `claude`.
   - **No CI checks at all** (after 30 min) never counts as passed: a PR that is otherwise clean is labelled
     `autopilot-ready` and you get a notification to merge it yourself.
   - Claude review findings are fed to the fix run just like CodeRabbit comments.
   - CodeRabbit hasn't reviewed the latest commit → post `@coderabbitai review`, at most once per 62 min
     across *all* repos (free plan limit; your repos have <10 stars so CodeRabbit never auto-reviews).
   - CI failed / CodeRabbit left comments / merge conflict → queue a **fix** run.
2. **One agent run per tick:**
   - a queued fix (address threads, fix CI, resolve conflicts → commit; script pushes, replies, resolves threads), or
   - if fewer than `MAX_OPEN_PRS` (4) bot PRs are active: **discovery** in the next repo → opens a PR (+ issue), an
     issue, or a discussion (at most `MAX_DISCOVERIES_PER_DAY`, 6). PRs waiting on you (labelled needs-human, stuck,
     or ready but not mergeable by the bot: no CI, approval required) are parked and don't hold a slot; at 8 open
     bot PRs in all, no new work starts. `./autopilot.sh status` shows the slots and why discovery waits.

## Which agent runs
1. **Free agents first, any hour:** the free models of opencode, kilo, agy and vibe, best first by their trial scores
   and live results (`./autopilot.sh models`). These cost no Claude usage. A model that errors or returns garbage is
   skipped for 60 min (longer when its provider names a quota reset), so the next one is tried.
   agy models draw on the quota of the Google account the bot signed in with, so at most `AGY_DAILY_MAX` (6) agy
   runs start per day. At the cap they are skipped until midnight, and the next model (or Claude, under its own
   rules) takes the task. Trials and `selftest` count; automatic trials use at most half the cap.
2. **Claude (Sonnet) as fallback, only when the budget allows:** it takes over a task after 2 failed free attempts
   (no result, no changes, asked for a human, unsafe commit), and does fix rounds 4–5 of a PR.
The merge rule is the same whoever wrote the code.

Every agent, Claude included, runs inside a **bubblewrap sandbox** (`sandbox_for`): they see only `/usr`, `/etc`,
the worktree, the repo's git data (your clone's config, hooks and refs read-only) and read-only toolchains
(`~/.local/bin`, uv's pythons/tools, pnpm, rustup). Your home folder, ssh keys, gh login, ~/.gitconfig, your
`~/.claude` login and the bot's own files are invisible. Free agents also get untracked secret-bearing files in
the worktree (`.env*`, keys, `.npmrc`, `.netrc`, credentials, ...) masked inside the sandbox
(`LEFTOVER_SECRET_GLOBS`); Claude keeps them visible because its tests need `.env`.
Claude's config dir is a fresh copy of `templates/claude-config` for every run (the usage probe too),
thrown away afterwards: nothing a run caches or writes there reaches the next one. By default the copy goes
on a tmpfs; setting `CLAUDE_CFG_TMPFS` uses that directory instead, even on disk. The copy has no per-project
trust record (`projects["<checkout path>"].hasTrustDialogAccepted`), so the checkout stays untrusted and
repo-supplied `permissions.allow` and `additionalDirectories` rules in `.claude/settings.json` are ignored;
the bot's CLI tool allowlist governs instead. That is deliberate: trusting the checkout would apply
repo and PR-supplied allow rules the bot did not write. The template also omits the legacy top-level
`hasTrustDialogAccepted` flag rather than relying on it. Project hooks in `.claude/settings.json` are not
gated by that trust record and still run inside the bubblewrap sandbox.
Claude logs in with the **bot's own token** (`state/claude-token`, made with `claude setup-token`; same plan, same
budget gates). It is handed over on a file descriptor and scrubbed from the commands Claude runs. Without a token
the Claude fallback is off (you get one notification) and free agents keep working. On top of that,
a bot-only config (`state/agent-config`, from `ALLOWED_TOOLS` + `FREE_EXTRA_BASH`) denies by default: no gh,
git push or web, and none of your own opencode/kilo configs, plugins or MCP servers. If an agent edits files but
can't commit, the bot commits them for it. Their session history lives in `state/agents/<agent>/data`, not in your app; each repo gets a clean home and cache. Repos that contain their own
opencode/kilo config go straight to Claude. Any agent's commit touching `.github/workflows`, `CLAUDE.md`,
`AGENTS.md`, `.claude/`, `.mcp.json` or opencode/kilo config is never pushed (`PROTECTED_PATHS`).
Note: free models may let their provider log or train on the code they see (you chose: all repos).

**Dependencies:** before an agent runs, the bot installs the repo's dependencies inside the sandbox
(`npm ci`, `pnpm`/`yarn`/`bun install`, `uv sync`, or `uv pip install -r requirements*.txt`), so agents can run
tests. It is skipped while the lockfiles are unchanged (`state/deps`). Install scripts run sandboxed with no
secrets visible. `node_modules/`, `.venv/` and similar are never committed (bot-only git excludes). They stay in
the worktree between runs (~0.5 GB per JS/Python repo).

**Secret scan:** nothing the bot posts (PR/issue/discussion text, review replies, comments) and no commit it
pushes may contain a credential: common token formats (GitHub, Anthropic, OpenAI, AWS, Slack, Google, private
keys) or the exact value of your own gh/opencode/kilo/Claude logins. A hit is blocked and alerted; a blocked
push is saved as a patch in `state/blocked/` (mode 600) and the PR gets `autopilot-needs-human`. Notifications
that would carry such text are withheld too.
The bot follows Kilo's own account store (`state/agents/kilo/data/kilo-uts`), so a token Kilo refreshes
away is still treated as yours. Values observed at the start and end of a Kilo run are recorded in
`state/kilo-secret-pending` (mode 600) before verification, so a credential replaced during the run remains
scanned even if verification fails; pending values stay for the rest of the tick and while a saved
publication could still carry that run's text, then are dropped. Values enter the permanent
`state/kilo-secret-history` only after the pinned
Kilo client, run on an isolated copy of the active credential and keyring, returns a validated authenticated
account profile (`kilo profile --json` with non-empty name and email); the writable selected `.cred` record
is not scanned directly, and rejected credentials, empty or error output, and values an agent writes on its
own never enter the permanent history. Old non-grant junk in it is pruned automatically. If a post is still
blocked by a stale token and it plainly isn't one, inspect the history without sharing it, remove that
line and the `.cred` record holding it under `state/agents/kilo/data/`, and keep the other lines, which
may be real tokens Kilo has since replaced.

## Budget (the plan is also used interactively)
Before each Claude run it reads the plan's real utilization (a ~3k-token Haiku call, skipped when the last
reading, e.g. the one every Sonnet run returns, is under 10 min old) and only runs if:
- weekly usage < `WEEK_TARGET` (95%) × fraction of the week elapsed (pacing, counts everyone's usage),
- weekly usage grew < `DAILY_MAX` (12 points) today,
- 5-hour window < `FIVE_HOUR_MAX` (60%),
- it's between `WINDOW_START`–`WINDOW_END` (1am–7am).

A fix that no agent can take for `CLAUDE_WAIT_HOURS` (24) on the same commit, because its free tries are used and Claude is
blocked by hours or budget, is labelled `autopilot-needs-human` and you get an alert.

## Notifications
Desktop pop-ups (notify-send) when:
- a tick crashes or times out (critical; systemd `OnFailure=pr-autopilot-failed.service`),
- something fails: push, worktree setup, a refused merge, creating a PR/issue/discussion, GitHub unreachable,
  the plan limit is hit (critical),
- both free agents are failing at once,
- a PR is handed to you: `autopilot-needs-human` or `autopilot-stuck` (with the reason and link).
The same alert is not repeated within `NOTIFY_REPEAT_HOURS` (6). For phone pushes, run
`./autopilot.sh set-ntfy-topic` (paste a topic, or press Enter for a new random one) and subscribe to it in the
ntfy app. The topic is stored in `state/ntfy-topic`, outside the repo, because anyone who knows it can read the alerts.

## Commands
    ./autopilot.sh status              # bot PRs, today's runs, last usage reading
    ./autopilot.sh set-ntfy-topic      # set or change the phone-alert topic (kept out of the repo); sends a test alert
    ./autopilot.sh doctor              # health check: tools, config, logins, timer, last tick, secrets, disk (exit 1 on a FAIL).
                                       # The first tick of each day runs it too and alerts you if a check FAILs.
    ./publish.sh                       # open a PR on the public GitHub repo with the committed code as one snapshot commit (history and tags stay local; you merge it)
    ./autopilot.sh usage               # read plan usage now
    DRY_RUN=1 ./autopilot.sh tick      # show decisions, change nothing
    ./autopilot.sh selftest            # run each free agent in a throwaway repo; checks the sandbox holds (incl. a canary file outside it)
    ./autopilot.sh learn-hosts         # learn egress hosts behind a logging proxy. It runs the agents in FREE_AGENTS
                                       # (by default only opencode and kilo; add an agy: or vibe: entry to learn
                                       # theirs) and probes claude if its token is saved. Merge the reviewed
                                       # hosts into the existing config.sh arrays (keep required ones, e.g. agy's
                                       # oauth2.googleapis.com refresh host), never replace them with observations alone
    ./autopilot.sh notify-test         # send a test notification
    ./autopilot.sh set-claude-token    # save the bot's Claude token (from `claude setup-token`) and test it
    ./autopilot.sh kilo-login         # sign kilo in for the bot only, inside its sandbox (the bot's own account store)
    ./autopilot.sh agy-login          # sign agy in for the bot only, inside its sandbox (the bot's own keyrings)
    ./autopilot.sh version             # the running install: fix31, fix31+2 (commits since), -dirty (uncommitted edits)
    tests/run.sh [new-autopilot.sh]    # free replay tests (saved real agent logs, sandbox config, secret scan); run before installing a change
    ./install.sh new.sh message.txt    # test, back up (state/autopilot.sh.bakN), swap in atomically, commit, tag fixN
    ./install.sh --rollback fixN       # put an earlier install back; --check new.sh runs the checks only
    touch PAUSE / rm PAUSE             # stop / resume all agent runs (free and Claude) instantly
    systemctl --user enable --now pr-autopilot.timer    # turn on
    systemctl --user disable --now pr-autopilot.timer   # turn off
    journalctl --user -u pr-autopilot  /  logs/YYYY-MM-DD.log

Changing the bot: build the new autopilot.sh beside it, `git add` any test or config changes that go with it,
then run install.sh. It refuses while a tick is running, when the tests fail, or when the live file has
uncommitted edits. Before changing config.sh, stop the timer (`systemctl --user stop pr-autopilot.timer`)
and wait for any active tick to finish: a tick reads the working copy of config.sh as soon as it starts, and
the running executable may not understand the new settings. After install.sh succeeds, run
`./autopilot.sh migrate-agents` before restarting the timer or running any agent (agent_config creates the
new Vibe directory, after which the old key cannot be moved automatically). Kilo now uses the bot's own
login rather than your desktop one: if the bot only ever used your desktop login, run
`./autopilot.sh kilo-login`, then `./autopilot.sh selftest` and check that Kilo shows `login=ok`. A rollback
to a version that linked the desktop login needs that login to work again (`kilo auth list`). If install.sh fails before its
commit (or is interrupted while replacing the files), inspect both `autopilot.sh` (compare with
`state/autopilot.sh.bakN`) and `config.sh` (compare with `HEAD`; a rollback also backs up the pre-rollback
config as `state/config.sh.bakN`), restore both to one consistent pre-install state, and only then restart
the timer. If `config.sh` had staged changes that belong to a retry, preserve them before restoring or
unstaging: `git diff --cached -- config.sh > state/config.staged.patch`; leave the patch unapplied while the old
executable is installed (it may not understand the new settings), and reapply it with
`git apply --index state/config.staged.patch` only when you retry, after stopping the timer again. A rollback that is interrupted
also leaves a `PAUSE` file behind: running the same rollback again finishes it and removes the file; if you
restore the pair by hand instead, remove `PAUSE` yourself. If it fails after the commit
(for example while creating the fixN tag), the new executable and config are already installed as a pair:
check `git log -1` and keep them together (do not restore only the old config). After an upgrade you can keep
the new pair or roll back to the previous `fixN` tag; if you keep it, run `./autopilot.sh migrate-agents`
before restarting the timer or running an agent, because the new executable expects the per-agent layout.
After a rollback that committed, leave the agent state as you prepared it for the target: for a shared-layout
target, do not run plain `migrate-agents`. Before a rollback, stop the timer
(`systemctl --user stop pr-autopilot.timer`), wait for any
active tick to finish (`systemctl --user is-active pr-autopilot.service` must say `inactive`, or `failed` after a crashed tick) and for any
`selftest`, login or other sandbox command you started by hand, make sure
`state/unpushed` and `state/prs-pending` have no saved `*.json` (an older executable cannot scan the newer Kilo secret history, so
let the bot replay them first, or move them aside only if you accept losing that saved work), and run
`./autopilot.sh migrate-agents`: it recovers any interrupted agent reset (for example Vibe's key left in
`.keep`), so an older executable can see the live login. If the rollback target uses the older shared agent
layout (for example `fix84`), run `./autopilot.sh migrate-agents --revert` instead (it performs the same
recovery before moving state back); it keeps an existing destination instead of overwriting it. Then run
`./install.sh --rollback fixN`; it restores both `autopilot.sh` and `config.sh` from that tag, and can be
retried after an interruption. If it refuses or fails before its commit after you moved the agent state,
run `./autopilot.sh migrate-agents` to move the layout back for the still-installed executable; resolve any
`kept ... (already exists)` conflict first and verify the logins. After the rollback run
`./autopilot.sh doctor` and also check each required agent login explicitly, including Vibe's key
(`state/agents/vibe/home/.vibe/.env` for the per-agent layout, or `state/agent-home/.vibe/.env`
after `migrate-agents --revert` for an older shared-layout target) and Kilo's account store; doctor
can skip an absent key. Restore or provision any missing login, then start the timer. Every tick logs the version it ran as
(`=== tick [fix31]`), so a bad tick maps to its install.

Labels: `autopilot` (bot PR), `autopilot-ready`, `autopilot-stuck` (5 fix rounds used), `autopilot-needs-human`.
Put `autopilot-skip` on an issue to keep the bot off it. Add repo names to `EXCLUDE_REPOS` to keep it out entirely.
Code work happens in git worktrees made from your own clones (found under `LOCAL_ROOTS`), at
`~/pr-autopilot/worktrees/<repo>`, with a detached HEAD. Fetch and push go over HTTPS with your gh login. Your
checkout, branches and uncommitted changes are never touched; the only trace in your clone is the entry in
`git worktree list` and refreshed `origin/*` refs. Repos you haven't cloned get a bot-only clone in `repos/`.
Excluded for now: Server-Admin-Github-Runners, CyberShield, hp-245-g10-mic-mute-led.
The computer must be on and you logged in (locked screen is fine) for ticks to run.
