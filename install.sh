#!/usr/bin/env bash
# Install a new autopilot.sh: test it, back up the live one, swap it in atomically, commit, tag fixN.
#   install.sh CANDIDATE MESSAGE_FILE        the normal install
#   install.sh --rollback fixN [MESSAGE_FILE] put fixN's autopilot.sh back (as a new install, next tag)
#   install.sh --check CANDIDATE             run the checks only; nothing changes
# Stage companion changes first (git add tests/run.sh tests/fixtures/... config.sh): they go into
# the same commit. It refuses when the tests fail, a tick is running, the live autopilot.sh has
# uncommitted edits, a tracked file has unstaged changes, an untracked file isn't ignored (a fixture
# the tests used but the commit would miss), or the candidate is named fixN.sh for a different N
# than the next tag. --check runs every one of these. A rollback skips the tests: an older version
# fails newer tests.
# The running bot logs its version on every tick: "=== tick [fix31]" (see `autopilot.sh version`).
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); cd "$HERE"
SVC=${PR_AUTOPILOT_SERVICE:-pr-autopilot.service}
die() { echo "install: $*" >&2; exit 1; }
tmpmsg= config_bak= swapping= staging=
# A rollback replaces two files, and no single rename covers both: it holds PAUSE until they match a
# commit again. Older executables don't check PAUSE before model discovery (doctor, models), so after a
# killed rollback they can still start an agy sandbox until the rollback is run again.
PAUSE_MARK="install.sh: rollback unfinished"
unpause_if_consistent() {
  [[ -f PAUSE && $(head -n 1 PAUSE) == "$PAUSE_MARK"* ]] && git diff --quiet HEAD -- autopilot.sh config.sh && rm -f PAUSE
  return 0
}
on_exit() {
  trap '' INT TERM HUP   # a second signal must not cut the restore short
  if [[ -n $swapping && $(git rev-parse HEAD) == "$swapping" ]]; then   # interrupted before the commit
    restore; git reset -q HEAD -- autopilot.sh config.sh; unpause_if_consistent
  fi
  [[ -z $staging ]] || rm -f "$HERE/autopilot.sh.new" "$HERE/config.sh.new"   # never leave a half-made install behind
  [[ -z $tmpmsg ]] || rm -f "$tmpmsg"
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP
usage() { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

mode=install rollback= msg= cand=
case "${1:-}" in
  --rollback) mode=rollback; rollback=${2:-}; msg=${3:-}; [[ $rollback =~ ^fix[0-9]+$ ]] || usage ;;
  --check)    mode=check; cand=${2:-}; [[ -n $cand ]] || usage ;;
  -*|"")      usage ;;
  *)          cand=$1; msg=${2:-}; [[ -n $msg ]] || usage ;;
esac

[[ $(git rev-parse --show-toplevel 2>/dev/null) == "$HERE" ]] || die "$HERE is not the top of a git repo"
# git skips a flagged file in diffs or in the commit, so an install would leave HEAD without it
for p in autopilot.sh config.sh; do
  [[ $(git ls-files -v -- "$p") != [a-zS]* ]] ||
    die "$p is marked assume-unchanged or skip-worktree; clear it (git update-index --no-assume-unchanged $p; git update-index --no-skip-worktree $p) first"
done
state() { systemctl --user show -p ActiveState --value "$SVC" 2>/dev/null || echo unknown; }
idle() { local s; s=$(state); [[ $s == inactive || $s == failed ]] || { echo "install: $SVC is $s (a tick is running); try again after it" >&2; return 1; }; }
# Hold the tick lock from here to exit: a tick, a rollback or another install overlapping this one
# could save work, move HEAD or take the tag after it was checked.
if [[ $mode != check ]]; then
  mkdir -p state
  exec 9>state/lock
  flock -n 9 || die "a tick, another install or a sandbox run holds state/lock (a tick is running); try again after it"
fi

next=$(( $(git tag -l 'fix[0-9]*' | sed 's/^fix//' | /usr/bin/grep -E '^[0-9]+$' | sort -n | tail -1 || true) + 1 ))
[[ $next -gt 1 ]] || die "no fixN tags yet; tag the current install first (git tag -a fixN -m ...)"
tag=fix$next

if [[ $mode == rollback ]]; then
  git rev-parse -q --verify "refs/tags/$rollback" >/dev/null || die "no tag $rollback"
  [[ $(systemctl --user show -p ActiveState --value pr-autopilot.timer 2>/dev/null || echo unknown) == active ]] &&
    die "stop pr-autopilot.timer before a rollback: it restores config.sh too"
  idle || exit 1
  if [[ -n $(find state/unpushed -maxdepth 1 -name '*.json' -print -quit 2>/dev/null) ]]; then
    die "saved work is waiting in state/unpushed; let the bot replay it (new-PR work waits for a free work slot), or move it aside, before rolling back: an older executable cannot read the newer kilo secret history"
  fi
  # a pushed branch with no PR yet: its saved title and body are not published, and must not be by an older scanner
  if [[ -n $(find state/prs-pending -maxdepth 1 -name '*.json' -print -quit 2>/dev/null) ]]; then
    die "PR text is waiting in state/prs-pending; let the bot open those PRs (or move the records aside) before rolling back: an older executable cannot read the newer kilo secret history"
  fi
  cand=autopilot.sh.new staging=1
  git show "$rollback:autopilot.sh" > "$cand"
  git show "$rollback:config.sh" > config.sh.new || die "no config.sh in $rollback"
  bash -n config.sh.new || die "syntax error in $rollback:config.sh"
  # cmp and git diff follow or miss things git add would commit: a symlink or a flipped executable bit
  for p in autopilot.sh config.sh; do
    [[ -f $p && ! -L $p ]] || die "$p is not a regular file; restore it before a rollback"
    was=$(git ls-tree HEAD -- "$p"); x=100644; [[ -x $p ]] && x=100755
    [[ ${was%% *} == "$x" ]] || die "$p has a mode change that isn't committed; restore it before a rollback"
  done
  script_same=false config_same=false
  cmp -s "$cand" autopilot.sh && script_same=true
  cmp -s config.sh.new config.sh && config_same=true
else
  [[ -f $cand ]] || die "no such file: $cand"
  b=$(basename "$cand")
  [[ $b =~ ^fix([0-9]+)\.sh$ && fix${BASH_REMATCH[1]} != "$tag" ]] && die "the candidate is named $b but the next tag is $tag"
fi
bash -n "$cand" || die "syntax error in $cand"
[[ $(tail -1 "$cand") == 'main "$@"; exit $?' ]] || die "$cand does not end in the main call"
if [[ $mode == rollback ]]; then
  # A retry may find one or both target files already in place (an interrupted rollback): allow
  # those to differ from HEAD, but nothing else may be dirty, and a hand-edited file we are about
  # to replace is still refused.
  dirty=$({ git diff --name-only HEAD -- . ':(exclude)autopilot.sh' ':(exclude)config.sh'
            git diff --cached --name-only -- . ':(exclude)autopilot.sh' ':(exclude)config.sh'; } | sort -u | tr '\n' ' ')
  [[ -z $dirty ]] || die "uncommitted changes in: $dirty(restore them before a rollback)"
  # A retry may already have the target files staged; staged target content that is neither HEAD
  # nor the rollback target is an operator edit the backup/commit must not discard.
  # "mode blob" of the index entry and of a commit's entry
  index_entry() { git ls-files -s -- "$1" | awk '{print $1, $2}'; }
  tree_entry() { git ls-tree "$1" -- "$2" | awk '{print $1, $3}'; }
  staged_target_ok() {
    local p=$1 head got want
    head=$(tree_entry HEAD "$p"); got=$(index_entry "$p"); want=$(tree_entry "$rollback" "$p")
    # HEAD's mode with the target's content is what an interrupted rollback stages (modes are kept)
    [[ -n $got && ( $got == "$head" || $got == "$want" || $got == "${head%% *} ${want#* }" ) ]]
  }
  for p in autopilot.sh config.sh; do
    git diff --cached --quiet HEAD -- "$p" || staged_target_ok "$p" ||
      die "$p has staged changes that aren't committed and don't match $rollback; commit or restore them first"
  done
  if ! $script_same; then
    git diff --quiet HEAD -- autopilot.sh ||
      die "the live autopilot.sh has changes that aren't committed; commit or restore them first"
  fi
  if ! $config_same; then
    git diff --quiet HEAD -- config.sh ||
      die "config.sh has changes that aren't committed; commit or restore them first"
  fi
  if $script_same && $config_same && git diff --quiet HEAD -- autopilot.sh config.sh; then
    unpause_if_consistent
    echo "install: already at $rollback; autopilot.sh and config.sh match"
    exit
  fi
else
  cmp -s "$cand" autopilot.sh && die "the candidate is the same as the live autopilot.sh"
  git diff --quiet HEAD -- autopilot.sh || die "the live autopilot.sh has changes that aren't committed; commit or restore them first"
  git diff --cached --quiet HEAD -- autopilot.sh || die "autopilot.sh has staged changes that aren't committed; commit or restore them first"
  git diff --quiet || die "unstaged changes in: $(git diff --name-only | tr '\n' ' ')(git add what belongs to this install, restore the rest)"
fi
untracked=$(git ls-files --others --exclude-standard | head -5 | tr '\n' ' ')
[[ -z $untracked ]] || die "untracked files: ${untracked}(git add what belongs to this install; delete or ignore the rest)"

if [[ $mode != rollback ]]; then
  echo "install: running tests/run.sh on $cand"
  tests/run.sh "$(realpath "$cand")" 9>&- | tail -15 || die "tests failed; nothing installed"
  [[ -x tests/install_test.sh ]] && { tests/install_test.sh 9>&- | tail -10 || die "install tests failed; nothing installed"; }
fi
if [[ $mode == check ]]; then idle && echo "install: checks passed; it would install as $tag"; exit; fi

[[ -n $msg ]] || { tmpmsg=$(mktemp); msg=$tmpmsg; printf 'Roll back to %s\n' "$rollback" > "$msg"; }
[[ -s $msg ]] || die "empty or missing commit message file: $msg"
idle

mkdir -p state
n=$(( $(for f in state/autopilot.sh.bak*; do [[ -e $f ]] && echo "${f##*.bak}"; done | /usr/bin/grep -E '^[0-9]+$' | sort -n | tail -1 || true) + 1 ))
bak=state/autopilot.sh.bak$n
cp -p autopilot.sh "$bak"
if [[ $mode == rollback ]]; then
  config_bak=state/config.sh.bak$n
  cp -p config.sh "$config_bak"
fi
restore() {
  cp -p "$bak" autopilot.sh.new && mv autopilot.sh.new autopilot.sh
  [[ -n $config_bak ]] || return 0
  cp -p "$config_bak" config.sh.new && mv config.sh.new config.sh
}
if [[ $mode == rollback ]]; then
  swapping=$(git rev-parse HEAD)
  echo "$PAUSE_MARK (to $rollback); run it again to finish. Removed automatically." > "PAUSE.$$.tmp"
  ln "PAUSE.$$.tmp" PAUSE 2>/dev/null || [[ -e PAUSE ]] || die "couldn't create PAUSE"
  rm -f "PAUSE.$$.tmp"
fi
if [[ $mode != rollback ]] || ! $script_same; then
  staging=1
  [[ $cand -ef autopilot.sh.new ]] || cp "$cand" autopilot.sh.new
  if ! { chmod --reference=autopilot.sh autopilot.sh.new && mv autopilot.sh.new autopilot.sh; }; then   # atomic: a starting tick reads old or new, never half
    restore; die "couldn't replace autopilot.sh; put $bak back"
  fi
fi
if [[ -n $config_bak ]] && ! $config_same; then
  if ! chmod --reference=config.sh config.sh.new; then
    restore; die "couldn't set config.sh permissions; put $bak and $config_bak back"
  fi
  if ! mv config.sh.new config.sh; then
    restore; die "couldn't replace config.sh; put $bak and $config_bak back"
  fi
fi
bash -n autopilot.sh || { restore; die "the installed file failed its syntax check; put $bak back"; }

git add autopilot.sh ${config_bak:+config.sh} || {
  restore; git reset -q HEAD -- autopilot.sh ${config_bak:+config.sh} 2>/dev/null
  die "couldn't stage the install; restored the previous files"; }
if git diff --cached --quiet; then
  unpause_if_consistent
  echo "install: already at $rollback; nothing to commit"
  exit
fi
git commit -q -F "$msg" 9>&- || { restore; git reset -q HEAD -- autopilot.sh ${config_bak:+config.sh}; die "commit failed; put $bak back"; }
swapping=
unpause_if_consistent
if ! git tag -a "$tag" -m "$tag: installed $(date '+%F %T')$([[ $mode == rollback ]] && echo ", a rollback to $rollback"); previous version in $bak"; then
  echo "install: commit $(git rev-parse --short HEAD) succeeded, but creating tag $tag failed; autopilot.sh and config.sh from this commit are installed together." >&2
  echo "install: keep them together (do not restore only the old config) or run: $0 --rollback fix$((next - 1))" >&2
  exit 1
fi
echo "install: $tag installed ($(git rev-parse --short HEAD)); previous version in $bak"
echo "install: the next tick logs \"=== tick [$tag]\"; roll back with: $0 --rollback fix$((next - 1))"
