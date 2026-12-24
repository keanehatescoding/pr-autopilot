#!/usr/bin/env bash
# Tests for install.sh in a scratch repo: a fake autopilot.sh, a fake tests/run.sh (FAKE_TESTS=fail
# makes it fail) and a systemctl stub (FAKE_STATE). Never touches the live bot. Free: no network.
set -uo pipefail
T=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); R=$T/.work/inst
PASS=0; FAILS=()
eq()  { if [[ $2 == "$3" ]]; then PASS=$((PASS+1)); else FAILS+=("$1: expected [$2], got [${3:0:300}]"); fi; }
has() { if [[ $3 == *"$2"* ]]; then PASS=$((PASS+1)); else FAILS+=("$1: [$2] not in [${3:0:300}]"); fi; }

[[ -d $R ]] && find "$R" -mindepth 1 -delete
mkdir -p "$R/tests" "$R/bin" "$R/c"
cp "$T/../install.sh" "$R/install.sh"
ver() { printf '#!/bin/bash\n# %s\nmain() { echo %s; }\nmain "$@"; exit $?\n' "$1" "$1"; }
ver v1 > "$R/autopilot.sh"; chmod 755 "$R/autopilot.sh"
printf '#!/bin/bash\n[[ ${FAKE_TESTS:-} == fail ]] && { echo "1 failed"; exit 1; }\necho "9 passed, 0 failed"\n' > "$R/tests/run.sh"
printf '#!/bin/bash\necho "${FAKE_STATE:-inactive}"\n' > "$R/bin/systemctl"
chmod 755 "$R/tests/run.sh" "$R/bin/systemctl"
printf 'state/\n*.new\nc/\nmsg\nPAUSE\n' > "$R/.gitignore"
echo 'X=1' > "$R/config.sh"
echo note > "$R/notes.txt"
cd "$R" || exit 1
export PATH=$R/bin:$PATH GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q && git config user.name test && git config user.email test@localhost
git add -A && git commit -qm init && git tag -a fix1 -m fix1
echo "test install" > "$R/msg"
inst() { ./install.sh "$@" 2>&1; }

ver v2 > c/fix2.sh
out=$(FAKE_TESTS=fail inst c/fix2.sh msg); eq "failing tests: refused" v1 "$(./autopilot.sh)"
has "failing tests: says so"         "tests failed" "$out"
eq  "failing tests: no tag"          fix1 "$(git tag | tr '\n' ' ' | xargs)"
out=$(FAKE_STATE=active inst c/fix2.sh msg); eq "tick running: refused" v1 "$(./autopilot.sh)"
has "tick running: says so"          "a tick is running" "$out"
ver v9 > c/fix9.sh
has "wrong fixN name: refused"       "next tag is fix2" "$(inst c/fix9.sh msg)"
cp autopilot.sh c/same.sh
has "same file: refused"             "same as the live" "$(inst c/same.sh msg)"
echo 'X=2' > config.sh
has "unstaged change: refused"       "unstaged changes in: config.sh" "$(inst c/fix2.sh msg)"
eq  "unstaged change: not installed" v1 "$(./autopilot.sh)"
has "check mode: unstaged refused"   "unstaged changes in: config.sh" "$(inst --check c/fix2.sh)"
git add config.sh                                  # a staged companion goes into the same commit
echo fixture > new-fixture
has "untracked file: refused"        "untracked files: new-fixture" "$(inst c/fix2.sh msg)"
has "check mode: untracked refused"  "untracked files: new-fixture" "$(inst --check c/fix2.sh)"
eq  "untracked file: not installed"  v1 "$(./autopilot.sh)"
rm new-fixture
has "check mode: passes"             "would install as fix2" "$(inst --check c/fix2.sh)"
eq  "check mode: changes nothing"    v1 "$(./autopilot.sh)"
out=$(inst c/fix2.sh msg)
has "install: reported"              "fix2 installed" "$out"
eq  "install: live file replaced"    v2 "$(./autopilot.sh)"
eq  "install: executable kept"       755 "$(stat -c %a autopilot.sh)"
eq  "install: backup of v1"          v1 "$(bash state/autopilot.sh.bak1)"
eq  "install: tagged"                fix2 "$(git describe --match 'fix[0-9]*')"
eq  "install: companion committed"   "autopilot.sh config.sh" "$(git show --name-only --format= HEAD | sort | xargs)"
eq  "install: tree clean"            "" "$(git status --porcelain --untracked-files=no)"
eq  "install: no temp file left"     "" "$(ls ./*.new 2>/dev/null)"

echo '# edited by hand' >> autopilot.sh
has "hand-edited live: refused"      "aren't committed" "$(inst --rollback fix1 msg)"
git checkout -q autopilot.sh
echo '# staged only' >> notes.txt; git add notes.txt
git restore --source=HEAD --worktree notes.txt
out=$(inst --rollback fix1 msg)
has "staged-only change: refused"    "uncommitted changes in: notes.txt" "$out"
eq  "staged-only change: not installed" v2 "$(./autopilot.sh)"
git reset -q HEAD -- notes.txt; git restore --source=HEAD --worktree notes.txt
# staged target edits (worktree restored to HEAD) must not be discarded by a rollback
echo 'X=custom' > config.sh; git add config.sh; git restore --source=HEAD --worktree config.sh
out=$(inst --rollback fix1 msg)
has "rollback: staged config edit refused" "config.sh has staged changes that aren't committed and don't match fix1" "$out"
eq  "rollback: staged config edit not installed" v2 "$(./autopilot.sh)"
eq  "rollback: staged config edit kept" "X=2" "$(cat config.sh)"
eq  "rollback: staged config edit still staged" "X=custom" "$(git show :config.sh)"
git reset -q HEAD -- config.sh; git restore --source=HEAD --worktree config.sh
echo '# staged custom' >> autopilot.sh; git add autopilot.sh; git restore --source=HEAD --worktree autopilot.sh
out=$(inst --rollback fix1 msg)
has "rollback: staged script edit refused" "autopilot.sh has staged changes that aren't committed and don't match fix1" "$out"
eq  "rollback: staged script edit not installed" v2 "$(./autopilot.sh)"
has "rollback: staged script edit still staged" "# staged custom" "$(git show :autopilot.sh)"
git reset -q HEAD -- autopilot.sh; git restore --source=HEAD --worktree autopilot.sh
out=$(FAKE_TESTS=fail inst --rollback fix1)        # rollbacks skip the tests
eq  "rollback: v1 is live again"     v1 "$(./autopilot.sh)"
eq  "rollback: matching config restored" "X=1" "$(cat config.sh)"
eq  "rollback: script and config committed together" "autopilot.sh config.sh" "$(git show --name-only --format= HEAD | sort | xargs)"
eq  "rollback: config backup of fix2" "X=2" "$(cat state/config.sh.bak2)"
eq  "rollback: tagged as next"       fix3 "$(git describe --match 'fix[0-9]*')"
has "rollback: default message"      "Roll back to fix1" "$(git log -1 --format=%s)"
eq  "rollback: backup of v2"         v2 "$(bash state/autopilot.sh.bak2)"
eq  "rollback: no temp file left"    "" "$(ls ./*.new 2>/dev/null)"
# an interrupted rollback that already replaced the script must still be completable by retrying
git show fix2:autopilot.sh > autopilot.sh
out=$(inst --rollback fix2)
eq  "rollback retry: wiki config restored" "X=2" "$(cat config.sh)"
eq  "rollback retry: script target"  v2 "$(./autopilot.sh)"
eq  "rollback retry: tagged as next" fix4 "$(git describe --match 'fix[0-9]*')"
has "rollback retry: accepted the same script" "fix4 installed" "$out"
out=$(inst --rollback fix2)
has "rollback: already at target is a no-op" "already at fix2" "$out"
eq  "rollback: no-op adds no tag"    fix4 "$(git describe --match 'fix[0-9]*')"
# both files replaced but the commit was interrupted: retrying commits and tags them
git show fix1:autopilot.sh > autopilot.sh; git show fix1:config.sh > config.sh
out=$(inst --rollback fix1)
eq  "rollback retry after both swaps: tagged" fix5 "$(git describe --match 'fix[0-9]*')"
eq  "rollback retry after both swaps: target files" "v1/X=1" "$(./autopilot.sh)/$(cat config.sh)"
out=$(FAKE_STATE=active inst --rollback fix1)
has "rollback: active timer refused" "stop pr-autopilot.timer" "$out"
mkdir -p state/unpushed; echo '{}' > state/unpushed/wait.json
out=$(inst --rollback fix1)
has "rollback: queued saved work refused" "saved work is waiting in state/unpushed" "$out"
eq  "rollback: queued saved work not installed" fix5 "$(git describe --match 'fix[0-9]*')"
rm -rf state/unpushed
mkdir -p state/prs-pending; echo '{}' > state/prs-pending/wait.json
out=$(inst --rollback fix1 msg)
has "rollback: pending PR text refused" "PR text is waiting in state/prs-pending" "$out"
eq  "rollback: pending PR text not installed" fix5 "$(git describe --match 'fix[0-9]*')"
rm -rf state/prs-pending
for flag in assume-unchanged skip-worktree; do
  git update-index --$flag config.sh
  out=$(inst --rollback fix2 msg)
  has "rollback: $flag target refused" "marked assume-unchanged or skip-worktree" "$out"
  eq  "rollback: $flag target, script untouched" v1 "$(./autopilot.sh)"
  git update-index --no-$flag config.sh
done
has "rollback: the PAUSE marker is published whole" 'ln "PAUSE.$$.tmp" PAUSE' "$(cat install.sh)"
exec 8>state/lock; flock -n 8
has "install: held tick lock refused" "holds state/lock" "$(inst c/fix6.sh msg)"
eq  "install: held tick lock adds no tag" fix5 "$(git describe --match 'fix[0-9]*')"
echo theirs > autopilot.sh.new; echo theirs > config.sh.new   # the lock holder's staging files
out=$(inst --rollback fix1 msg)
eq  "rollback: a refused run leaves another run's staging files" "theirs theirs" "$(cat autopilot.sh.new) $(cat config.sh.new)"
rm -f autopilot.sh.new config.sh.new
has "rollback: held tick lock refused" "holds state/lock" "$out"
eq  "rollback: held tick lock not installed" fix5 "$(git describe --match 'fix[0-9]*')"
exec 8>&-
# a symlink with the target's content, or a mode change, must not pass as already restored
git show fix2:config.sh > c/linked-config; mv config.sh c/real-config; ln -s c/linked-config config.sh
out=$(inst --rollback fix2 msg)
has "rollback: symlinked config refused" "config.sh is not a regular file" "$out"
eq  "rollback: symlinked config, script untouched" v1 "$(./autopilot.sh)"
rm config.sh; mv c/real-config config.sh
git update-index --chmod=-x autopilot.sh
out=$(inst --rollback fix2 msg)
has "rollback: staged mode change refused" "autopilot.sh has staged changes" "$out"
eq  "rollback: staged mode change kept" 100644 "$(git ls-files -s autopilot.sh | cut -d' ' -f1)"
git update-index --chmod=+x autopilot.sh
chmod -x autopilot.sh
has "rollback: unstaged mode change refused" "mode change" "$(inst --rollback fix2 msg)"
chmod +x autopilot.sh
eq  "rollback: refusals add no tag" fix5 "$(git describe --match 'fix[0-9]*')"
# a staged-only custom autopilot.sh (worktree restored to HEAD) is protected on a normal install
ver v2 > c/fix6.sh
echo '# staged custom' >> autopilot.sh; git add autopilot.sh; git restore --source=HEAD --worktree autopilot.sh
out=$(inst c/fix6.sh msg)
has "install: staged target edit refused" "autopilot.sh has staged changes that aren't committed" "$out"
eq  "install: staged target edit not installed" fix5 "$(git describe --match 'fix[0-9]*')"
has "install: staged target edit still staged" "# staged custom" "$(git show :autopilot.sh)"
git reset -q HEAD -- autopilot.sh; git restore --source=HEAD --worktree autopilot.sh
# if replacing config.sh fails, both files come back from the pre-rollback backups
echo 'X=2' > config.sh; git add config.sh
out=$(inst c/fix6.sh msg)
eq  "prep failed rollback: tagged"  fix6 "$(git describe --match 'fix[0-9]*')"
FB=$T/.work/failbin
rm -rf "$FB"; mkdir -p "$FB"
cat > "$FB/mv" <<'SH'
#!/bin/bash
if [[ -n ${FAIL_MV:-} && -e $FAIL_MV && $1 == config.sh.new && $2 == config.sh ]]; then rm -f "$FAIL_MV"; exit 1; fi
exec /usr/bin/mv "$@"
SH
cat > "$FB/chmod" <<'SH'
#!/bin/bash
if [[ -n ${FAIL_CHMOD:-} && -e $FAIL_CHMOD && $1 == --reference=config.sh && $2 == config.sh.new ]]; then rm -f "$FAIL_CHMOD"; exit 1; fi
exec /usr/bin/chmod "$@"
SH
chmod +x "$FB/mv" "$FB/chmod"
touch "$FB/mv-once"
out=$(PATH="$FB:$PATH" FAIL_MV="$FB/mv-once" ./install.sh --rollback fix1 2>&1)
has "rollback: config mv failure reports" "couldn't replace config.sh" "$out"
eq  "rollback: config mv failure restores script" v2 "$(./autopilot.sh)"
eq  "rollback: config mv failure restores config" "X=2" "$(cat config.sh)"
eq  "rollback: config mv failure adds no tag" fix6 "$(git describe --match 'fix[0-9]*')"
touch "$FB/chmod-once"
out=$(PATH="$FB:$PATH" FAIL_CHMOD="$FB/chmod-once" ./install.sh --rollback fix1 2>&1)
has "rollback: config chmod failure reports" "couldn't set config.sh permissions" "$out"
eq  "rollback: config chmod failure restores script" v2 "$(./autopilot.sh)"
eq  "rollback: config chmod failure restores config" "X=2" "$(cat config.sh)"
eq  "rollback: config chmod failure adds no tag" fix6 "$(git describe --match 'fix[0-9]*')"
eq  "rollback: handled failures leave no PAUSE" no "$([[ -e PAUSE ]] && echo yes || echo no)"
rm -rf "$FB"
has "rollback: unknown tag refused"  "no tag fix99" "$(inst --rollback fix99)"
# a retry with both target files already staged is accepted and committed
git show fix1:autopilot.sh > autopilot.sh; git show fix1:config.sh > config.sh; git add autopilot.sh config.sh
out=$(inst --rollback fix1 msg)
has "staged rollback retry: completes" "fix7 installed" "$out"
eq  "staged rollback retry: target files live" "v1/X=1" "$(./autopilot.sh)/$(cat config.sh)"
eq  "staged rollback retry: tagged" fix7 "$(git describe --match 'fix[0-9]*')"
# interruption tests (last: they add tags). Start from the v2/X=2 pair.
inst --rollback fix6 >/dev/null
mkdir -p "$FB"
# interrupted between the two renames: a signal restores the pair, a hard kill leaves the bot paused
cat > "$FB/mv" <<'SH'
#!/bin/bash
if [[ -n ${KILL_MV:-} && -e ${0%/*}/kill-once && $1 == config.sh.new && $2 == config.sh ]]; then rm "${0%/*}/kill-once"; kill -"$KILL_MV" "$PPID"; exit 1; fi
exec /usr/bin/mv "$@"
SH
chmod +x "$FB/mv"
touch "$FB/kill-once"
PATH="$FB:$PATH" KILL_MV=TERM ./install.sh --rollback fix1 >/dev/null 2>&1
eq  "rollback: TERM restores the pair" "v2/X=2" "$(./autopilot.sh)/$(cat config.sh)"
eq  "rollback: TERM leaves no PAUSE" no "$([[ -e PAUSE ]] && echo yes || echo no)"
touch "$FB/kill-once"
PATH="$FB:$PATH" KILL_MV=KILL ./install.sh --rollback fix1 >/dev/null 2>&1
eq  "rollback: a hard kill leaves a mixed pair" "v1/X=2" "$(./autopilot.sh)/$(cat config.sh)"
has "rollback: a hard kill leaves the bot paused" "rollback unfinished" "$(cat PAUSE 2>/dev/null)"
out=$(inst --rollback fix1 msg)
eq  "rollback: rerun finishes the pair" "v1/X=1" "$(./autopilot.sh)/$(cat config.sh)"
eq  "rollback: rerun removes its PAUSE" no "$([[ -e PAUSE ]] && echo yes || echo no)"
echo mine > PAUSE
inst --rollback fix2 >/dev/null
eq  "rollback: an operator's PAUSE is kept" mine "$(cat PAUSE)"
rm PAUSE
rm -rf "$FB"

echo "$PASS passed, ${#FAILS[@]} failed  (install.sh)"
for f in "${FAILS[@]}"; do echo "  FAIL: $f"; done
(( ${#FAILS[@]} == 0 ))
